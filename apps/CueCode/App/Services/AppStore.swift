import AVFoundation
import Combine
import Foundation

struct ImportedTrack: Identifiable {
    let track: ShowTrack
    let notice: String?
    var id: UUID { track.id }
}

/// Owns the on-device project and its copied media. A mutation becomes visible only
/// after its validated JSON has been written atomically to Application Support.
@MainActor
final class AppStore: ObservableObject {
    @Published private(set) var project: ShowProject
    @Published var selectedTrackID: UUID? {
        didSet {
            guard selectedTrackID != oldValue else { return }
            DebugLog.shared.record("project", "track_selected", details: ["trackID": selectedTrackID?.uuidString ?? "none"])
        }
    }
    @Published var errorMessage: String?
    @Published private(set) var isImporting = false
    @Published private(set) var needsRecovery = false
    private var openEditors = Set<UUID>()
    var isEditingProject: Bool { !openEditors.isEmpty }
    func beginEditing(_ id: UUID) { openEditors.insert(id) }
    func finishEditing(_ id: UUID) { openEditors.remove(id) }

    let directoryURL: URL
    private var legacyMediaProjectID: UUID?
    private var mediaDirectoryURL: URL { mediaDirectory(for: project.id) }
    private let projectURL: URL
    private var canPersist = true

    var selectedTrack: ShowTrack? {
        project.tracks.first { $0.id == selectedTrackID }
    }

    init(projectDirectory: URL? = nil) {
        let manager = FileManager.default
        let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        directoryURL = projectDirectory ?? support.appendingPathComponent("CueCode", isDirectory: true)
        projectURL = directoryURL.appendingPathComponent("project.json")
        project = ShowProject.demo()
        selectedTrackID = project.tracks.first?.id
        let ownerURL = directoryURL.appendingPathComponent("Handoff/legacy-media-owner.json")
        if let data = try? Data(contentsOf: ownerURL) {
            legacyMediaProjectID = try? JSONDecoder().decode(UUID.self, from: data)
        }

        do {
            try manager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            if manager.fileExists(atPath: projectURL.path) {
                do {
                    let data = try Data(contentsOf: projectURL)
                    project = try JSONDecoder().decode(ShowProject.self, from: data).validated()
                    selectedTrackID = project.tracks.first?.id
                    DebugLog.shared.record("project", "opened", details: ["tracks": String(project.tracks.count)])
                } catch {
                    DebugLog.shared.record("project", "open_failed", details: diagnosticErrorFields(error))
                    // Do not overwrite a damaged or newer-format project with demo data.
                    canPersist = false
                    needsRecovery = true
                    errorMessage = "CueCode could not open the saved project. The original file is unchanged. "
                        + "Use Recover Practice Project to preserve a recovery copy and start again. "
                        + error.localizedDescription
                }
            } else {
                try manager.createDirectory(at: mediaDirectoryURL, withIntermediateDirectories: true)
                try installPracticeMedia()
                try write(project)
                DebugLog.shared.record("project", "practice_project_created")
            }
            try manager.createDirectory(at: mediaDirectoryURL, withIntermediateDirectories: true)
        } catch {
            DebugLog.shared.record("project", "initialization_failed", details: diagnosticErrorFields(error))
            canPersist = false
            needsRecovery = true
            errorMessage = "CueCode could not prepare its local files. Your saved project has not been changed. "
                + error.localizedDescription
        }
    }

    func selectTrack(_ id: UUID) {
        guard project.tracks.contains(where: { $0.id == id }) else { return }
        selectedTrackID = id
    }

    /// Existing installations retain their original Media directory. Projects opened
    /// from another device use isolated media directories, even for identical filenames.
    func prepareHandoffStorage() throws {
        guard canPersist else { throw HandoffStoreError.recoveryRequired }
        let handoff = directoryURL.appendingPathComponent("Handoff", isDirectory: true)
        try FileManager.default.createDirectory(at: handoff, withIntermediateDirectories: true)
        let owner = handoff.appendingPathComponent("legacy-media-owner.json")
        if FileManager.default.fileExists(atPath: owner.path) {
            legacyMediaProjectID = try JSONDecoder().decode(UUID.self, from: Data(contentsOf: owner))
        } else {
            try JSONEncoder().encode(project.id).write(to: owner, options: .atomic)
            legacyMediaProjectID = project.id
        }
    }

    func mediaDirectory(for id: UUID) -> URL {
        if id == (legacyMediaProjectID ?? project.id) {
            return directoryURL.appendingPathComponent("Media", isDirectory: true)
        }
        return directoryURL.appendingPathComponent("Handoff/\(id.uuidString)/Media", isDirectory: true)
    }

