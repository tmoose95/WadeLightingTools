import AVFoundation
import CoreMedia
import Foundation

struct WaveformPeak: Equatable, Sendable {
    var minimum: Float
    var maximum: Float

    static let silence = Self(minimum: 0, maximum: 0)
    fileprivate static let unmeasured = Self(minimum: .infinity, maximum: -.infinity)

    fileprivate mutating func include(_ other: Self) {
        minimum = min(minimum, other.minimum)
        maximum = max(maximum, other.maximum)
    }
}

/// The bins cover equally spaced, half-open intervals in elapsed media seconds.
struct WaveformEnvelope: Sendable {
    let range: Range<Double>
    let peaks: [WaveformPeak]
    static let empty = Self(range: 0..<0, peaks: [])

    func peak(from start: Double, to end: Double) -> WaveformPeak? {
        guard start.isFinite, end.isFinite, !peaks.isEmpty, !range.isEmpty else { return nil }
        let first = max(start, range.lowerBound), limit = min(end, range.upperBound)
        guard first < limit else { return nil }
        let scale = Double(peaks.count) / (range.upperBound - range.lowerBound)
        let lower = min(peaks.count - 1, Int((first - range.lowerBound) * scale))
        let upper = min(peaks.count, max(lower + 1, Int(ceil((limit - range.lowerBound) * scale))))
        var result = peaks[lower]
        for index in (lower + 1)..<upper { result.include(peaks[index]) }
        return result
    }
}

