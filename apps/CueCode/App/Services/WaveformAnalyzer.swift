import AVFoundation
import CoreMedia
import Foundation

/// Builds a bounded waveform from real decoded audio. Source channels remain
/// separate while measuring peaks so opposite-polarity stereo cannot cancel.
enum WaveformAnalyzer {
    static func samples(url: URL, bins: Int = 600, stripe: StripedChannel = .none,
                        isolatesAllMusic: Bool = false) async throws -> [Float] {
        let count = min(max(1, bins), 8_192)
        try Task.checkCancellation()
        if isolatesAllMusic { return Array(repeating: 0, count: count) }
        let worker = Task.detached(priority: .utility) {
            try await decode(url: url, binCount: count, stripe: stripe)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func decode(url: URL, binCount: Int, stripe: StripedChannel) async throws -> [Float] {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { return [] }
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else { return [] }
        try Task.checkCancellation()

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw WaveformError.cannotReadAudio }
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? WaveformError.cannotReadAudio
        }
        defer { reader.cancelReading() }

        var peaks = [Float](repeating: 0, count: binCount)
        var hasSamples = false
        while reader.status == .reading {
            try Task.checkCancellation()
            let consumed = try autoreleasepool { () throws -> Bool in
                guard let sample = output.copyNextSampleBuffer() else { return false }
                guard let block = CMSampleBufferGetDataBuffer(sample),
                      let format = CMSampleBufferGetFormatDescription(sample),
                      let description = CMAudioFormatDescriptionGetStreamBasicDescription(format) else { return true }
                let channels = Int(description.pointee.mChannelsPerFrame)
                if stripe != .none && channels != 2 { throw AudioRenderError.stripeNeedsStereo }
                let musicChannels = (0..<channels).filter { channel in
                    !(stripe == .left && channel == 0 || stripe == .right && channel == 1)
                }
                let sampleRate = description.pointee.mSampleRate
                let byteCount = CMBlockBufferGetDataLength(block)
                guard channels > 0, sampleRate > 0, byteCount > 0,
                      byteCount.isMultiple(of: MemoryLayout<Float>.size) else { return true }

                // Only one decoded audio buffer is held at a time, even for long files.
                var values = [Float](repeating: 0, count: byteCount / MemoryLayout<Float>.size)
                let status = values.withUnsafeMutableBytes { bytes -> OSStatus in
                    guard let address = bytes.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
                    return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: byteCount, destination: address)
                }
                guard status == kCMBlockBufferNoErr else { throw WaveformError.invalidAudioBuffer }

                let frames = min(CMSampleBufferGetNumSamples(sample), values.count / channels)
                let start = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                guard start.isFinite else { return true }
                for frame in 0..<frames {
                    if frame.isMultiple(of: 16_384) { try Task.checkCancellation() }
                    let time = start + Double(frame) / sampleRate
                    guard time >= 0, time <= duration else { continue }
                    let index = min(binCount - 1, Int((time / duration) * Double(binCount)))
                    var peak: Float = 0
                    for channel in musicChannels {
                        let amplitude = abs(values[frame * channels + channel])
                        if amplitude.isFinite { peak = max(peak, amplitude) }
                    }
                    peaks[index] = max(peaks[index], peak)
                    hasSamples = true
                }
                return true
            }
            if !consumed { break }
        }
        try Task.checkCancellation()
        if reader.status == .failed { throw reader.error ?? WaveformError.cannotReadAudio }
        if reader.status == .cancelled { throw CancellationError() }
        guard hasSamples else { return [] }
        let maximum = peaks.max() ?? 0
        guard maximum > 0 else { return peaks }
        return peaks.map { min(1, $0 / maximum) }
    }

    private enum WaveformError: LocalizedError {
        case cannotReadAudio, invalidAudioBuffer
        var errorDescription: String? {
            switch self {
            case .cannotReadAudio:
                return "A waveform could not be decoded from this file. Playback may still be available."
            case .invalidAudioBuffer:
                return "The audio decoder returned an unreadable sample buffer."
            }
        }
    }
}
