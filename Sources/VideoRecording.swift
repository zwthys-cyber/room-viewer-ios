import AVKit
import SwiftUI
import WebKit

struct RecordedClip: Identifiable {
    let url: URL
    let dimensions: String
    let audioStatus: String
    var id: URL { url }
}

struct ClipPreview: View {
    let clip: RecordedClip
    @Environment(\.dismiss) private var dismiss
    @State private var player = AVPlayer()

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                VideoPlayer(player: player)
                Text("\(clip.dimensions) · \(clip.audioStatus)")
                    .font(.subheadline.monospacedDigit())
                Text("已保存到「文件」中的 Room Viewer / Recordings")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                ShareLink(item: clip.url) {
                    Label("分享或另存为", systemImage: "square.and.arrow.up")
                }
                .padding(.bottom)
            }
            .navigationTitle("录制预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("完成") { dismiss() }
            }
            .onAppear {
                player.replaceCurrentItem(with: AVPlayerItem(url: clip.url))
                player.play()
            }
            .onDisappear { player.pause() }
        }
    }
}

@MainActor
final class VideoRecording: NSObject, ObservableObject, WKScriptMessageHandlerWithReply {
    enum Phase { case idle, starting, recording, stopping, saving }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var message = ""
    @Published var preview: RecordedClip?

    private var handle: FileHandle?
    private var temporaryURL: URL?
    private var timeout: Task<Void, Never>?
    private var sessionID: String?
    private var appSound: AppSoundCapture?
    private let world = WKContentWorld.defaultClient

    var label: String {
        switch phase {
        case .idle: return "开始录制"
        case .starting: return "准备中"
        case .recording: return "停止录制"
        case .stopping, .saving: return "保存中"
        }
    }

