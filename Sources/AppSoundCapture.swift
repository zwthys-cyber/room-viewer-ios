import AVFoundation
import ReplayKit

// ReplayKit calls the handler on a private queue. Consume each audio buffer
// synchronously while it is valid. No screen frames or microphone samples are stored.
final class AppSoundCapture {
    private let queue = DispatchQueue(label: "RoomViewer.appAudio")
    private let writer: AVAssetWriter
    private var input: AVAssetWriterInput?
    private let url: URL
    private var accepting = false
    private var ownsCapture = false

    init(video: URL) throws {
        url = video.deletingPathExtension().appendingPathExtension("m4a")
        writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
    }

    // ReplayKit may provide mono, 44.1 kHz or 48 kHz depending on the audio route.
    private func startWriter(_ buffer: CMSampleBuffer) -> Bool {
        guard let format = CMSampleBufferGetFormatDescription(buffer),
              let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              description.mSampleRate > 0, description.mChannelsPerFrame > 0 else { return false }
        let channels = min(Int(description.mChannelsPerFrame), 2)
        let track = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: description.mSampleRate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: 80000 * channels
        ], sourceFormatHint: format)
        track.expectsMediaDataInRealTime = true
        guard writer.canAdd(track) else { return false }
        writer.add(track)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(buffer))
        input = track
        return true
    }

    @MainActor
    func prepare() async throws {
        let recorder = RPScreenRecorder.shared()
        guard recorder.isAvailable, !recorder.isRecording else {
            throw CocoaError(.featureUnsupported)
        }
        recorder.isMicrophoneEnabled = false
        recorder.isCameraEnabled = false
        try await recorder.startCapture { [weak self] buffer, type, error in
            guard type == .audioApp, error == nil, let self else { return }
            self.queue.sync { self.append(buffer) }
        }
        ownsCapture = true
    }

    func begin() {
        queue.sync { accepting = true }
    }

    private func append(_ buffer: CMSampleBuffer) {
        guard accepting, CMSampleBufferDataIsReady(buffer) else { return }
        guard CMSampleBufferGetNumSamples(buffer) > 0,
              CMSampleBufferGetPresentationTimeStamp(buffer).isNumeric else { return }
        if input == nil && !startWriter(buffer) {
            accepting = false
            return
        }
        guard let input else { return }
        if input.isReadyForMoreMediaData, !input.append(buffer) { accepting = false }
    }

    @MainActor
    func finish() async -> URL? {
        queue.sync { accepting = false }
        if ownsCapture {
            ownsCapture = false
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                RPScreenRecorder.shared().stopCapture { _ in continuation.resume() }
            }
        }
        if writer.status == .writing {
            input?.markAsFinished()
            await writer.finishWriting()
        }
        return writer.status == .completed ? url : nil
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

enum ClipAudio {
    static func combine(video: URL, sound: URL) async throws -> URL {
        let source = AVURLAsset(url: video)
        let recording = AVURLAsset(url: sound)
        let composition = AVMutableComposition()
        guard let picture = try await source.loadTracks(withMediaType: .video).first,
              let audio = try await recording.loadTracks(withMediaType: .audio).first,
              let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let audioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw CocoaError(.fileReadCorruptFile) }
        let pictureRange = try await picture.load(.timeRange)
        let audioRange = try await audio.load(.timeRange)
        try videoTrack.insertTimeRange(pictureRange, of: picture, at: .zero)
        videoTrack.preferredTransform = try await picture.load(.preferredTransform)
        let length = CMTimeMinimum(pictureRange.duration, audioRange.duration)
        try audioTrack.insertTimeRange(CMTimeRange(start: audioRange.start, duration: length), of: audio, at: .zero)
        let result = video.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".mp4")
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)
        else { throw CocoaError(.fileWriteUnknown) }
        export.outputURL = result
        export.outputFileType = .mp4
        await export.export()
        guard export.status == .completed else {
            try? FileManager.default.removeItem(at: result)
            throw export.error ?? CocoaError(.fileWriteUnknown)
        }
        return result
    }

    // A track can contain only silence. Check decoded samples at several positions.
    enum Signal: String {
        case audible = "已检测到声音"
        case missing = "无音轨"
        case silent = "抽查片段未检测到声音"
        case unknown = "音量检测不可用"
    }

    static func signal(in asset: AVAsset) async -> Signal {
        do {
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return .missing }
            let duration = try await track.load(.timeRange).duration.seconds
            guard duration.isFinite, duration > 0 else { return .missing }
            for start in [0, duration * 0.5, max(0, duration - 2)] {
                let reader = try AVAssetReader(asset: asset)
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ])
                guard reader.canAdd(output) else { return .unknown }
                reader.add(output)
                reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                               duration: CMTime(seconds: 2, preferredTimescale: 600))
                guard reader.startReading() else { return .unknown }
                while let sample = output.copyNextSampleBuffer() {
                    guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
                    let count = CMBlockBufferGetDataLength(block)
                    var samples = [Int16](repeating: 0, count: count / 2)
                    let status = samples.withUnsafeMutableBytes { bytes -> OSStatus in
                        guard let address = bytes.baseAddress else { return -1 }
                        return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: address)
                    }
                    if status == noErr, samples.contains(where: { $0.magnitude > 32 }) {
                        reader.cancelReading()
                        return .audible
                    }
                }
                if reader.status == .failed { return .unknown }
                if duration <= 2 { break }
            }
            return .silent
        } catch {
            return .unknown
        }
    }
}
