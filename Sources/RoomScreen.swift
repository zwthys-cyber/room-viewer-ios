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
    @AppStorage("recordFrameRate") private var frameRate = 0
    @State private var isFavorite = false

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
                                                                target: session.target, frameRate: frameRate)
                                    }
                                } label: {
                                    Label(session.recording.label, systemImage: session.recording.phase == .recording
                                          ? "stop.fill" : "record.circle")
                                }
                                .disabled(session.recording.phase != .idle && session.recording.phase != .recording)
                                .tint(.red)
                                Button { session.pictureInPicture() } label: {
                                    Label("画中画", systemImage: "pip.enter")
                                }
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
                                      includeAudio: $includeAudio, frameRate: $frameRate)
                    HStack {
                        Button(session.selecting ? "取消选择" : "最高画质") {
                            session.toggleQualitySelection()
                        }
                        .disabled(session.recording.phase != .idle)
                        Spacer()
                        Button { session.pictureInPicture() } label: {
                            Label("画中画", systemImage: "pip.enter")
                        }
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
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button {
                    RoomStore.shared.toggleFavorite(name)
                    isFavorite = RoomStore.shared.isFavorite(name)
                } label: {
                    Label(isFavorite ? "取消收藏" : "收藏", systemImage: isFavorite ? "star.fill" : "star")
                }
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
            RoomStore.shared.recordOpen(name)
            isFavorite = RoomStore.shared.isFavorite(name)
            if session.webView.url == nil { session.open(name) }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                session.recording.stop(in: session.webView)
            } else if phase == .active {
                try? AVAudioSession.sharedInstance().setActive(true)
                if session.failure != nil {
                    session.open(name)
                } else {
                    session.resumeAfterBackground()
                }
            }
        }
    }
}