enum WaveformAnalyzer {
    /// The signed PCM scale stays consistent between an overview and any zoomed window.
    static func envelope(url: URL, bins: Int, seconds: Range<Double>? = nil, stripe: StripedChannel = .none,
                         isolatesAllMusic: Bool = false) async throws -> WaveformEnvelope {
        let count = min(max(1, bins), 16_384)
        try Task.checkCancellation()
        let worker = Task.detached(priority: .utility) {
            try await decode(url: url, binCount: count, seconds: seconds, stripe: stripe, isolatesAllMusic: isolatesAllMusic)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    static func samples(url: URL, bins: Int = 600, stripe: StripedChannel = .none,
                        isolatesAllMusic: Bool = false) async throws -> [Float] {
        let count = min(max(1, bins), 8_192)
        try Task.checkCancellation()
        if isolatesAllMusic { return Array(repeating: 0, count: count) }
        let data = try await envelope(url: url, bins: count, stripe: stripe)
        guard !data.peaks.isEmpty else { return [] }
        // Preserve the original overview's bin count and normalized, unsigned API.
        let peaks = (0..<count).map { index in
            let peak = data.peaks[index * data.peaks.count / count]
            return max(abs(peak.minimum), abs(peak.maximum))
        }
        guard let maximum = peaks.max(), maximum > 0 else { return peaks }
        return peaks.map { $0 / maximum }
    }

    private static func mediaRange(_ seconds: Range<Double>?, duration: Double) -> Range<Double>? {
        guard duration.isFinite, duration > 0 else { return nil }
        let start = seconds?.lowerBound ?? 0, end = seconds?.upperBound ?? duration
        guard start.isFinite, end.isFinite, max(start, 0) < min(end, duration) else { return nil }
        return max(0, start)..<min(duration, end)
    }

    private static func decode(url: URL, binCount: Int, seconds: Range<Double>?, stripe: StripedChannel,
                               isolatesAllMusic: Bool) async throws -> WaveformEnvelope {
        try Task.checkCancellation()
        if ["wav", "wave", "aif", "aiff", "caf"].contains(url.pathExtension.lowercased()),
           let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: true),
           file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM {
            return try readPCM(file, binCount: binCount, seconds: seconds, stripe: stripe, isolatesAllMusic: isolatesAllMusic)
        }
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard let range = mediaRange(seconds, duration: duration) else { return .empty }
        var bins = Bins(range: range, requested: binCount, stripe: stripe)
        if isolatesAllMusic { return bins.result() }
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else { return .empty }
        try Task.checkCancellation()

        let reader = try AVAssetReader(asset: asset)
        if seconds != nil {
            // Decode only this section, including a tiny boundary cushion for codec and timestamp rounding.
            let lower = CMTime(seconds: max(0, range.lowerBound - 0.001), preferredTimescale: 1_000_000_000)
            let upper = CMTime(seconds: min(duration, range.upperBound + 0.001), preferredTimescale: 1_000_000_000)
            reader.timeRange = CMTimeRange(start: lower, end: upper)
        }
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
        guard reader.startReading() else { throw reader.error ?? WaveformError.cannotReadAudio }
        defer { reader.cancelReading() }

        // Bound our intermediate PCM memory regardless of the block size chosen by the decoder.
        var scratch = [Float](repeating: 0, count: 32_768)
        while reader.status == .reading {
            try Task.checkCancellation()
            let consumed = try autoreleasepool { () throws -> Bool in
                guard let sample = output.copyNextSampleBuffer() else { return false }
                guard let block = CMSampleBufferGetDataBuffer(sample),
                      let format = CMSampleBufferGetFormatDescription(sample),
                      let description = CMAudioFormatDescriptionGetStreamBasicDescription(format) else { return true }
                let channels = Int(description.pointee.mChannelsPerFrame), rate = description.pointee.mSampleRate
                if stripe != .none && channels != 2 { throw AudioRenderError.stripeNeedsStereo }
                guard channels > 0, channels <= scratch.count, rate.isFinite, rate > 0 else {
                    throw WaveformError.invalidAudioBuffer
                }
                let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                guard pts.isFinite else { return true }
                let frames = min(CMSampleBufferGetNumSamples(sample), CMBlockBufferGetDataLength(block) / (channels * 4))
                var offset = 0
                while offset < frames {
                    try Task.checkCancellation()
                    let chunk = min(frames - offset, scratch.count / channels)
                    let status = scratch.withUnsafeMutableBytes { bytes -> OSStatus in
                        guard let address = bytes.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
                        return CMBlockBufferCopyDataBytes(block, atOffset: offset * channels * 4,
                                                         dataLength: chunk * channels * 4, destination: address)
                    }
                    guard status == kCMBlockBufferNoErr else { throw WaveformError.invalidAudioBuffer }
                    scratch.withUnsafeBufferPointer { values in
                        bins.measure(values, frameCount: chunk, channels: channels, rate: rate, start: pts, offset: offset)
                    }
                    offset += chunk
                }
                return true
            }
            if !consumed { break }
        }
        try Task.checkCancellation()
        if reader.status == .failed { throw reader.error ?? WaveformError.cannotReadAudio }
        if reader.status == .cancelled { throw CancellationError() }
        return bins.result()
    }

    private static func readPCM(_ file: AVAudioFile, binCount: Int, seconds: Range<Double>?,
                                stripe: StripedChannel, isolatesAllMusic: Bool) throws -> WaveformEnvelope {
        let format = file.processingFormat, rate = format.sampleRate, channels = Int(format.channelCount)
        guard rate.isFinite, rate > 0, channels > 0, channels <= 32_768 else { throw WaveformError.invalidAudioBuffer }
        guard let range = mediaRange(seconds, duration: Double(file.length) / rate) else { return .empty }
        var bins = Bins(range: range, requested: binCount, stripe: stripe)
        if isolatesAllMusic { return bins.result() }
        if stripe != .none && channels != 2 { throw AudioRenderError.stripeNeedsStereo }

        let capacity = AVAudioFrameCount(32_768 / channels)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { throw WaveformError.invalidAudioBuffer }
        // One sample on either side accounts for a fractional seek boundary; Bins clips to the exact interval.
        file.framePosition = max(0, Int64(floor(range.lowerBound * rate)) - 1)
        let end = min(file.length, Int64(ceil(range.upperBound * rate)) + 1)
        while file.framePosition < end {
            try Task.checkCancellation()
            let start = file.framePosition
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(Int64(capacity), end - start)))
            let frames = Int(buffer.frameLength)
            guard frames > 0 else { break }
            guard let pcm = buffer.floatChannelData else { throw WaveformError.invalidAudioBuffer }
            bins.measure(UnsafeBufferPointer(start: pcm[0], count: frames * channels), frameCount: frames,
                         channels: channels, rate: rate, start: Double(start) / rate)
        }
        try Task.checkCancellation()
        return bins.result()
    }

    private struct Bins {
        let range: Range<Double>
        let requested: Int
        let stripe: StripedChannel
        private var peaks = [WaveformPeak]()

        init(range: Range<Double>, requested: Int, stripe: StripedChannel) {
            self.range = range
            self.requested = requested
            self.stripe = stripe
        }

        mutating func measure(_ values: UnsafeBufferPointer<Float>, frameCount: Int, channels: Int,
                              rate: Double, start: Double, offset: Int = 0) {
            let duration = range.upperBound - range.lowerBound
            if peaks.isEmpty {
                let samplePrecision = range.upperBound.ulp * rate * 4
                let available = min(Double(requested), ceil(duration * rate - samplePrecision))
                peaks = Array(repeating: .unmeasured, count: max(1, Int(available)))
            }
            let scale = Double(peaks.count) / duration
            let origin = (start - range.lowerBound) * scale
            let binsPerSample = scale / rate
            // Exact sample boundaries must not fall into the preceding bin because of floating-point noise.
            let roundingAllowance = max(1e-10, max(abs(start), abs(range.lowerBound)).ulp * scale * 4)
            let musicChannels = (stripe == .left ? 1 : 0)..<(stripe == .right ? 1 : channels)
            for frame in 0..<frameCount {
                let position = origin + Double(offset + frame) * binsPerSample + roundingAllowance
                guard position >= 0, position < Double(peaks.count) else { continue }
                let index = Int(position), base = frame * channels
                for channel in musicChannels {
                    let value = values[base + channel]
                    guard value.isFinite else { continue }
                    peaks[index].minimum = min(peaks[index].minimum, value)
                    peaks[index].maximum = max(peaks[index].maximum, value)
                }
            }
        }

        mutating func result() -> WaveformEnvelope {
            if peaks.isEmpty { peaks = Array(repeating: .silence, count: requested) }
            for index in peaks.indices where peaks[index].minimum == .infinity { peaks[index] = .silence }
            return WaveformEnvelope(range: range, peaks: peaks)
        }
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
