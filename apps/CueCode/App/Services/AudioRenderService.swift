import AVFoundation
import AudioToolbox
import CoreMedia
import Foundation

struct PreparedAudio: Sendable {
    let url: URL
    let sampleRate: Double
    let channelCount: Int
    let sampleCount: Int64
    let preRollSamples: Int64
}

enum AudioRenderError: Error, LocalizedError {
    case invalidFormat
    case unsupportedSourceChannels(Int)
    case stripeNeedsStereo
    case unreadableAudio(String)
    case invalidSampleBuffer
    case notEnoughSpace
    case outputChannelsUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidFormat:
            return "This audio format could not be prepared."
        case .unsupportedSourceChannels(let count):
            return "The source contains \(count) audio channels. This version accepts mono or stereo source media; export the music and optional LTC stripe as a mono or stereo file."
        case .stripeNeedsStereo:
            return "A left/right LTC stripe needs a stereo source. Choose No timecode in file for this media."
        case .unreadableAudio(let detail):
            return "The source audio could not be decoded. \(detail)"
        case .invalidSampleBuffer:
            return "The media decoder returned an unsupported audio buffer."
        case .notEnoughSpace:
            return "There is not enough free space to prepare this track's audio outputs."
        case .outputChannelsUnavailable:
            return "The selected routing needs more outputs than this audio device provides."
        }
    }
}

