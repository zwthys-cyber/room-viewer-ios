import SwiftUI
import WebKit

@main
struct RoomViewerApp: App {
    var body: some Scene {
        WindowGroup {
            NavigationStack {
                RoomPage()
                    .navigationTitle("iu_uzz")
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
    }
}

private struct RoomPage: UIViewRepresentable {
    private let roomURL = URL(string: "https://zh.stripchat.com/iu_uzz")!

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.load(URLRequest(url: roomURL))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}
}
