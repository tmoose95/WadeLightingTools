import Foundation

public enum OutputSignal: String, Codable, CaseIterable, Identifiable, Sendable {
    case mute, audioLeft, audioRight, audioMono, ltc
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .mute: return "Mute"
        case .audioLeft: return "Audio Left"
        case .audioRight: return "Audio Right"
        case .audioMono: return "Audio Mono"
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
    public static var tcLeft: AudioRouting { AudioRouting(channels: [.ltc, .audioMono]) }
    public static var tcRight: AudioRouting { AudioRouting(channels: [.audioMono, .ltc]) }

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
        case channels, musicGain, ltcGain, sourceStripe, generatorEnabled
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        channels = try values.decodeIfPresent([OutputSignal].self, forKey: .channels) ?? [.audioLeft, .audioRight]
        musicGain = try values.decodeIfPresent(Float.self, forKey: .musicGain) ?? 1
        ltcGain = try values.decodeIfPresent(Float.self, forKey: .ltcGain) ?? 0.25
        sourceStripe = try values.decodeIfPresent(StripedChannel.self, forKey: .sourceStripe) ?? .none
        generatorEnabled = try values.decodeIfPresent(Bool.self, forKey: .generatorEnabled) ?? (sourceStripe == .none)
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
