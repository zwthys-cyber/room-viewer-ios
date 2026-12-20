import AVFoundation
import Combine
import SwiftUI
import WebKit

struct RoomScreen: View {
    let name: String
    let close: () -> Void
    @StateObject private var session = RoomSession()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("recordPlayerAudio") private var includeAudio = true
    @AppStorage("useAppAudio") private var useAppAudio = true

    var body: some View {
        VStack(spacing: 0) {
            if let error = session.failure {
                Spacer()
                Text(error).foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
                Button("重新加载") { session.open(name) }
                    .buttonStyle(.borderedProminent)
                Spacer()
            } else {
                RoomSurface(webView: session.webView)
                    .overlay(alignment: .top) {
                        if session.loading { ProgressView().padding() }
                    }
                    .overlay(alignment: .topTrailing) {
                        if session.expanded {
                            HStack {
                                if session.recording.phase == .idle {
                                    Button { session.rotate() } label: {
                                        Label("旋转画面", systemImage: "rotate.right")
                                    }
                                }
                                Button {
                                    if session.recording.phase == .recording {
                                        session.recording.stop(in: session.webView)
                                    } else {
                                        session.recording.start(in: session.webView, includeAudio: includeAudio,
                                                                useAppAudio: useAppAudio, target: session.target)
                                    }
                                } label: {
                                    Label(session.recording.label, systemImage: session.recording.phase == .recording
                                          ? "stop.fill" : "record.circle")
                                }
                                .disabled(session.recording.phase != .idle && session.recording.phase != .recording)
                                .tint(.red)
                                Button { session.fullScreen() } label: {
                                    Label("退出全屏", systemImage: "arrow.down.right.and.arrow.up.left")
                                }
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderedProminent)
                            .padding(8)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if session.expanded && !session.recording.message.isEmpty {
                            Text(session.recording.message).font(.footnote).padding(8).background(.thinMaterial)
                        }
                    }
                if !session.expanded && !session.notice.isEmpty {
                    Text(session.notice)
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                        .padding(8)
                }
                if !session.expanded {
                    RecordingControls(recording: session.recording, webView: session.webView,
                                      loading: session.loading || session.selecting, target: $session.target,
                                      includeAudio: $includeAudio, useAppAudio: $useAppAudio)
                    HStack {
                        Button(session.selecting ? "取消选择" : "最高画质") {
                            session.toggleQualitySelection()
                        }
                        .disabled(session.recording.phase != .idle)
                        Spacer()
                        Button { session.fullScreen() } label: {
                            Label("全屏", systemImage: "arrow.up.left.and.arrow.down.right")
                        }
                    }
                    .disabled(session.loading)
                    .padding(.horizontal)
                    .frame(minHeight: 48)
                }
            }
        }
        .toolbar(session.expanded ? .hidden : .visible, for: .navigationBar)
        .statusBarHidden(session.expanded)
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button { session.stop(); close() } label: {
                    Label("返回", systemImage: "chevron.left")
                }
                .disabled(session.recording.phase != .idle)
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { session.open(name) } label: {
                    Label("重新加载房间", systemImage: "arrow.clockwise")
                }
                .disabled(session.recording.phase != .idle)
            }
        }
        .sheet(item: Binding(get: { session.recording.preview }, set: { session.recording.preview = $0 })) { clip in
            ClipPreview(clip: clip)
                .onAppear { session.webView.setAllMediaPlaybackSuspended(true, completionHandler: nil) }
                .onDisappear { session.webView.setAllMediaPlaybackSuspended(false, completionHandler: nil) }
        }
        .onAppear {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            if session.webView.url == nil { session.open(name) }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background { session.recording.stop(in: session.webView) }
        }
    }
}

private struct RecordingControls: View {
    @ObservedObject var recording: VideoRecording
    let webView: WKWebView
    let loading: Bool
    @Binding var target: Int
    @Binding var includeAudio: Bool
    @Binding var useAppAudio: Bool
    @State private var dimensions: [Int] = []

    private var waiting: Bool {
        target > 0 && (dimensions.min() ?? 0) < target && recording.phase == .idle
    }

    var body: some View {
        HStack {
            if dimensions.count == 2 {
                Text("\(dimensions[0]) × \(dimensions[1])")
                    .font(.footnote.monospacedDigit())
                    .accessibilityLabel("播放分辨率 \(dimensions[0]) 乘 \(dimensions[1])")
            }
            Spacer()
            Menu {
                Button("自动选音") { includeAudio = true; useAppAudio = true }
                Button("播放器原声") { includeAudio = true; useAppAudio = false }
                Button("静音") { includeAudio = false }
            } label: {
                Label(includeAudio ? (useAppAudio ? "自动选音" : "播放器原声") : "静音",
                      systemImage: includeAudio ? "speaker.wave.2" : "speaker.slash")
                    .frame(minHeight: 40)
            }
            .disabled(recording.phase != .idle)
        }
        .padding(.horizontal)
        .task(id: loading) {
            dimensions = []
            guard !loading else { return }
            while !Task.isCancelled {
                let value = try? await webView.evaluateJavaScript(
                    "window.roomRecorder?.dimensions()", in: nil, contentWorld: .defaultClient
                )
                guard !Task.isCancelled else { return }
                let size = value as? [Int] ?? []
                if size != dimensions { dimensions = size }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        if waiting {
            Button("正在等待 \(target)p · 取消等待") { target = 0 }
                .font(.footnote)
        }
        if !recording.message.isEmpty {
            Text(recording.message).font(.footnote).padding(.horizontal)
        }
        Button {
            if recording.phase == .recording {
                recording.stop(in: webView)
            } else {
                recording.start(in: webView, includeAudio: includeAudio, useAppAudio: useAppAudio, target: target)
            }
        } label: {
            Label(recording.label, systemImage: recording.phase == .recording ? "stop.fill" : "record.circle")
                .frame(maxWidth: .infinity, minHeight: 30)
        }
        .buttonStyle(.borderedProminent)
        .tint(.red)
        .padding(.horizontal)
        .padding(.top, 6)
        .disabled(recording.phase == .idle ? (loading || waiting) : recording.phase != .recording)
    }
}

private struct RoomSurface: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

@MainActor
private final class RoomSession: NSObject, ObservableObject, WKNavigationDelegate {
    let webView: WKWebView
    let recording = VideoRecording()
    private var recordingUpdates: AnyCancellable?
    @Published var loading = true
    @Published var failure: String?
    @Published var notice = ""
    @Published var expanded = false
    @Published var selecting = false
    @Published var target = 0
    private var selectionTask: Task<Void, Never>?

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.preferences.isElementFullscreenEnabled = true
        recording.install(on: configuration.userContentController)
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        recordingUpdates = recording.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }
        recording.onPreviewStalled = { [weak self] in
            self?.setExpanded(false)
            self?.notice = "全屏画面停止更新，已返回播放器。"
        }
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
    }

