import Foundation

public enum OutputSignal: String, Codable, Identifiable, Sendable {
    case mute, audioLeft, audioRight, audioMono, ltc
    /// An older project can still render its summed mix until the user repatches the jack.
    public static let assignable: [OutputSignal] = [.audioLeft, .audioRight, .ltc, .mute]
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .mute: return "Mute"
        case .audioLeft: return "Audio Left"
        case .audioRight: return "Audio Right"
        case .audioMono: return "Saved mix"
        case .ltc: return "LTC"
        }
    }
}

public enum StripedChannel: String, Codable, CaseIterable, Identifiable, Sendable {
    case none, left, right
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .none: return "No Timecode"
        case .left: return "TC on Left"
        case .right: return "TC on Right"
        }
    }

}

enum TimecodeOnlySource: String, Codable, Sendable {
    case mono, bothChannels
}

public enum AudioRoutingError: Error, LocalizedError, Equatable {
    case invalidChannelCount
    case invalidGain
    public var errorDescription: String? {
        switch self {
        case .invalidChannelCount: return "Assign one signal to each available output channel."
        case .invalidGain: return "Audio and LTC levels must be finite values from zero to one."
        }
    }
}

public struct AudioRouting: Codable, Equatable, Sendable {
    public static let maximumOutputChannels = 64
    public var channels: [OutputSignal]
    public var musicGain: Float
    public var ltcGain: Float
    public var sourceStripe: StripedChannel
    public var generatorEnabled: Bool
    fileprivate(set) var timecodeOnlySource: TimecodeOnlySource?
    var isolatesAllMusic: Bool { timecodeOnlySource != nil && sourceStripe != .none }

    public init(channels: [OutputSignal] = [.audioLeft, .audioRight],
                musicGain: Float = 1, ltcGain: Float = 0.25,
                sourceStripe: StripedChannel = .none, generatorEnabled: Bool = true) {
        self.channels = channels
        self.musicGain = musicGain
        self.ltcGain = ltcGain
        self.sourceStripe = sourceStripe
        self.generatorEnabled = generatorEnabled
    }

    public static var stereo: AudioRouting { AudioRouting() }
    public static var tcLeft: AudioRouting { AudioRouting(channels: [.ltc, .audioRight]) }
    public static var tcRight: AudioRouting { AudioRouting(channels: [.audioLeft, .ltc]) }

    public var usesGeneratedLTC: Bool { generatorEnabled }

    /// The stripe used for LTC output, when generation has been disabled.
    /// Music isolation must inspect sourceStripe even while generation is on.
    public var sourceLTCChannel: Int? {
        guard !generatorEnabled else { return nil }
        switch sourceStripe {
        case .none: return nil
        case .left: return 0
        case .right: return 1
        }
    }

    public mutating func selectSourceStripe(_ channel: StripedChannel) {
        sourceStripe = channel
        if channel != .none { generatorEnabled = false }
    }

    /// A newly available physical output starts silent. Disconnecting a device
    /// keeps its patch so reconnecting it restores the assigned jack numbers.
    public mutating func includeConnectedOutputs(_ count: Int) {
        let extra = min(count, Self.maximumOutputChannels) - channels.count
        if extra > 0 { channels.append(contentsOf: repeatElement(.mute, count: extra)) }
    }

    private enum CodingKeys: String, CodingKey {
        case channels, musicGain, ltcGain, sourceStripe, generatorEnabled, timecodeOnlySource
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        channels = try values.decodeIfPresent([OutputSignal].self, forKey: .channels) ?? [.audioLeft, .audioRight]
        musicGain = try values.decodeIfPresent(Float.self, forKey: .musicGain) ?? 1
        ltcGain = try values.decodeIfPresent(Float.self, forKey: .ltcGain) ?? 0.25
        sourceStripe = try values.decodeIfPresent(StripedChannel.self, forKey: .sourceStripe) ?? .none
        generatorEnabled = try values.decodeIfPresent(Bool.self, forKey: .generatorEnabled) ?? (sourceStripe == .none)
        timecodeOnlySource = try values.decodeIfPresent(TimecodeOnlySource.self, forKey: .timecodeOnlySource)
    }

    @discardableResult
    public func validated(channelCount: Int) throws -> AudioRouting {
        guard channelCount > 0, channels.count == channelCount else {
            throw AudioRoutingError.invalidChannelCount
        }
        guard musicGain.isFinite, ltcGain.isFinite,
              (0...1).contains(musicGain), (0...1).contains(ltcGain) else {
            throw AudioRoutingError.invalidGain
        }
        return self
    }
}

extension MediaSignalAnalysis {
    /// Translate a decoded LTC word's position in the file back to media time zero.
    /// Rounding to the closest frame tolerates a decoded edge one sample off its boundary.
    var importClock: (rate: FrameRate, startFrame: Int64)? {
        guard ltcChannels.count == 1, let index = ltcChannels.first, let lock = detections[index],
              let rate = lock.rate, lock.startSeconds.isFinite,
              abs(lock.startSeconds) <= 86_400 else { return nil }
        let position = Int64((lock.startSeconds * rate.framesPerSecond).rounded())
        let start = (lock.firstFrame - position) % rate.framesPerDay
        return (rate, start < 0 ? start + rate.framesPerDay : start)
    }

    /// One-time patch for a newly imported file. Existing track settings are never inferred again.
    var importRouting: AudioRouting {
        let stripes = ltcChannels
        if stripes.count > 1 {
            // There is no unambiguous master clock or clean music channel.
            var routing = AudioRouting(channels: [.mute, .mute], sourceStripe: .left, generatorEnabled: false)
            routing.timecodeOnlySource = .bothChannels
            return routing
        }
        if let stripe = stripes.first {
            if channelCount == 1 {
                var routing = AudioRouting(channels: [.ltc, .mute], sourceStripe: .left, generatorEnabled: false)
                routing.timecodeOnlySource = .mono
                return routing
            }
            if stripe == 0 {
                return AudioRouting(channels: [.ltc, activeChannels[1] ? .audioRight : .mute],
                                    sourceStripe: .left, generatorEnabled: false)
            }
            return AudioRouting(channels: [activeChannels[0] ? .audioLeft : .mute, .ltc],
                                sourceStripe: .right, generatorEnabled: false)
        }
        if channelCount == 1 { return .stereo }
        if activeChannels == [true, false] { return AudioRouting(channels: [.audioLeft, .mute]) }
        if activeChannels == [false, true] { return AudioRouting(channels: [.mute, .audioRight]) }
        return .stereo
    }
}
