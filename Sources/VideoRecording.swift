import AVKit
import Photos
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
    @State private var savingToPhotos = false
    @State private var savedToPhotos = false
    @State private var saveError: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                if savedToPhotos {
                    Spacer()
                    Label("已保存到相册", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Spacer()
                } else {
                    VideoPlayer(player: player)
                }
                Text("\(clip.dimensions) · \(clip.audioStatus)")
                    .font(.subheadline.monospacedDigit())
                if !savedToPhotos {
                    Text("当前保存在「文件」的 Room Viewer / Recordings 中。保存到相册后，录像会移到相册。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                    if let saveError {
                        Text(saveError).font(.footnote).foregroundStyle(.red).padding(.horizontal)
                    }
                    HStack(spacing: 24) {
                        Button {
                            Task { await saveToPhotos() }
                        } label: {
                            Label(savingToPhotos ? "正在保存" : "保存到相册", systemImage: "photo.badge.plus")
                        }
                        .buttonStyle(.borderedProminent)
                        ShareLink(item: clip.url) {
                            Label("分享", systemImage: "square.and.arrow.up")
                        }
                    }
                    .disabled(savingToPhotos)
                }
            }
            .padding(.bottom)
            .navigationTitle("录制预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("完成") { dismiss() }.disabled(savingToPhotos)
            }
            .interactiveDismissDisabled(savingToPhotos)
            .onAppear {
                guard !savedToPhotos, !savingToPhotos else { return }
                let audio = AVAudioSession.sharedInstance()
                try? audio.setCategory(.playback, mode: .moviePlayback)
                try? audio.setActive(true)
                player.isMuted = false
                player.volume = 1
                player.replaceCurrentItem(with: AVPlayerItem(url: clip.url))
                player.play()
            }
            .onDisappear { player.pause() }
        }
    }

    @MainActor
    private func saveToPhotos() async {
        guard !savingToPhotos, !savedToPhotos else { return }
        savingToPhotos = true
        defer { savingToPhotos = false }
        saveError = nil
        player.pause()
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            saveError = "请在系统设置中允许添加照片。录像已保留在「文件」中。"
            return
        }
        player.replaceCurrentItem(with: nil)
        let url = clip.url
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = true
                PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: options)
            }
            savedToPhotos = true
        } catch {
            saveError = "未能保存到相册，原文件已保留。\(error.localizedDescription)"
            player.replaceCurrentItem(with: AVPlayerItem(url: url))
        }
    }
}

@MainActor
final class VideoRecording: NSObject, ObservableObject, WKScriptMessageHandlerWithReply {
    enum Phase { case idle, starting, recording, stopping, saving }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var message = ""
    @Published var preview: RecordedClip?

