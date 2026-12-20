import AVKit
import SwiftUI

@main
struct RoomViewerApp: App {
    var body: some Scene {
        WindowGroup {
            NavigationStack {
                PlayerScreen()
                    .navigationTitle("直播播放器")
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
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
