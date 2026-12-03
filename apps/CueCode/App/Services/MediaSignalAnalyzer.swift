import AVFoundation
import AudioToolbox
import CoreMedia

enum MediaSignalAnalyzer {
    static func analyze(url: URL) async throws -> MediaSignalAnalysis {
        let work = Task.detached(priority: .userInitiated) { try await decode(url: url) }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    private static func decode(url: URL) async throws -> MediaSignalAnalysis {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            return MediaSignalAnalysis(activeChannels: [], detections: [])
        }
        let descriptions = try await track.load(.formatDescriptions)
        guard let format = descriptions.first,
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(format) else {
            throw AudioRenderError.invalidFormat
        }
        let channels = Int(stream.pointee.mChannelsPerFrame)
        guard (1...2).contains(channels) else { throw AudioRenderError.unsupportedSourceChannels(channels) }
        // Preserve source channel order and scan bounded PCM buffers throughout
        // the file so a silent intro cannot hide a later stripe.
        let rate: Int32 = 24_000
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Double(rate),
            AVNumberOfChannelsKey: channels, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw AudioRenderError.invalidFormat }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? AudioRenderError.invalidFormat }
        defer { reader.cancelReading() }
        let detector = MediaSignalDetector(sampleRate: Double(rate), channelCount: channels)
        while reader.status == .reading {
            try Task.checkCancellation()
            let hasBuffer = try autoreleasepool { () throws -> Bool in
                guard let sample = output.copyNextSampleBuffer() else { return false }
                let frames = CMSampleBufferGetNumSamples(sample)
                guard frames > 0 else { return true }
                guard let block = CMSampleBufferGetDataBuffer(sample) else { throw AudioRenderError.invalidSampleBuffer }
                let byteCount = frames * channels * MemoryLayout<Float>.size
                guard CMBlockBufferGetDataLength(block) >= byteCount else { throw AudioRenderError.invalidSampleBuffer }
                var samples = [Float](repeating: 0, count: frames * channels)
                let status = samples.withUnsafeMutableBytes {
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: byteCount, destination: $0.baseAddress!)
                }
                let timestamp = CMSampleBufferGetPresentationTimeStamp(sample)
                guard status == kCMBlockBufferNoErr, timestamp.isNumeric else { throw AudioRenderError.invalidSampleBuffer }
                let start = CMTimeConvertScale(timestamp, timescale: rate, method: .roundHalfAwayFromZero).value
                detector.append(interleaved: samples, startSample: start)
                return true
            }
            if !hasBuffer { break }
        }
        try Task.checkCancellation()
        if reader.status == .failed { throw reader.error ?? AudioRenderError.invalidFormat }
        if reader.status == .cancelled { throw CancellationError() }
        return detector.analysis
    }
}