    /// The incoming aggregate is published to observers only after every referenced
    /// file is locally readable and the new project has been written atomically.
    func activateHandoff(_ candidate: ShowProject, selection: UUID?) throws {
        guard canPersist, !isImporting else { throw HandoffStoreError.recoveryRequired }
        try candidate.validated()
        let media = mediaDirectory(for: candidate.id)
        for name in Set(candidate.tracks.compactMap(\.mediaFilename)) {
            guard FileManager.default.isReadableFile(atPath: media.appendingPathComponent(name).path) else {
                throw HandoffStoreError.mediaUnavailable
            }
        }
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        if candidate != project {
            try write(candidate)
            project = candidate
        }
        selectedTrackID = candidate.tracks.first(where: { $0.id == selection })?.id ?? candidate.tracks.first?.id
    }

    enum HandoffStoreError: LocalizedError {
        case recoveryRequired, mediaUnavailable
        var errorDescription: String? {
            switch self {
            case .recoveryRequired: return "Finish the import or recover the local project before syncing."
            case .mediaUnavailable: return "Waiting for all project media to become available on this device."
            }
        }
    }

    @discardableResult
    func addCue(kind: CueKind, frame: Int64) -> Cue? {
        addCue(tag: CueTag(kind: kind), frame: frame)
    }

