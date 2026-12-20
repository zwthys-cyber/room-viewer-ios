import AVKit
import SwiftUI

@main
struct RoomViewerApp: App {
    @AppStorage("lastRoom") private var lastRoom = ""

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                if lastRoom.isEmpty {
                    RoomEntry(room: $lastRoom)
                } else {
                    RoomScreen(name: lastRoom) { lastRoom = "" }
                }
            }
            .preferredColorScheme(.dark)
        }
    }
}

private struct RoomEntry: View {
    @Binding var room: String
    @State private var input = ""
    @ObservedObject private var store = RoomStore.shared
    @State private var statuses: [String: RoomLiveStatus] = [:]
    @State private var checking = false

    private var roomName: String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let name: String
        if let url = URL(string: value), let host = url.host?.lowercased() {
            guard url.scheme?.lowercased() == "https",
                  ["stripchat.com", "www.stripchat.com", "zh.stripchat.com", "hu.stripchat.com"].contains(host),
                  url.pathComponents.count == 2 else { return nil }
            name = url.lastPathComponent
        } else {
            name = value
        }
        guard name.range(of: #"^[a-zA-Z0-9_-]{1,64}$"#, options: .regularExpression) != nil else {
            return nil
        }
        return name
    }

    var body: some View {
        Form {
            Section {
                TextField("房间名或 Stripchat 房间链接", text: $input)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .onSubmit(openRoom)
                Button("进入直播间", action: openRoom)
                    .disabled(roomName == nil)
            } footer: {
                Text(input.isEmpty || roomName != nil
                     ? "打开过的房间会保存在最近观看中，可收藏常用房间。"
                     : "请检查房间名，或粘贴完整的 HTTPS 房间链接。")
            }
            if !store.favorites.isEmpty {
                Section("收藏") {
                    ForEach(store.favorites) { saved in roomRow(saved) }
                }
            }
            if !store.history.isEmpty {
                Section("最近观看") {
                    ForEach(store.history) { saved in roomRow(saved) }
                }
            }
            NavigationLink("用直链播放") {
                PlayerScreen()
                    .navigationTitle("直链播放")
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
        .navigationTitle("直播间")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Task { await refreshStatuses() }
                } label: {
                    if checking {
                        ProgressView()
                    } else {
                        Label("刷新开播状态", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(store.rooms.isEmpty || checking)
            }
        }
        .task(id: store.rooms.map(\.username).joined(separator: ",")) {
            await refreshStatuses()
        }
    }

    private func roomRow(_ saved: SavedRoom) -> some View {
        HStack(spacing: 12) {
            Button {
                open(saved.username)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(saved.username)
                        .foregroundStyle(.primary)
                    statusView(for: saved.username)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button {
                store.toggleFavorite(saved.username)
            } label: {
                Image(systemName: saved.isFavorite ? "star.fill" : "star")
                    .foregroundStyle(saved.isFavorite ? .yellow : .secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(saved.isFavorite ? "取消收藏" : "收藏")
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                store.remove(saved.username)
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func statusView(for username: String) -> some View {
        if let status = statuses[username] {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor(status))
                    .frame(width: 8, height: 8)
                Text(status.title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            Text(checking ? "检查中…" : "开播状态未检查")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
    }

    private func statusColor(_ status: RoomLiveStatus) -> Color {
        switch status {
        case .live: return .green
        case .privateShow: return .orange
        case .offline, .notFound: return .gray
        case .unknown: return .red
        }
    }

    @MainActor
    private func refreshStatuses() async {
        let names = store.rooms.map(\.username)
        guard !names.isEmpty, !checking else { return }
        checking = true
        defer { checking = false }
        var results: [String: RoomLiveStatus] = [:]
        await withTaskGroup(of: (String, RoomLiveStatus).self) { group in
            for name in names {
                group.addTask {
                    (name, await RoomStatusChecker.check(name))
                }
            }
            for await (name, status) in group {
                results[name] = status
            }
        }
        statuses = results
    }

    private func open(_ name: String) {
        store.recordOpen(name)
        room = name
    }

    private func openRoom() {
        if let roomName { open(roomName) }
    }
}

private struct PlayerScreen: View {
    @State private var streamAddress = ""
    @State private var player = AVPlayer()
    @State private var playbackError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VideoPlayer(player: player)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .background(.black)

                TextField("直播流地址（HTTPS）", text: $streamAddress)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.go)
                    .onSubmit(play)

                Button("播放", action: play)
                    .buttonStyle(.borderedProminent)
                    .disabled(streamAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if let playbackError {
                    Text(playbackError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
            .padding()
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime)) { notification in
            guard let item = notification.object as? AVPlayerItem, item === player.currentItem else {
                return
            }
            playbackError = "播放失败，请检查直播地址是否仍然有效。"
        }
        .onDisappear { player.pause() }
    }

    private func play() {
        let address = streamAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: address), url.scheme?.lowercased() == "https", url.host != nil else {
            playbackError = "请输入有效的 HTTPS 直播流地址。"
            return
        }

        playbackError = nil
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
        player.play()
    }
}