    func install(on controller: WKUserContentController) {
        guard let script = Bundle.main.url(forResource: "Recorder", withExtension: "js"),
              let source = try? String(contentsOf: script, encoding: .utf8) else {
            message = "录制组件加载失败。"
            return
        }
        controller.addScriptMessageHandler(self, contentWorld: world, name: "videoRecording")
        controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentEnd,
                                               forMainFrameOnly: true, in: world))
    }

    func start(in webView: WKWebView, includeAudio: Bool, useAppAudio: Bool, target: Int) {
        guard phase == .idle else { return }
        let id = UUID().uuidString
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(id + ".mp4")
        do {
            try Data().write(to: file, options: .withoutOverwriting)
            handle = try FileHandle(forWritingTo: file)
        } catch {
            try? FileManager.default.removeItem(at: file)
            message = "无法创建录像，请检查手机存储空间。"
            return
        }
        sessionID = id
        temporaryURL = file
        message = ""
        phase = .starting
        guard includeAudio && useAppAudio else {
            startVideo(in: webView, id: id, includeAudio: includeAudio, target: target)
            return
        }
        Task {
            do {
                let ready = try await webView.evaluateJavaScript(
                    "window.roomRecorder?.audioReady()", in: nil, contentWorld: world
                )
                guard sessionID == id, phase == .starting else { return }
                guard ready as? Bool == true else {
                    reset("请先播放视频并打开直播声音。")
                    return
                }
                let capture = try AppSoundCapture(video: file)
                try await capture.prepare()
                guard sessionID == id, phase == .starting else {
                    _ = await capture.finish()
                    return
                }
                appSound = capture
                startVideo(in: webView, id: id, includeAudio: false, target: target)
            } catch {
                if sessionID == id { reset("无法启动 App 内录，可切换到「播放器原声」。") }
            }
        }
    }

    private func startVideo(in webView: WKWebView, id: String, includeAudio: Bool, target: Int) {
        let arguments: [String: Any] = ["id": id, "includeAudio": includeAudio, "target": target]
        webView.callAsyncJavaScript("return await window.roomRecorder?.start(id, includeAudio, target)", arguments: arguments,
                                    in: nil, in: world) { [weak self] result in
            guard let self, self.sessionID == id, self.phase == .starting else { return }
            guard let reason = (try? result.get()) as? String else {
                self.reset("当前页面不支持录制，请重新加载直播间。")
                return
            }
            if reason.isEmpty {
                self.appSound?.begin()
                self.phase = .recording
            } else {
                self.reset(reason)
            }
        }
    }

    func stop(in webView: WKWebView) {
        guard let id = sessionID, phase == .recording || phase == .starting else { return }
        phase = .stopping
        timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled, self?.sessionID == id, self?.phase == .stopping else { return }
            self?.reset("录制结束超时，未生成完整视频。")
        }
        webView.callAsyncJavaScript("return window.roomRecorder?.stop(id)", arguments: ["id": id],
                                    in: nil, in: world) { [weak self] result in
            guard let self, self.sessionID == id, self.phase == .stopping else { return }
            if (try? result.get()) as? Bool != true {
                self.reset("播放器已关闭，未生成完整视频。")
            }
        }
    }

    func interrupted() {
        if phase != .idle && phase != .saving { reset("页面已切换，录制中断。") }
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard message.frameInfo.isMainFrame, let data = message.body as? [String: String],
              let id = sessionID, data["id"] == id, phase != .saving, let handle else {
            replyHandler(nil, "Inactive recording")
            return
        }
        switch data["event"] {
        case "chunk":
            guard let encoded = data["data"], encoded.count <= 262144,
                  let bytes = Data(base64Encoded: encoded) else {
                reset("视频数据不完整。")
                replyHandler(nil, "Invalid chunk")
                return
            }
            do {
                try handle.write(contentsOf: bytes)
                replyHandler(true, nil)
            } catch {
                reset("录像写入失败，请检查手机存储空间。")
                replyHandler(nil, "Write failed")
            }
        case "finished":
            phase = .saving
            timeout?.cancel()
            replyHandler(true, nil)
            Task { await save() }
        default:
            reset("播放器无法继续录制。")
            replyHandler(true, nil)
        }
    }

    private func save() async {
        guard let file = temporaryURL else { return }
        let capture = appSound
        appSound = nil
        let sound = await capture?.finish()
        defer { withExtendedLifetime(capture) {} }
        do {
            try handle?.close()
            handle = nil
            let combined: URL?
            if let sound {
                combined = try? await ClipAudio.combine(video: file, sound: sound)
            } else {
                combined = nil
            }
            defer {
                if let combined { try? FileManager.default.removeItem(at: combined) }
            }
            let asset = AVURLAsset(url: combined ?? file)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let duration = try await asset.load(.duration)
            guard let video = tracks.first, duration.seconds > 0, try await asset.load(.isPlayable) else {
                reset("视频过短或没有可播放的画面。")
                return
            }
            let size = try await video.load(.naturalSize)
            let audioStatus: String
            if capture != nil && combined == nil {
                audioStatus = "App 内录未成功，可改用播放器原声"
            } else {
                audioStatus = await ClipAudio.signalDescription(in: asset)
            }
            let directory = URL.documentsDirectory.appendingPathComponent("Recordings", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = directory.appendingPathComponent(file.lastPathComponent)
            try FileManager.default.moveItem(at: combined ?? file, to: destination)
            if combined == nil { temporaryURL = nil }
            reset("")
            preview = RecordedClip(url: destination, dimensions: "\(Int(size.width)) × \(Int(size.height))",
                                   audioStatus: audioStatus)
        } catch {
            reset("录像保存失败。\(error.localizedDescription)")
        }
    }

    private func reset(_ reason: String) {
        if let capture = appSound {
            appSound = nil
            Task { _ = await capture.finish() }
        }
        timeout?.cancel()
        timeout = nil
        try? handle?.close()
        handle = nil
        if let temporaryURL { try? FileManager.default.removeItem(at: temporaryURL) }
        temporaryURL = nil
        sessionID = nil
        phase = .idle
        message = reason
    }
}
