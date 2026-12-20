import AVFoundation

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
