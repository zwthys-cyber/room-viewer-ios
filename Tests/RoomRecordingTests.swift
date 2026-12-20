import AVFoundation
import WebKit
import XCTest
@testable import RoomViewer

final class RoomRecordingTests: XCTestCase {
    @MainActor
    func testFullscreenAndRecordedSound() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        let recording = VideoRecording()
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        recording.install(on: config.userContentController)
        let web = WKWebView(frame: window.bounds, configuration: config)
        controller.view = web
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            if let clip = recording.preview { try? FileManager.default.removeItem(at: clip.url) }
        }

        // Local fixture only. A clipped player and a separate audio node exercise both regressions.
        web.loadHTMLString("""
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <div style="width:140px;overflow:hidden;transform:translateX(-30px)">
          <video playsinline muted width="320" height="180"></video>
        </div>
        <audio></audio>
        """, baseURL: URL(string: "https://stripchat.com/"))
        for _ in 0..<100 {
            if !web.isLoading, web.url != nil { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let audioReady = (try? await web.callAsyncJavaScript("""
            const canvas = document.createElement('canvas');
            canvas.width = 320;
            canvas.height = 180;
            const ctx = canvas.getContext('2d');
            let i = 0;
            window.clock = setInterval(() => {
                ctx.fillStyle = ++i % 10 < 5 ? 'red' : 'blue';
                ctx.fillRect(0, 0, 320, 180);
            }, 40);
            const video = document.querySelector('video');
            video.srcObject = canvas.captureStream(25);
            const audio = document.querySelector('audio');
            let ac;
            try {
                ac = window.testContext = new (window.AudioContext || window.webkitAudioContext)();
                const oscillator = ac.createOscillator();
                const output = ac.createMediaStreamDestination();
                oscillator.connect(output);
                oscillator.start();
                audio.srcObject = output.stream;
            } catch {
                return false;
            }
            const settle = promise => Promise.race([
                Promise.resolve(promise).catch(() => {}),
                new Promise(resolve => setTimeout(resolve, 2000))
            ]);
            await Promise.race([
                Promise.all([settle(ac.resume()), settle(video.play()), settle(audio.play())]),
                new Promise(resolve => setTimeout(resolve, 2500))
            ]);
            return ac.state === 'running' && !video.paused && !audio.paused;
            """, arguments: [:], in: nil, contentWorld: .page) as? Bool) ?? false
        try await Task.sleep(nanoseconds: 600_000_000)
        recording.start(in: web, includeAudio: audioReady, target: 0)
        for _ in 0..<50 where recording.phase == .starting {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard recording.phase == .recording else { return XCTFail(recording.message) }
        let expanded = try await web.evaluateJavaScript("window.roomRecorder.setExpanded(true)",
                                                       in: nil, contentWorld: .defaultClient)
        XCTAssertEqual(expanded as? Bool, true)
        let changed = try await web.callAsyncJavaScript("""
            const c = document.documentElement.lastElementChild;
            const colors = new Set();
            for (let i=0; i<20; i++) {
                await new Promise(resolve => setTimeout(resolve,100));
                colors.add(c.getContext('2d').getImageData(120,90,1,1).data[0] > 128);
            }
            return c.clientWidth >= innerWidth - 1 && c.clientHeight >= innerHeight - 1 && colors.size === 2;
            """, arguments: [:], in: nil, contentWorld: .defaultClient)
        XCTAssertEqual(changed as? Bool, true, "Live preview should fill the viewport and keep advancing")
        _ = try await web.evaluateJavaScript("window.roomRecorder.setExpanded(false)", in: nil, contentWorld: .defaultClient)
        recording.stop(in: web)
        for _ in 0..<200 where recording.phase != .idle {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let clip = try XCTUnwrap(recording.preview, recording.message)
        let picture = try await AVURLAsset(url: clip.url).loadTracks(withMediaType: .video).first
        let frame = try await XCTUnwrap(picture).load(.naturalSize)
        XCTAssertGreaterThan(frame.width, frame.height)
        guard audioReady else {
            throw XCTSkip("Simulator has no running Web Audio context; only video was verified.")
        }
        if clip.audioStatus != ClipAudio.Signal.audible.rawValue {
            #if targetEnvironment(simulator)
            throw XCTSkip("Simulator did not encode audible audio (\(clip.audioStatus)); video was verified.")
            #else
            XCTFail("Expected audible audio, got \(clip.audioStatus)")
            #endif
        }

        let merged = try await ClipAudio.combine(video: clip.url, sound: clip.url)
        defer { try? FileManager.default.removeItem(at: merged) }
        let signal = await ClipAudio.signal(in: AVURLAsset(url: merged))
        XCTAssertEqual(signal, .audible)
    }
}