/// Builds a disposable routed PCM file. Music and LTC share its sample timeline.
/// Decoding and disk writes happen off the main actor, never in an audio callback.
enum AudioRenderService {
    static func render(
        track: ShowTrack, sourceURL: URL, sampleRate: Double,
        outputChannelCount: Int, outputDirectory: URL? = nil, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> PreparedAudio {
        let worker = Task.detached(priority: .userInitiated) {
            try await renderOnWorker(
                track: track, sourceURL: sourceURL, sampleRate: sampleRate,
                outputChannelCount: outputChannelCount, outputDirectory: outputDirectory, progress: progress
            )
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func renderOnWorker(
        track: ShowTrack, sourceURL: URL, sampleRate: Double,
        outputChannelCount: Int, outputDirectory: URL?, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> PreparedAudio {
        try Task.checkCancellation()
        guard sampleRate.isFinite, sampleRate >= 8_000, sampleRate <= 192_000,
              abs(sampleRate.rounded() - sampleRate) < 0.001,
              outputChannelCount > 0, outputChannelCount <= AudioRouting.maximumOutputChannels else {
            throw AudioRenderError.invalidFormat
        }
        var routing = track.audioRouting
        _ = try routing.validated(channelCount: routing.channels.count)
        guard routing.channels.count <= outputChannelCount else {
            throw AudioRenderError.outputChannelsUnavailable
        }
        routing.includeConnectedOutputs(outputChannelCount)

        let fps = track.rate.nominalFPS
        let preRollFrames = track.effectivePreRollFrames
        let totalFrames = track.durationFrames + preRollFrames
        let totalSamples = Int64((Double(totalFrames) * sampleRate / Double(fps)).rounded())
        let preRollSamples = Int64((Double(preRollFrames) * sampleRate / Double(fps)).rounded())
        guard totalSamples > 0 else { throw AudioRenderError.invalidFormat }

        let manager = FileManager.default
        let directory = try outputDirectory ?? manager.url(
            for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("CueCode/PreparedAudio", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let requiredBytes = totalSamples * Int64(outputChannelCount) * 4 + 1_048_576
        if let available = try? directory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        ).volumeAvailableCapacityForImportantUsage, available < requiredBytes {
            throw AudioRenderError.notEnoughSpace
        }
        let temporaryURL = directory.appendingPathComponent(UUID().uuidString + ".partial.caf")
        let finalURL = directory.appendingPathComponent(UUID().uuidString + ".caf")
        var didFinish = false
        defer {
            if !didFinish {
                try? manager.removeItem(at: temporaryURL)
                try? manager.removeItem(at: finalURL)
            }
        }

        let asset = AVURLAsset(url: sourceURL)
        let sourceTracks = try await asset.loadTracks(withMediaType: .audio)
        let firstAudioTrack = sourceTracks.first
        var sourceChannels = 0
        var reader: AVAssetReader?
        var readerOutput: AVAssetReaderTrackOutput?

        if let audioTrack = firstAudioTrack {
            let descriptions = try await audioTrack.load(.formatDescriptions)
            guard let description = descriptions.first,
                  let sourceDescription = CMAudioFormatDescriptionGetStreamBasicDescription(description) else {
                throw AudioRenderError.invalidFormat
            }
            sourceChannels = Int(sourceDescription.pointee.mChannelsPerFrame)
            guard sourceChannels == 1 || sourceChannels == 2 else {
                throw AudioRenderError.unsupportedSourceChannels(sourceChannels)
            }
            let monoLTC = sourceChannels == 1 && routing.timecodeOnlySource == .mono && routing.sourceStripe == .left
            if routing.sourceStripe != .none && sourceChannels != 2 && !monoLTC {
                throw AudioRenderError.stripeNeedsStereo
            }
            let audioReader = try AVAssetReader(asset: asset)
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: sourceChannels, AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: settings)
            output.alwaysCopiesSampleData = false
            guard audioReader.canAdd(output) else { throw AudioRenderError.invalidFormat }
            audioReader.add(output)
            guard audioReader.startReading() else {
                throw AudioRenderError.unreadableAudio(audioReader.error?.localizedDescription ?? "")
            }
            reader = audioReader
            readerOutput = output
        } else if routing.sourceStripe != .none {
            throw AudioRenderError.stripeNeedsStereo
        }
        defer { reader?.cancelReading() }

        let layoutTag: AudioChannelLayoutTag
        switch outputChannelCount {
        case 1: layoutTag = kAudioChannelLayoutTag_Mono
        case 2: layoutTag = kAudioChannelLayoutTag_Stereo
        default: layoutTag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(outputChannelCount)
        }
        guard let layout = AVAudioChannelLayout(layoutTag: layoutTag) else {
            throw AudioRenderError.invalidFormat
        }
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channelLayout: layout)
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096),
           let outputData = outputBuffer.floatChannelData else {
            throw AudioRenderError.invalidFormat
        }
        // Closing the AVAudioFile before moving it flushes the CAF header and data.
        var fileSettings = format.settings
        // Interleaved PCM on disk, deinterleaved float buffers in the engine.
        fileSettings[AVLinearPCMIsNonInterleaved] = false
        var writer: AVAudioFile? = try AVAudioFile(
            forWriting: temporaryURL, settings: fileSettings,
            commonFormat: .pcmFormatFloat32, interleaved: false
        )
        var sourceBlock = [Float](repeating: 0, count: 4096 * max(1, sourceChannels))
        var ltcBlock = [Float](repeating: 0, count: 4096)
        var cursor: Int64 = 0
        var lastProgress = -1.0
        let startTimecodeFrame = track.timecodeStartFrames - preRollFrames
        let needsLTC = routing.channels.contains(.ltc)
        let hasMusicSource = !routing.isolatesAllMusic

        func writeBlock(count: Int, containsMusic: Bool) throws {
            try Task.checkCancellation()
            guard count > 0, count <= 4096 else { return }
            if needsLTC && routing.generatorEnabled {
                ltcBlock.withUnsafeMutableBufferPointer { buffer in
                    cc_ltc_render(
                        buffer.baseAddress, count, cursor, Int32(sampleRate.rounded()),
                        Int32(fps), startTimecodeFrame, routing.ltcGain
                    )
                }
            }
            for index in 0..<count {
                let rawLeft: Float
                let rawRight: Float
                if containsMusic {
                    let base = index * sourceChannels
                    rawLeft = sourceBlock[base].isFinite ? sourceBlock[base] : 0
                    rawRight = sourceChannels == 2
                        ? (sourceBlock[base + 1].isFinite ? sourceBlock[base + 1] : 0) : rawLeft
                } else {
                    rawLeft = 0
                    rawRight = 0
                }
                // A declared stripe never leaks into a music output, including
                // when generated LTC overrides the original recorded stripe.
                let musicLeft = hasMusicSource ? (routing.sourceStripe == .left ? rawRight : rawLeft) : 0
                let musicRight = hasMusicSource ? (routing.sourceStripe == .right ? rawLeft : rawRight) : 0
                let mono = (musicLeft + musicRight) * 0.5
                let ltc: Float
                if routing.generatorEnabled {
                    ltc = ltcBlock[index]
                } else if let stripe = routing.sourceLTCChannel {
                    ltc = (stripe == 0 ? rawLeft : rawRight) * routing.ltcGain
                } else {
                    ltc = 0
                }
                for channel in 0..<outputChannelCount {
                    let value: Float
                    switch routing.channels[channel] {
                    case .mute: value = 0
                    case .audioLeft: value = musicLeft * routing.musicGain
                    case .audioRight: value = musicRight * routing.musicGain
                    case .audioMono: value = mono * routing.musicGain
                    case .ltc: value = ltc
                    }
                    outputData[channel][index] = min(1, max(-1, value))
                }
            }
            outputBuffer.frameLength = AVAudioFrameCount(count)
            try writer?.write(from: outputBuffer)
            cursor += Int64(count)
            let fraction = min(1, Double(cursor) / Double(totalSamples))
            if fraction - lastProgress >= 0.01 || cursor == totalSamples {
                progress(fraction)
                lastProgress = fraction
            }
        }

        func writeSilence(until limit: Int64) throws {
            let end = min(limit, totalSamples)
            while cursor < end {
                try writeBlock(count: Int(min(4096, end - cursor)), containsMusic: false)
            }
        }

        try writeSilence(until: preRollSamples)
        if let readerOutput {
            while cursor < totalSamples {
                try Task.checkCancellation()
                guard let sample = readerOutput.copyNextSampleBuffer() else { break }
                let sampleFrames = CMSampleBufferGetNumSamples(sample)
                guard sampleFrames > 0 else { continue }
                guard let block = CMSampleBufferGetDataBuffer(sample) else {
                    throw AudioRenderError.invalidSampleBuffer
                }
                let bytesPerFrame = sourceChannels * MemoryLayout<Float>.size
                guard CMBlockBufferGetDataLength(block) >= sampleFrames * bytesPerFrame else {
                    throw AudioRenderError.invalidSampleBuffer
                }
                let timestamp = CMSampleBufferGetPresentationTimeStamp(sample)
                guard timestamp.isNumeric, timestamp.seconds.isFinite else {
                    throw AudioRenderError.invalidSampleBuffer
                }
                let mediaStartSample = CMTimeConvertScale(
                    timestamp, timescale: CMTimeScale(sampleRate.rounded()), method: .roundHalfAwayFromZero
                ).value
                let destinationStart = preRollSamples + mediaStartSample
                if destinationStart > cursor { try writeSilence(until: destinationStart) }
                // Negative timestamps/overlaps are trimmed, never allowed to
                // shift the source against the generated timecode sample clock.
                var consumed = Int(min(Int64(sampleFrames), max(0, cursor - destinationStart)))
                while consumed < sampleFrames && cursor < totalSamples {
                    let count = min(4096, sampleFrames - consumed, Int(totalSamples - cursor))
                    let status = sourceBlock.withUnsafeMutableBytes { destination in
                        CMBlockBufferCopyDataBytes(
                            block, atOffset: consumed * bytesPerFrame,
                            dataLength: count * bytesPerFrame, destination: destination.baseAddress!
                        )
                    }
                    guard status == kCMBlockBufferNoErr else { throw AudioRenderError.invalidSampleBuffer }
                    try writeBlock(count: count, containsMusic: true)
                    consumed += count
                }
            }
        }
        if let reader, reader.status == .failed {
            throw AudioRenderError.unreadableAudio(reader.error?.localizedDescription ?? "")
        }
        try writeSilence(until: totalSamples)
        try Task.checkCancellation()
        writer = nil
        try manager.moveItem(at: temporaryURL, to: finalURL)
        didFinish = true
        progress(1)
        return PreparedAudio(
            url: finalURL, sampleRate: sampleRate, channelCount: outputChannelCount,
            sampleCount: totalSamples, preRollSamples: preRollSamples
        )
    }
}