    func open(_ name: String) {
        guard let url = URL(string: "https://stripchat.com/\(name)") else { return }
        cancelSelection()
        loading = true
        failure = nil
        webView.load(URLRequest(url: url))
    }

    func stop() {
        cancelSelection()
        webView.stopLoading()
        webView.pauseAllMediaPlayback(completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        setExpanded(false)
        recording.interrupted()
        target = 0
        cancelSelection()
        loading = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        showFailure(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        showFailure(error)
    }

    private func showFailure(_ error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        setExpanded(false)
        recording.interrupted()
        cancelSelection()
        loading = false
        failure = error.localizedDescription
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        setExpanded(false)
        recording.interrupted()
        cancelSelection()
        failure = "播放器已停止，请重新加载。"
    }

    private func cancelSelection() {
        selectionTask?.cancel()
        selectionTask = nil
        selecting = false
        notice = ""
    }

    func toggleQualitySelection() {
        if selecting {
            cancelSelection()
            return
        }
        selecting = true
        target = 0
        notice = "请在 20 秒内打开播放器的画质菜单，保持列表展开。"
        selectionTask = Task {
            for _ in 0..<40 {
                guard !Task.isCancelled else { return }
                let result = try? await webView.evaluateJavaScript(
                    Self.selectHighest, in: nil, contentWorld: .defaultClient
                )
                guard !Task.isCancelled else { return }
                if let label = result as? String {
                    selecting = false
                    target = Int(label.prefix(while: { $0.isNumber })) ?? 0
                    notice = "已请求 \(label)"
                    return
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            guard !Task.isCancelled else { return }
            selecting = false
            notice = "未识别到画质列表，请在播放器内手动选择最高档。"
        }
    }

    private func setExpanded(_ value: Bool) {
        expanded = value
        webView.scrollView.isScrollEnabled = !value
    }

    func rotate() {
        webView.evaluateJavaScript("window.roomRecorder?.rotate()", in: nil, in: .defaultClient, completionHandler: nil)
    }

    func fullScreen() {
        cancelSelection()
        let expand = !expanded
        webView.callAsyncJavaScript("return window.roomRecorder?.setExpanded(expand)",
                                    arguments: ["expand": expand], in: nil, in: .defaultClient) { [weak self] result in
            guard let self else { return }
            if !expand || (try? result.get()) as? Bool == true {
                self.setExpanded(expand)
            } else {
                self.notice = "请先播放视频，再进入全屏。"
            }
        }
    }

    // Only interact with visible resolution options in one menu on the official site.
    private static let selectHighest = #"""
    (() => {
        if (!/(^|\.)stripchat\.com$/.test(location.hostname) || location.protocol !== 'https:') return null;
        const groups = new Map();
        const nodes = document.querySelectorAll(
            'button, [role="option"], [role="radio"], [role="menuitemradio"], [role="menuitem"], li, [data-quality]'
        );
        for (const node of nodes) {
            const label = (node.innerText || node.getAttribute('aria-label') || '').trim();
            const match = /^(\d{3,4})p(?:\s*(\d{2,3})(?:\s*fps)?)?(?:\s+(?:HD|FHD|UHD))?$/i.exec(label);
            if (!match || node.closest('a, form, [hidden], [inert], [disabled], [aria-disabled="true"], [aria-hidden="true"]')) continue;
            const rect = node.getBoundingClientRect();
            const hit = document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2);
            if (!rect.width || !rect.height || !hit || !node.contains(hit)) continue;
            const menu = node.closest('[role="menu"], [role="listbox"], [role="radiogroup"], ul, ol') || node.parentElement;
            if (!menu) continue;
            if (!groups.has(menu)) groups.set(menu, []);
            groups.get(menu).push({node, label, height: Number(match[1]), fps: Number(match[2] || 0)});
        }
        const menus = [...groups.values()].filter(items => new Set(items.map(item => item.height)).size >= 2);
        if (menus.length !== 1) return null;
        const [best] = menus[0].sort((a, b) => b.height - a.height || b.fps - a.fps);
        if (best.node.getAttribute('aria-checked') !== 'true' && best.node.getAttribute('aria-selected') !== 'true') {
            best.node.click();
        }
        return best.label;
    })()
    """#
}
