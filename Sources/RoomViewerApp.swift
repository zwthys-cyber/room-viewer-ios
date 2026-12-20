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

    private var roomName: String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let name: String
        if let url = URL(string: value), let host = url.host?.lowercased() {
            guard url.scheme?.lowercased() == "https",
                  ["stripchat.com", "www.stripchat.com", "zh.stripchat.com"].contains(host),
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
                     ? "下次启动将自动进入该房间，点返回可清除记录。"
                     : "请检查房间名，或粘贴完整的 HTTPS 房间链接。")
            }
            NavigationLink("用直链播放") {
                PlayerScreen()
                    .navigationTitle("直链播放")
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
        .navigationTitle("直播间")
    }

    private func openRoom() {
        if let roomName { room = roomName }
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