    var onPreviewStalled: (() -> Void)?
    private var handle: FileHandle?
    private var temporaryURL: URL?
    private var audioHandle: FileHandle?
    private var audioURL: URL?
    private var timeout: Task<Void, Never>?
    private var sessionID: String?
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
              let source = try? String(contentsOf: script, encoding: .utf8),
              let parser = Bundle.main.url(forResource: "MSEAudio", withExtension: "js"),
              let parserSource = try? String(contentsOf: parser, encoding: .utf8),
              let bridge = Bundle.main.url(forResource: "AudioBridge", withExtension: "js"),
              let bridgeSource = try? String(contentsOf: bridge, encoding: .utf8) else {
            message = "录制组件加载失败。"
            return
        }
        controller.addScriptMessageHandler(self, contentWorld: world, name: "videoRecording")
        controller.addScriptMessageHandler(self, contentWorld: .page, name: "roomAudio")
        // MSE tracking and Web Audio must live in the site's own world to share
        // its media pipeline and user activation. The recording script stays
        // isolated from the site.
        controller.addUserScript(WKUserScript(source: parserSource, injectionTime: .atDocumentStart,
                                               forMainFrameOnly: true, in: .page))
        controller.addUserScript(WKUserScript(source: bridgeSource, injectionTime: .atDocumentStart,
                                               forMainFrameOnly: true, in: .page))
        controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentEnd,
                                               forMainFrameOnly: true, in: world))
    }

    func start(in webView: WKWebView, includeAudio: Bool, target: Int, frameRate: Int = 0) {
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
        let arguments: [String: Any] = ["id": id, "includeAudio": includeAudio,
                                         "target": target, "maxFps": frameRate]
        webView.callAsyncJavaScript("return await window.roomRecorder?.start(id, includeAudio, target, maxFps)", arguments: arguments,
                                    in: nil, in: world) { [weak self] result in
            guard let self, self.sessionID == id, self.phase == .starting else { return }
            guard let reason = (try? result.get()) as? String else {
                self.reset("当前页面不支持录制，请重新加载直播间。")
                return
            }
            if reason.isEmpty {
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
        guard message.frameInfo.isMainFrame else {
            replyHandler(nil, "Invalid recording message")
            return
        }
        if message.name == "roomAudio" {
            guard let data = message.body as? [String: String],
                  data["event"] == "chunk", let id = data["id"], id == sessionID,
                  phase != .idle, phase != .saving,
                  let encoded = data["data"], encoded.count <= 262144,
                  let bytes = Data(base64Encoded: encoded) else {
                replyHandler(nil, "Inactive audio recording")
                return
            }
            do {
                if audioHandle == nil {
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent(id + ".audio.mp4")
                    try Data().write(to: url, options: .withoutOverwriting)
                    audioHandle = try FileHandle(forWritingTo: url)
                    audioURL = url
                }
                try audioHandle?.write(contentsOf: bytes)
                replyHandler(true, nil)
            } catch {
                replyHandler(nil, "Audio write failed")
            }
            return
        }
        guard let data = message.body as? [String: String] else {
            replyHandler(nil, "Invalid recording message")
            return
        }
        if data["event"] == "previewStalled" {
            onPreviewStalled?()
            replyHandler(true, nil)
            return
        }
        guard let id = sessionID, data["id"] == id, phase != .saving, let handle else {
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
        do {
            try handle?.close()
            handle = nil
            try audioHandle?.close()
            audioHandle = nil
            let audio = audioURL
            audioURL = nil
            var signal = await ClipAudio.signal(in: AVURLAsset(url: file))
            var videoURL = file
            if let audio {
                if let result = try? await ClipAudio.combine(video: file, sound: audio) {
                    let candidateSignal = await ClipAudio.signal(in: AVURLAsset(url: result))
                    if candidateSignal == .audible || (signal == .missing && candidateSignal != .missing) {
                        videoURL = result
                        signal = candidateSignal
                    } else {
                        try? FileManager.default.removeItem(at: result)
                    }
                }
                try? FileManager.default.removeItem(at: audio)
            }
            let asset = AVURLAsset(url: videoURL)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let duration = try await asset.load(.duration)
            guard let video = tracks.first, duration.seconds > 0, try await asset.load(.isPlayable) else {
                if videoURL != file { try? FileManager.default.removeItem(at: videoURL) }
                reset("视频过短或没有可播放的画面。")
                return
            }
            let size = try await video.load(.naturalSize)
            let audioStatus = signal.rawValue
            let directory = URL.documentsDirectory.appendingPathComponent("Recordings", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = directory.appendingPathComponent(file.lastPathComponent)
            try FileManager.default.moveItem(at: videoURL, to: destination)
            if videoURL != file { try? FileManager.default.removeItem(at: file) }
            temporaryURL = nil
            reset("")
            preview = RecordedClip(url: destination, dimensions: "\(Int(size.width)) × \(Int(size.height))",
                                   audioStatus: audioStatus)
        } catch {
            reset("录像保存失败。\(error.localizedDescription)")
        }
    }

    private func reset(_ reason: String) {
        timeout?.cancel()
        timeout = nil
        try? handle?.close()
        handle = nil
        try? audioHandle?.close()
        audioHandle = nil
        if let audioURL { try? FileManager.default.removeItem(at: audioURL) }
        audioURL = nil
        if let temporaryURL { try? FileManager.default.removeItem(at: temporaryURL) }
        temporaryURL = nil
        sessionID = nil
        phase = .idle
        message = reason
    }
}