    @discardableResult
    func addCustomTag(named name: String) -> CueTag? {
        var candidate = project
        do {
            let tag = try candidate.addCustomTag(named: name)
            if candidate.customTags.count == project.customTags.count { return tag }
            return commit(candidate, action: "tag_created", details: ["tagID": tag.id]) ? tag : nil
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func addCue(tag: CueTag, frame: Int64) -> Cue? {
        guard let trackIndex = selectedTrackIndex else { return nil }
        var candidate = project
        let track = candidate.tracks[trackIndex]
        let existingIntegers = track.cues.compactMap { Int($0.number) }
        let largest = existingIntegers.filter { $0 >= 0 && $0 < Int.max }.max() ?? 0
        let number = String(largest + 1)
        var cue = Cue(
            number: number,
            label: "\(tag.displayName) cue",
            frame: min(max(track.firstPlayableFrame, frame), track.durationFrames)
        )
        cue.assign(tag: tag)
        candidate.tracks[trackIndex].cues.append(cue)
        return commit(candidate, action: "cue_added", details: [
            "trackID": track.id.uuidString, "cueID": cue.id.uuidString,
            "frame": String(cue.frame), "kind": cue.tagID
        ]) ? cue : nil
    }

    func updateCue(_ cue: Cue) {
        guard let trackIndex = selectedTrackIndex,
              let cueIndex = project.tracks[trackIndex].cues.firstIndex(where: { $0.id == cue.id }) else { return }
        var candidate = project
        candidate.tracks[trackIndex].cues[cueIndex] = cue
        _ = commit(candidate, action: "cue_edited", details: [
            "trackID": project.tracks[trackIndex].id.uuidString, "cueID": cue.id.uuidString,
            "frame": String(cue.frame), "kind": cue.tagID
        ])
    }

    func deleteCue(_ id: UUID) {
        guard let trackIndex = selectedTrackIndex else { return }
        var candidate = project
        candidate.tracks[trackIndex].cues.removeAll { $0.id == id }
        _ = commit(candidate, action: "cue_deleted", details: [
            "trackID": project.tracks[trackIndex].id.uuidString, "cueID": id.uuidString
        ])
    }

    func updateTrack(_ track: ShowTrack) {
        guard let index = project.tracks.firstIndex(where: { $0.id == track.id }) else { return }
        var candidate = project
        candidate.tracks[index] = track
        _ = commit(candidate, action: "track_settings_saved", details: [
            "trackID": track.id.uuidString, "fps": String(track.rate.nominalFPS),
            "musicStartFrame": String(track.timecodeStartFrames), "preRollFrames": String(track.configuredPreRollFrames),
            "generator": String(track.audioRouting.generatorEnabled), "sourceStripe": track.audioRouting.sourceStripe.rawValue,
            "outputs": track.audioRouting.channels.map(\.rawValue).joined(separator: ","),
            "musicGain": String(track.audioRouting.musicGain), "ltcGain": String(track.audioRouting.ltcGain)
        ])
    }

    func renameProject(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var candidate = project
        candidate.name = trimmed
        _ = commit(candidate, action: "project_renamed")
    }

    func deleteTrack(_ id: UUID) {
        guard let index = project.tracks.firstIndex(where: { $0.id == id }) else { return }
        var candidate = project
        candidate.tracks.remove(at: index)
        if commit(candidate, action: "track_deleted", details: ["trackID": id.uuidString]), selectedTrackID == id {
            selectedTrackID = candidate.tracks.first?.id
        }
        // Media is deliberately retained: deleting a setlist row is not permission
        // to destroy the only on-device copy of a rehearsal recording.
    }

    func moveTrack(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        guard !offsets.isEmpty,
              offsets.allSatisfy({ project.tracks.indices.contains($0) }),
              destination >= 0, destination <= project.tracks.count else { return }
        var candidate = project
        let moving = offsets.sorted().map { candidate.tracks[$0] }
        for index in offsets.sorted(by: >) { candidate.tracks.remove(at: index) }
        let adjusted = destination - offsets.filter { $0 < destination }.count
        candidate.tracks.insert(contentsOf: moving, at: adjusted)
        _ = commit(candidate, action: "tracks_reordered", details: [
            "sourceIndexes": offsets.map(String.init).joined(separator: ","), "destination": String(destination)
        ])
    }

    /// Preserve the original channels; initialize an editable patch from the copied audio.
    @discardableResult
    func importMedia(url: URL) async -> ImportedTrack? {
        guard !isImporting else { return nil }
        guard canPersist else {
            reportReadOnly(action: "import")
            return nil
        }
        isImporting = true
        DebugLog.shared.record("project", "import_started")
        defer { isImporting = false }

        let hasScope = url.startAccessingSecurityScopedResource()
        defer { if hasScope { url.stopAccessingSecurityScopedResource() } }

        var copiedURL: URL?
        var didCommit = false
        defer {
            if !didCommit, let copiedURL {
                try? FileManager.default.removeItem(at: copiedURL)
            }
        }

        do {
            try Task.checkCancellation()
            let originalExtension = url.pathExtension.lowercased()
            let safeExtension = originalExtension.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0)
            } && originalExtension.count <= 12 && !originalExtension.isEmpty
                ? originalExtension : "media"
            let filename = UUID().uuidString + "." + safeExtension
            let destination = mediaDirectoryURL.appendingPathComponent(filename)
            copiedURL = destination

            // A large local/cloud-provider copy must not freeze cue editing.
            let copyTask = Task.detached(priority: .userInitiated) {
                let coordinator = NSFileCoordinator()
                var coordinationError: NSError?
                var copyError: Error?
                coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { readableURL in
                    do {
                        try FileManager.default.copyItem(at: readableURL, to: destination)
                    } catch {
                        copyError = error
                    }
                }
                if let coordinationError { throw coordinationError }
                if let copyError { throw copyError }
            }
            try await copyTask.value
            try Task.checkCancellation()

            let asset = AVURLAsset(url: destination)
            let duration = try await asset.load(.duration)
            let seconds = duration.seconds
            guard seconds.isFinite, seconds > 0, seconds <= 86_400 else {
                throw StoreError.unsupportedDuration
            }
            guard try await asset.load(.isPlayable) else {
                throw StoreError.unplayableMedia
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
                    notice = "CueCode found recorded LTC but could not confirm one continuous clock for this file. The output follows the recording, including any address jumps. Cue labels use the start and frame rate below."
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
            let rate = clock?.rate ?? .fps30
            let title = url.deletingPathExtension().lastPathComponent
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let track = ShowTrack(
                name: title.isEmpty ? "Imported media" : title,
                rate: rate,
                durationFrames: max(1, rate.frames(forSeconds: seconds)),
                timecodeStartFrames: clock?.startFrame ?? 0,
                mediaFilename: filename,
                isVideo: !videos.isEmpty,
                audioRouting: routing
            )
            try Task.checkCancellation()
            var candidate = project
            candidate.tracks.append(track)
            if commit(candidate, action: "media_imported", details: [
                "trackID": track.id.uuidString, "video": String(track.isVideo),
                "durationFrames": String(track.durationFrames), "fps": String(rate.nominalFPS)
            ]) {
                didCommit = true
                selectedTrackID = track.id
                return ImportedTrack(track: track, notice: notice)
            }
        } catch is CancellationError {
            DebugLog.shared.record("project", "import_cancelled")
        } catch {
            DebugLog.shared.record("project", "import_failed", details: diagnosticErrorFields(error))
            errorMessage = "The media was not imported. " + error.localizedDescription
        }
        return nil
    }

    func mediaURL(for track: ShowTrack) -> URL? {
        guard let filename = track.mediaFilename else { return nil }
        // Defend here as well as at JSON validation, because views can draft tracks.
        guard !filename.isEmpty, !filename.hasPrefix("."),
              !filename.contains("/"), !filename.contains("\\"),
              !filename.contains(":"), !filename.contains("%") else { return nil }
        let url = mediaDirectoryURL.appendingPathComponent(filename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func exportCSV() throws -> URL {
        do {
            let url = try writeCSV()
            DebugLog.shared.record("project", "csv_export_prepared", details: [
                "tracks": String(project.tracks.count), "cues": String(project.tracks.reduce(0) { $0 + $1.cues.count })
            ])
            return url
        } catch {
            DebugLog.shared.record("project", "csv_export_failed", details: diagnosticErrorFields(error))
            throw error
        }
    }

    private func writeCSV() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CueCode-Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let safeName = String(project.name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }.prefix(80))
        let basename = safeName.isEmpty ? "project" : safeName
        let filename = "CueCode-\(basename)-\(UUID().uuidString.prefix(8)).csv"
        let url = directory.appendingPathComponent(filename)
        try Data(CueCSV.export(project: project).utf8).write(to: url, options: .atomic)
        return url
    }

    /// Recovery is explicit. A successful copy must exist before replacing the
    /// unreadable original. The copy is retained in Application Support/CueCode.
    func recoverWithPracticeShow() {
        guard needsRecovery, !isImporting else { return }
        do {
            let manager = FileManager.default
            try manager.createDirectory(at: mediaDirectoryURL, withIntermediateDirectories: true)
            var recoveryName: String?
            if manager.fileExists(atPath: projectURL.path) {
                let name = "project-recovery-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8)).json"
                try manager.copyItem(at: projectURL, to: directoryURL.appendingPathComponent(name))
                recoveryName = name
            }
            let fresh = ShowProject.demo()
            let media = mediaDirectory(for: legacyMediaProjectID == nil ? project.id : fresh.id)
            try manager.createDirectory(at: media, withIntermediateDirectories: true)
            try installPracticeMedia(in: media)
            try write(fresh)
            project = fresh
            selectedTrackID = fresh.tracks.first?.id
            canPersist = true
            needsRecovery = false
            DebugLog.shared.record("project", "recovered", details: ["backupCreated": String(recoveryName != nil)])
            errorMessage = recoveryName.map {
                "Practice project opened. The previous file was preserved as \($0)."
            }
        } catch {
            DebugLog.shared.record("project", "recovery_failed", details: diagnosticErrorFields(error))
            canPersist = false
            needsRecovery = true
            errorMessage = "Recovery could not finish. The previous project was not discarded. "
                + error.localizedDescription
        }
    }

    private var selectedTrackIndex: Int? {
        project.tracks.firstIndex { $0.id == selectedTrackID }
    }

    private func commit(_ candidate: ShowProject, action: String, details: [String: String] = [:]) -> Bool {
        guard canPersist else {
            reportReadOnly(action: action)
            return false
        }
        do {
            try write(candidate)
            project = candidate
            DebugLog.shared.record("project", action, details: details)
            return true
        } catch {
            var failure = diagnosticErrorFields(error)
            failure["operation"] = action
            failure["trackID"] = details["trackID"]
            failure["cueID"] = details["cueID"]
            DebugLog.shared.record("project", "save_failed", details: failure)
            errorMessage = "Your change was not saved. The previous project is still intact. "
                + error.localizedDescription
            return false
        }
    }

    private func write(_ candidate: ShowProject) throws {
        try candidate.validated()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(candidate)
        try data.write(to: projectURL, options: .atomic)
    }

    private func installPracticeMedia(in directory: URL? = nil) throws {
        let destination = (directory ?? mediaDirectoryURL).appendingPathComponent("Practice.wav")
        guard !FileManager.default.fileExists(atPath: destination.path) else { return }
        if let bundled = Bundle.main.url(forResource: "Practice", withExtension: "wav") {
            try FileManager.default.copyItem(at: bundled, to: destination)
        } else {
            try PracticeMedia.ensure(at: destination)
        }
    }

    private func reportReadOnly(action: String) {
        DebugLog.shared.record("project", "read_only", details: ["operation": action])
        errorMessage = "Editing is paused to protect the saved project. Use Recover Practice Project to "
            + "make a recovery copy before starting a fresh practice project."
    }

    private enum StoreError: LocalizedError {
        case unsupportedDuration, unplayableMedia
        var errorDescription: String? {
            switch self {
            case .unsupportedDuration:
                return "Choose a local audio or video file with a duration between one frame and 24 hours."
            case .unplayableMedia:
                return "iOS cannot play this media file. Try an ordinary WAV, MP3, M4A, MOV, or MP4 file."
            }
        }
    }
}

/// Localized error descriptions and userInfo may contain media names or paths.
func diagnosticErrorFields(_ error: Error) -> [String: String] {
    let problem = error as NSError
    return ["errorDomain": problem.domain, "errorCode": String(problem.code)]
}