private struct RecordingControls: View {
    @ObservedObject var recording: VideoRecording
    let webView: WKWebView
    let loading: Bool
    @Binding var target: Int
    @Binding var includeAudio: Bool
    @Binding var frameRate: Int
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
                Button("录制原声") { includeAudio = true }
                Button("静音") { includeAudio = false }
            } label: {
                Label(includeAudio ? "录制原声" : "静音",
                      systemImage: includeAudio ? "speaker.wave.2" : "speaker.slash")
                    .frame(minHeight: 40)
            }
            .disabled(recording.phase != .idle)
            Menu {
                Button("跟随源帧率") { frameRate = 0 }
                Button("30 帧") { frameRate = 30 }
                Button("60 帧") { frameRate = 60 }
                Button("120 帧（高帧率）") { frameRate = 120 }
            } label: {
                Label(frameRate == 0 ? "跟随源帧率" : "\(frameRate) fps",
                      systemImage: "speedometer")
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
                recording.start(in: webView, includeAudio: includeAudio, target: target, frameRate: frameRate)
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
    private var qualityTask: Task<Void, Never>?

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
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
        cancelQualitySelection()
        webView.stopLoading()
        webView.pauseAllMediaPlayback(completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        setExpanded(false)
        recording.interrupted()
        target = 0
        cancelSelection()
        cancelQualitySelection()
        loading = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
        autoSelectHighest()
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
        cancelQualitySelection()
        loading = false
        failure = error.localizedDescription
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        setExpanded(false)
        recording.interrupted()
        cancelSelection()
        cancelQualitySelection()
        failure = "播放器已停止，请重新加载。"
    }

    private func cancelSelection() {
        selectionTask?.cancel()
        selectionTask = nil
        selecting = false
        notice = ""
    }

    private func cancelQualitySelection() {
        qualityTask?.cancel()
        qualityTask = nil
    }

    private func autoSelectHighest() {
        cancelQualitySelection()
        qualityTask = Task { [weak self] in
            for _ in 0..<120 {
                guard !Task.isCancelled else { return }
                guard let self else { return }
                if self.loading || self.selecting || self.expanded ||
                    self.recording.phase != .idle || self.target > 0 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    continue
                }
                let result = try? await self.webView.evaluateJavaScript(
                    Self.selectHighest, in: nil, contentWorld: .defaultClient
                )
                guard !Task.isCancelled else { return }
                if let label = result as? String {
                    let height = Int(label.prefix(while: { $0.isNumber })) ?? 0
                    self.target = height
                    self.notice = "已自动切换到最高画质 \(label)"
                    return
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    func toggleQualitySelection() {
        if selecting {
            cancelSelection()
            return
        }
        cancelQualitySelection()
        selecting = true
        target = 0
        notice = "正在选择最高画质…"
        selectionTask = Task { [weak self] in
            for _ in 0..<40 {
                guard !Task.isCancelled, let self else { return }
                if self.recording.phase != .idle || self.expanded {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    continue
                }
                let result = try? await self.webView.evaluateJavaScript(
                    Self.selectHighest, in: nil, contentWorld: .defaultClient
                )
                guard !Task.isCancelled else { return }
                if let label = result as? String {
                    self.selecting = false
                    self.target = Int(label.prefix(while: { $0.isNumber })) ?? 0
                    self.notice = "已请求 \(label)"
                    return
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            guard !Task.isCancelled, let self else { return }
            self.selecting = false
            self.notice = "未识别到画质列表，请在播放器内手动选择最高档。"
        }
    }

    private func setExpanded(_ value: Bool) {
        expanded = value
        webView.scrollView.isScrollEnabled = !value
    }

    func rotate() {
        webView.evaluateJavaScript("window.roomRecorder?.rotate()", in: nil, in: .defaultClient, completionHandler: nil)
    }

    func resumeAfterBackground() {
        webView.evaluateJavaScript("window.roomRecorder?.resumeAfterBackground()", in: nil, in: .defaultClient,
                                   completionHandler: nil)
    }

    func pictureInPicture() {
        cancelSelection()
        setExpanded(false)
        webView.evaluateJavaScript("window.roomRecorder?.enterPictureInPicture()", in: nil, in: .defaultClient) { [weak self] result in
            guard let self, let entered = result as? Bool, !entered else { return }
            self.notice = "当前播放器不支持画中画。"
        }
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

    // Select the highest resolution in the official site's player menu.
    private static let selectHighest = #"""
    (() => {
        if (!/(^|\.)stripchat\.com$/.test(location.hostname) || location.protocol !== 'https:') return null;
        const parse = node => {
            const raw = (node.getAttribute('data-resolution') || node.innerText ||
                node.getAttribute('aria-label') || '').trim();
            const match = /(\d{3,4})\s*p(?:\s*(\d{1,3}))?/i.exec(raw);
            if (!match) return null;
            const height = Number(match[1]);
            if (height < 144 || height > 4320) return null;
            return {height, fps: Number(match[2] || 0), label: match[0].replace(/\s+/g, '').replace(/P/, 'p')};
        };
        const disabled = node => !!node.closest('[hidden], [inert], [disabled], [aria-disabled="true"], [aria-hidden="true"]');
        const shown = node => {
            if (disabled(node)) return false;
            const rect = node.getBoundingClientRect();
            if (!rect.width || !rect.height) return false;
            const style = getComputedStyle(node);
            if (style.visibility !== 'visible' || Number(style.opacity) === 0) return false;
            const hit = document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2);
            return !!hit && (node.contains(hit) || hit.contains(node));
        };

        // Current player renders its quality list in a dedicated tooltip.
        const tooltipNodes = [...document.querySelectorAll(
            '.player-resolution-tooltip__button--resolution, .player-resolution-tooltip [data-resolution], [data-resolution]'
        )];
        const options = [];
        for (const node of tooltipNodes) {
            if (disabled(node)) continue;
            const rect = node.getBoundingClientRect();
            if (!rect.width || !rect.height) continue;
            const parsed = parse(node);
            if (parsed) options.push({node, ...parsed});
        }
        if (options.length) {
            options.sort((a, b) => b.height - a.height || b.fps - a.fps);
            const best = options[0];
            const active = /--active\b/.test(best.node.className) ||
                best.node.getAttribute('aria-checked') === 'true' ||
                best.node.getAttribute('aria-selected') === 'true';
            if (!active) {
                best.node.click();
            } else {
                const trigger = document.querySelector('.player-resolution');
                if (trigger && document.querySelector('.player-resolution-tooltip')) trigger.click();
            }
            return best.label;
        }

        // Older layouts: a visible resolution option in one menu.
        const groups = new Map();
        const nodes = document.querySelectorAll(
            'button, [role="option"], [role="radio"], [role="menuitemradio"], [role="menuitem"], li, [data-quality]'
        );
        for (const node of nodes) {
            if (!shown(node)) continue;
            const parsed = parse(node);
            if (!parsed) continue;
            const menu = node.closest('[role="menu"], [role="listbox"], [role="radiogroup"], ul, ol') || node.parentElement;
            if (!menu) continue;
            if (!groups.has(menu)) groups.set(menu, []);
            groups.get(menu).push({node, ...parsed});
        }
        const menus = [...groups.values()].filter(items => new Set(items.map(item => item.height)).size >= 2);
        if (menus.length === 1) {
            const [best] = menus[0].sort((a, b) => b.height - a.height || b.fps - a.fps);
            if (best.node.getAttribute('aria-checked') !== 'true' && best.node.getAttribute('aria-selected') !== 'true') {
                best.node.click();
            }
            return best.label;
        }

        // Open the current player's quality tooltip for the next attempt.
        if (document.querySelector('.player-resolution-tooltip')) return null;
        const trigger = [...document.querySelectorAll('.player-resolution, [title="Quality"], [title="画质"]')]
            .find(node => !disabled(node));
        if (trigger) trigger.click();
        return null;
    })()
    """#
}
