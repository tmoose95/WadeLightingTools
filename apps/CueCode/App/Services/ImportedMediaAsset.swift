import AVFoundation
import Foundation

enum CuePointsImportError: LocalizedError {
    case unavailableTrack, invalidProject, unsupportedDuration, unplayableMedia, fileTooLarge, tooShort(track: String, last: String, duration: String)

    var errorDescription: String? {
        switch self {
        case .unavailableTrack: return "The selected track is no longer available."
        case .invalidProject: return "Choose a CuePoints cue-list export to create a new project."
        case .unsupportedDuration: return "Choose a local audio or video file with a duration between one frame and 24 hours."
        case .unplayableMedia: return "Choose a playable local audio or video file."
        case .fileTooLarge: return "The CuePoints cue-list file exceeds the supported size."
        case let .tooShort(track, last, duration):
            return "The media for “\(track)” ends at \(duration). Its last cue is at \(last) elapsed. Choose a longer file."
        }
    }
}

enum ProjectImportFile {
    static func read<T>(_ url: URL, using body: (URL) throws -> T) throws -> T {
        // CodeCues owns its temporary exports and staging files. Files and iCloud
        // provider URLs still use their security scope and coordinated reads.
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        if url.resolvingSymlinksInPath().standardizedFileURL.pathComponents.starts(with: temporary) {
            return try body(url)
        }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { source in
            result = Result { try body(source) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }
}

/// The same file analysis and channel isolation apply to a new track and to a linked cue list.
struct ImportedMediaAsset {
    let url: URL
    let seconds: Double
    let isVideo: Bool
    let clock: (rate: FrameRate, startFrame: Int64)?
    let routing: AudioRouting
    let notice: String?

    static func copyAndAnalyze(_ original: URL, into directory: URL) async throws -> Self {
        try Task.checkCancellation()
        let ext = original.pathExtension.lowercased()
        let safe = !ext.isEmpty && ext.count <= 12 && ext.unicodeScalars.allSatisfy(CharacterSet.alphanumerics.contains)
        let destination = directory.appendingPathComponent(UUID().uuidString + "." + (safe ? ext : "media"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var keep = false
        defer { if !keep { try? FileManager.default.removeItem(at: destination) } }
        try await Task.detached(priority: .userInitiated) {
            try ProjectImportFile.read(original) { source in
                let resource = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard resource.isRegularFile == true, resource.isSymbolicLink != true else { throw CuePointsImportError.unplayableMedia }
                try FileManager.default.copyItem(at: source, to: destination)
            }
        }.value
        try Task.checkCancellation()
        let asset = AVURLAsset(url: destination)
        let duration = try await asset.load(.duration)
        let seconds = duration.seconds
        guard seconds.isFinite, seconds > 0, seconds <= 86_400 else {
            throw CuePointsImportError.unsupportedDuration
        }
        guard try await asset.load(.isPlayable) else {
            throw CuePointsImportError.unplayableMedia
        }
        let videos = try await asset.loadTracks(withMediaType: .video)
        var clock: (rate: FrameRate, startFrame: Int64)?
        var notice: String?
        let routing: AudioRouting
        do {
            let measured = try await MediaSignalAnalyzer.analyze(url: destination)
            clock = measured.importClock
            routing = measured.importRouting
            if measured.ltcChannels.count > 1 {
                notice = "Both channels contain timecode. Choose the source below, then assign its jack in Audio outputs. Both outputs start muted."
            } else if !measured.ltcChannels.isEmpty && clock == nil {
                notice = "CodeCues found recorded LTC but could not confirm one continuous clock for this file. The output follows the recording, including any address jumps. Cue labels use the start and frame rate below."
            }
            DebugLog.shared.record("project", "import_audio_analyzed", details: [
                "sourceChannels": String(measured.channelCount),
                "activeChannels": measured.activeChannels.map { $0 ? "1" : "0" }.joined(separator: ","),
                "ltcChannels": measured.ltcChannels.map { String($0 + 1) }.joined(separator: ","),
                "outputs": routing.channels.map(\.rawValue).joined(separator: ","),
                "clockConfirmed": String(clock != nil),
                "clockRate": clock.map { String($0.rate.nominalFPS) } ?? "unconfirmed",
                "timecodeAtMediaStart": clock.map { String($0.startFrame) } ?? "unconfirmed"
            ])
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Keep a playable asset available for explicit patching when analysis fails.
            routing = AudioRouting(channels: [.mute, .mute], generatorEnabled: false)
            notice = "Audio analysis was unavailable. The outputs are muted. Check the source and assign your outputs before playback."
            DebugLog.shared.record("project", "import_audio_analysis_failed", details: diagnosticErrorFields(error))
        }
        try Task.checkCancellation()
        keep = true
        return Self(url: destination, seconds: seconds, isVideo: !videos.isEmpty, clock: clock, routing: routing, notice: notice)
    }

    func linking(to imported: ShowTrack) throws -> ImportedTrack {
        var track = imported
        let duration = track.rate.frames(forSeconds: seconds)
        guard duration > 0 else { throw CuePointsImportError.unsupportedDuration }
        let last = track.cues.map(\.frame).max() ?? 0
        guard last <= duration else {
            throw CuePointsImportError.tooShort(track: track.name, last: Timecode.formatPosition(last, rate: track.rate),
                                                duration: Timecode.formatPosition(duration, rate: track.rate))
        }
        track.mediaFilename = url.lastPathComponent
        track.isVideo = isVideo
        track.durationFrames = duration
        track.audioRouting = routing
        var messages = notice.map { [$0] } ?? []
        if clock == nil, routing.sourceStripe != .none, routing.channels.contains(.ltc) {
            track.audioRouting.channels = routing.channels.map { $0 == .ltc ? .mute : $0 }
            messages = ["Recorded LTC was detected without one confirmed continuous clock. Cue positions and track timing are preserved. LTC output is muted until you assign it in Audio outputs."]
        }
        if let clock, clock.rate != track.rate || clock.startFrame != track.timecodeStartFrames {
            let recorded = Timecode.format(clock.startFrame, rate: clock.rate)
            let imported = Timecode.format(track.timecodeStartFrames, rate: track.rate)
            messages.append("Recorded LTC starts at \(recorded) (\(clock.rate.nominalFPS) fps). The imported track starts at \(imported) (\(track.rate.nominalFPS) fps). Its cue positions are preserved. LTC output is muted until you assign it in Audio outputs.")
            track.audioRouting.channels = track.audioRouting.channels.map { $0 == .ltc ? .mute : $0 }
        }
        if track.configuredPreRollFrames > 0 && !track.audioRouting.generatorEnabled {
            messages.append("Pre-roll cue positions are preserved. Playback starts at the first media frame while generated LTC is off.")
        }
        return ImportedTrack(track: track, notice: messages.isEmpty ? nil : messages.joined(separator: " "))
    }
}
