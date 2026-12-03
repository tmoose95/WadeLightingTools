import AVFoundation
import Foundation
import UIKit

struct DebugReport: Codable, Sendable {
    struct AudioRoute: Codable, Sendable {
        let portTypes: [String]
        let outputChannelCount: Int
        let sampleRate: Double
        let bufferDurationSeconds: Double
        let outputLatencySeconds: Double
        let canOutputLTC: Bool
        let monoAudioEnabled: Bool
    }

    struct Track: Codable, Sendable {
        let id: UUID
        let frameRate: Int
        let musicStart: String
        let sourceTimecode: String
        let generatorEnabled: Bool
        let configuredPreRollSeconds: Int
        let effectivePreRollSeconds: Int
        let outputAssignments: [String]
        let musicGain: Float
        let ltcGain: Float
        let cueCount: Int
        let durationFrames: Int64
        let isVideo: Bool

        init(_ track: ShowTrack) {
            id = track.id
            let fps = track.rate.nominalFPS
            frameRate = fps
            musicStart = Timecode.format(track.timecodeStartFrames, rate: track.rate)
            sourceTimecode = track.audioRouting.sourceStripe.rawValue
            generatorEnabled = track.audioRouting.generatorEnabled
            configuredPreRollSeconds = Int(track.configuredPreRollFrames) / fps
            effectivePreRollSeconds = Int(track.effectivePreRollFrames) / fps
            outputAssignments = track.audioRouting.channels.map(\.rawValue)
            musicGain = track.audioRouting.musicGain
            ltcGain = track.audioRouting.ltcGain
            cueCount = track.cues.count
            durationFrames = track.durationFrames
            isVideo = track.isVideo
        }
    }

    struct Transport: Codable, Sendable {
        let positionFrame: Int64
        let isPlaying: Bool
        let isPreparing: Bool
        let isPrepared: Bool
    }

    let schemaVersion: Int
    let appVersion: String
    let buildNumber: String
    let capturedAt: Date
    let systemVersion: String
    let deviceModel: String
    let trackCount: Int
    let needsRecovery: Bool
    let audioRoute: AudioRoute
    let track: Track?
    let transport: Transport
    let events: [DebugEvent]

    @MainActor
    static func capture(store: AppStore, playback: PlaybackController, events: [DebugEvent] = []) -> DebugReport {
        let session = AVAudioSession.sharedInstance()
        let route = AudioRoute(
            portTypes: session.currentRoute.outputs.map { $0.portType.rawValue },
            outputChannelCount: playback.outputChannelCount, sampleRate: playback.sampleRate,
            bufferDurationSeconds: session.ioBufferDuration, outputLatencySeconds: session.outputLatency,
            canOutputLTC: playback.canOutputLTC, monoAudioEnabled: UIAccessibility.isMonoAudioEnabled
        )
        return DebugReport(
            schemaVersion: 1,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            buildNumber: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            capturedAt: Date(), systemVersion: UIDevice.current.systemVersion, deviceModel: UIDevice.current.model,
            trackCount: store.project.tracks.count, needsRecovery: store.needsRecovery, audioRoute: route,
            track: store.selectedTrack.map(Track.init),
            transport: Transport(positionFrame: playback.currentFrame(), isPlaying: playback.isPlaying,
                                 isPreparing: playback.isPreparing, isPrepared: playback.isPrepared),
            events: events
        )
    }

    private static let filenamePrefix = "CodeCues-Debug-"

    static func acceptsLinkedFilename(_ name: String) -> Bool {
        (name.hasPrefix(filenamePrefix) || name.hasPrefix("CueCode-Debug-")) &&
            name.hasSuffix(".json") && !name.contains("/") && !name.contains("\\")
    }

    /// The caller holds the selected directory's security scope throughout the write.
    func write(to directory: URL, now: Date = Date()) throws -> URL {
        let stamp = now.ISO8601Format().replacingOccurrences(of: ":", with: "-")
        let file = directory.appendingPathComponent("\(Self.filenamePrefix)\(stamp)-\(UUID().uuidString).json")
        try replace(at: file)
        return file
    }

    /// File providers observe a complete JSON document even if the app is suspended mid-save.
    func replace(at file: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let timestamp = ISO8601DateFormatter()
        timestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var value = encoder.singleValueContainer()
            try value.encode(timestamp.string(from: date))
        }
        let data = try encoder.encode(self)
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: file, options: .forReplacing,
                                       error: &coordinationError) { coordinatedURL in
            do { try data.write(to: coordinatedURL, options: .atomic) }
            catch { writeError = error }
        }
        if let error = coordinationError ?? (writeError as NSError?) { throw error }
    }
}
