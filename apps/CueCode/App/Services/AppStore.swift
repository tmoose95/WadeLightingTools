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
    @Published private(set) var projects: [LocalProjectEntry] = []
    @Published private(set) var organization = ProjectOrganization()
    @Published private(set) var activeProjectID: UUID?
    var hasActiveProject: Bool { activeProjectID != nil }
    @Published var selectedTrackID: UUID? {
        didSet {
            guard selectedTrackID != oldValue else { return }
            if !switching, let id = activeProjectID, project.id == id {
                var selection = savedSelection
                selection.tracks[id.uuidString] = selectedTrackID
                do {
                    try requireLiveProject(id)
                    savedSelection = try library.select(selection)
                } catch { errorMessage = error.localizedDescription }
            }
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
    private let library: LocalProjectLibrary
    private var savedSelection = LocalProjectSelection()
    private var switching = false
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
        library = LocalProjectLibrary(root: directoryURL)
        // Existing view and render APIs use a nonoptional project. This empty
        // value is never persisted or checkpointed until the user creates one.
        project = ShowProject(name: "", tracks: [])
        do {
            try loadLibrary()
        } catch {
            canPersist = false
            needsRecovery = true
            errorMessage = "CodeCues could not open the project library. Its files have been preserved. " + error.localizedDescription
            DebugLog.shared.record("project", "open_failed", details: diagnosticErrorFields(error))
        }
    }

    private func loadLibrary() throws {
        let contents = try library.load()
        organization = try library.loadOrganization()
        projects = contents.entries.filter { !organization.deletedProjectIDs.contains($0.id) }
        savedSelection = contents.selection
        legacyMediaProjectID = contents.legacyMediaOwner
        if let id = savedSelection.activeID, !organization.deletedProjectIDs.contains(id) {
            let selected = try library.project(id)
            assign(selected, trackID: savedSelection.tracks[id.uuidString])
        }
        if contents.unreadableEntries > 0 {
            errorMessage = "CodeCues preserved \(contents.unreadableEntries) unreadable project file(s). Other projects remain available."
        }
    }

    private func requireLiveProject(_ id: UUID) throws {
        let latest = try library.loadOrganization()
        if latest != organization { reflectOrganization(latest) }
        guard !latest.deletedProjectIDs.contains(id) else { throw ProjectOrganizationError.deletedProject }
    }

    func localProject(_ id: UUID) throws -> ShowProject {
        try requireLiveProject(id)
        return try library.project(id)
    }

    func savedTrackID(for projectID: UUID) -> UUID? {
        savedSelection.tracks[projectID.uuidString]
    }

    func cacheProject(_ candidate: ShowProject) throws {
        guard canPersist else { throw HandoffStoreError.recoveryRequired }
        try requireLiveProject(candidate.id)
        try candidate.validated()
        guard !projects.contains(where: { $0.id == candidate.id }) else { return }
        try write(candidate)
    }

    @discardableResult
    func createProject(named name: String, in folderID: UUID? = nil) throws -> UUID {
        try requireSwitch()
        let trimmed = try Self.projectName(name)
        let next = ShowProject(name: trimmed)
        let entry = try library.save(next, createdAt: Date())
        do {
            if let folderID { organization = try library.moveProject(next.id, to: folderID) }
            try open(next, selection: nil)
        } catch {
            // This call created the empty document and has not published it.
            // A failed selection must not turn the next Create tap into a duplicate.
            do {
                try library.discardNewDocument(next)
            } catch {
                projects = LocalProjectLibrary.sorted(projects + [entry])
                throw LocalLibraryError.createdButNotOpened
            }
            if organization.folderID(for: next.id) != nil,
               let cleaned = try? library.moveProject(next.id, to: nil) { organization = cleaned }
            throw error
        }
        projects = LocalProjectLibrary.sorted(projects + [entry])
        return next.id
    }

    func openProject(_ id: UUID) throws {
        try requireSwitch()
        let next = try localProject(id)
        try open(next, selection: savedSelection.tracks[id.uuidString])
    }

    func renameProject(_ id: UUID, to name: String) throws {
        guard canPersist else { throw HandoffStoreError.recoveryRequired }
        var next = try localProject(id)
        next.name = try Self.projectName(name)
        try write(next)
        if activeProjectID == id { project = next }
        DebugLog.shared.record("project", "project_renamed")
    }

    @discardableResult
    func createFolder(named name: String) throws -> UUID {
        guard canPersist else { throw HandoffStoreError.recoveryRequired }
        let id = UUID()
        reflectOrganization(try library.createFolder(id: id, named: name))
        DebugLog.shared.record("library", "folder_created")
        return id
    }

    func renameFolder(_ id: UUID, to name: String) throws {
        guard canPersist else { throw HandoffStoreError.recoveryRequired }
        reflectOrganization(try library.renameFolder(id, to: name))
        DebugLog.shared.record("library", "folder_renamed")
    }

    func deleteFolder(_ id: UUID) throws {
        guard canPersist else { throw HandoffStoreError.recoveryRequired }
        reflectOrganization(try library.deleteFolder(id))
        DebugLog.shared.record("library", "folder_deleted")
    }

    func moveProject(_ id: UUID, to folderID: UUID?) throws {
        guard canPersist else { throw HandoffStoreError.recoveryRequired }
        reflectOrganization(try library.moveProject(id, to: folderID))
        DebugLog.shared.record("library", "project_moved")
    }

    func deleteProject(_ id: UUID) throws {
        guard canPersist else { throw HandoffStoreError.recoveryRequired }
        if id == activeProjectID { try requireSwitch() }
        reflectOrganization(try library.deleteProject(id))
        DebugLog.shared.record("library", "project_deleted")
    }

    func applyOrganization(_ incoming: ProjectOrganization) throws {
        guard canPersist else { throw HandoffStoreError.recoveryRequired }
        reflectOrganization(try library.mergeOrganization(incoming))
    }

    private func reflectOrganization(_ updated: ProjectOrganization) {
        if organization != updated { organization = updated }
        let deleted = updated.deletedProjectIDs
        if projects.contains(where: { deleted.contains($0.id) }) {
            projects.removeAll { deleted.contains($0.id) }
        }
        if let id = activeProjectID, deleted.contains(id) {
            switching = true
            activeProjectID = nil
            selectedTrackID = nil
            project = ShowProject(name: "", tracks: [])
            openEditors.removeAll()
            switching = false
        }
        var selection = savedSelection
        if let id = selection.activeID, deleted.contains(id) { selection.activeID = nil }
        selection.tracks = selection.tracks.filter { item in
            UUID(uuidString: item.key).map { !deleted.contains($0) } ?? true
        }
        // A durable tombstone also filters the on-disk pointer when loading.
        // A stale scene must not overwrite a different scene's current selection.
        savedSelection = selection
    }

    private static func projectName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LocalLibraryError.emptyName }
        return trimmed
    }

    private func requireSwitch() throws {
        guard canPersist else { throw HandoffStoreError.recoveryRequired }
        guard !isImporting, !isEditingProject else { throw LocalLibraryError.busy }
    }

    private func open(_ next: ShowProject, selection: UUID?) throws {
        try requireLiveProject(next.id)
        let requested = next.tracks.first(where: { $0.id == selection })?.id
        let trackID = requested ?? next.tracks.first?.id
        var pointer = savedSelection
        pointer.activeID = next.id
        pointer.tracks[next.id.uuidString] = requested
        let accepted = try library.select(pointer)
        guard accepted.activeID == next.id else {
            reflectOrganization(try library.loadOrganization())
            throw ProjectOrganizationError.deletedProject
        }
        savedSelection = accepted
        assign(next, trackID: trackID)
    }

    private func assign(_ next: ShowProject, trackID: UUID?) {
        switching = true
        project = next
        activeProjectID = next.id
        selectedTrackID = next.tracks.first(where: { $0.id == trackID })?.id ?? next.tracks.first?.id
        switching = false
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
    }

    func mediaDirectory(for id: UUID) -> URL {
        if id == legacyMediaProjectID {
            return directoryURL.appendingPathComponent("Media", isDirectory: true)
        }
        return directoryURL.appendingPathComponent("Handoff/\(id.uuidString)/Media", isDirectory: true)
    }

    /// Metadata-first handoff can display track lists and cues while the
    /// transport downloads the selected asset into its project-scoped folder.
    func activateHandoff(_ candidate: ShowProject, selection: UUID?, allowPendingMedia: Bool = false) throws {
        try requireSwitch()
        try requireLiveProject(candidate.id)
        try candidate.validated()
        let media = mediaDirectory(for: candidate.id)
        if !allowPendingMedia {
            for name in Set(candidate.tracks.compactMap(\.mediaFilename)) {
                guard FileManager.default.isReadableFile(atPath: media.appendingPathComponent(name).path) else {
                    throw HandoffStoreError.mediaUnavailable
                }
            }
        }
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        if activeProjectID != candidate.id || candidate != project { try write(candidate) }
        try open(candidate, selection: selection)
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
    func createTag(named name: String, icon: CueTagIcon, color: CueTagColor) throws -> CueTag {
        var candidate = project
        let tag = try candidate.createTag(named: name, icon: icon, color: color)
        try saveTag(tag, in: candidate, action: "tag_created")
        return tag
    }

    @discardableResult
    func updateTag(id: String, name: String, icon: CueTagIcon, color: CueTagColor) throws -> CueTag {
        var candidate = project
        let tag = try candidate.updateTag(id: id, name: name, icon: icon, color: color)
        try saveTag(tag, in: candidate, action: "tag_edited")
        return tag
    }

    private func saveTag(_ tag: CueTag, in candidate: ShowProject, action: String) throws {
        guard canPersist else { throw HandoffStoreError.recoveryRequired }
        guard activeProjectID == candidate.id else { throw LocalLibraryError.noSelection }
        guard candidate != project else { return }
        try write(candidate)
        project = candidate
        DebugLog.shared.record("project", action, details: ["tagID": tag.id])
    }

    @discardableResult
    func addCue(tag supplied: CueTag, frame: Int64) -> Cue? {
        guard let trackIndex = selectedTrackIndex,
              let tag = project.availableTags.first(where: { $0.id == supplied.id }) else { return nil }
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
        let track = candidate.tracks[trackIndex]
        // The last imported cue is a provisional end until the user links media.
        if track.cuePointsCSV != nil, track.mediaFilename == nil, cue.frame > track.durationFrames,
           cue.frame <= track.rate.framesPerDay - track.configuredPreRollFrames {
            candidate.tracks[trackIndex].durationFrames = cue.frame
        }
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
        guard let id = activeProjectID else { return }
        do { try renameProject(id, to: name) }
        catch { errorMessage = error.localizedDescription }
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

    @discardableResult
    func importMedia(url: URL) async -> ImportedTrack? {
        guard !isImporting else { return nil }
        guard canPersist else { reportReadOnly(action: "import"); return nil }
        guard let id = activeProjectID else {
            errorMessage = LocalLibraryError.noSelection.localizedDescription
            return nil
        }
        isImporting = true
        defer { isImporting = false }
        DebugLog.shared.record("project", "import_started")
        do {
            let asset = try await ImportedMediaAsset.copyAndAnalyze(url, into: mediaDirectory(for: id))
            var committed = false
            defer { if !committed { try? FileManager.default.removeItem(at: asset.url) } }
            try Task.checkCancellation()
            guard activeProjectID == id else { throw CancellationError() }
            let rate = asset.clock?.rate ?? .fps30
            let title = url.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            let track = ShowTrack(name: title.isEmpty ? "Imported media" : title, rate: rate,
                durationFrames: max(1, rate.frames(forSeconds: asset.seconds)), timecodeStartFrames: asset.clock?.startFrame ?? 0,
                mediaFilename: asset.url.lastPathComponent, isVideo: asset.isVideo, audioRouting: asset.routing)
            var candidate = project
            candidate.tracks.append(track)
            committed = commit(candidate, action: "media_imported", details: ["trackID": track.id.uuidString,
                "video": String(track.isVideo), "durationFrames": String(track.durationFrames), "fps": String(rate.nominalFPS)])
            if committed { selectedTrackID = track.id; return ImportedTrack(track: track, notice: asset.notice) }
        } catch is CancellationError {
            DebugLog.shared.record("project", "import_cancelled")
        } catch {
            DebugLog.shared.record("project", "import_failed", details: diagnosticErrorFields(error))
            errorMessage = "The media was not imported. " + error.localizedDescription
        }
        return nil
    }

    func readCuePointsFile(_ url: URL) async throws -> CuePointsDocument {
        let result = try await Task.detached(priority: .userInitiated) {
            try ProjectImportFile.read(url) { source in
                let handle = try FileHandle(forReadingFrom: source)
                defer { try? handle.close() }
                let limit = CuePointsCSV.maximumFileBytes
                let count = try handle.seekToEnd()
                guard count <= limit else { throw CuePointsImportError.fileTooLarge }
                try handle.seek(toOffset: 0)
                var data = Data()
                while let block = try handle.read(upToCount: 262_144), !block.isEmpty {
                    guard data.count <= limit - block.count else { throw CuePointsImportError.fileTooLarge }
                    data.append(block)
                }
                return try CuePointsCSV.parse(data)
            }
        }.value
        try Task.checkCancellation()
        return result
    }

    /// All media are private to a freshly allocated UUID. Existing documents and originals
    /// stay intact if any attachment, clock validation or persistent write fails.
    func importCuePoints(_ source: ShowProject, in folderID: UUID? = nil, mediaFolder: URL? = nil) async throws -> [String] {
        try requireSwitch()
        var next = source
        next.id = UUID()
        next.name = try Self.projectName(next.name)
        _ = try next.validated()
        guard !next.tracks.isEmpty, next.tracks.allSatisfy({ $0.mediaFilename == nil }) else { throw CuePointsImportError.invalidProject }
        if let folderID, !organization.folders.contains(where: { $0.id == folderID }) { throw ProjectOrganizationError.missingFolder }
        isImporting = true
        defer { isImporting = false }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CuePoints-import-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var notices = [String]()
        if let mediaFolder {
            let access = mediaFolder.startAccessingSecurityScopedResource()
            defer { if access { mediaFolder.stopAccessingSecurityScopedResource() } }
            let names = next.tracks.map(\.name)
            let matches = try await Task.detached(priority: .userInitiated) {
                try CuePointsMediaFolder.matches(in: mediaFolder, trackNames: names)
            }.value
            for index in next.tracks.indices {
                try Task.checkCancellation()
                guard let url = matches[index] else { continue }
                let asset = try await ImportedMediaAsset.copyAndAnalyze(url, into: directory)
                let linked = try asset.linking(to: next.tracks[index])
                next.tracks[index] = linked.track
                if let notice = linked.notice { notices.append(linked.track.name + " — " + notice) }
            }
        }
        try Task.checkCancellation()
        let hasMedia = next.tracks.contains { $0.mediaFilename != nil }
        let result = try library.installImportedProject(next, in: folderID, stagedMediaDirectory: hasMedia ? directory : nil)
        organization = result.organization
        savedSelection = result.selection
        projects = LocalProjectLibrary.sorted(projects + [result.entry])
        assign(next, trackID: next.tracks.first?.id)
        DebugLog.shared.record("project", "cuepoints_imported", details: ["tracks": String(next.tracks.count)])
        return notices
    }

    func linkCuePointsMedia(url: URL, to trackID: UUID) async throws -> ImportedTrack {
        guard canPersist else { throw HandoffStoreError.recoveryRequired }
        guard !isImporting else { throw LocalLibraryError.busy }
        guard let id = activeProjectID, let original = project.tracks.first(where: { $0.id == trackID }) else {
            throw CuePointsImportError.unavailableTrack
        }
        isImporting = true
        defer { isImporting = false }
        let asset = try await ImportedMediaAsset.copyAndAnalyze(url, into: mediaDirectory(for: id))
        var committed = false
        defer { if !committed { try? FileManager.default.removeItem(at: asset.url) } }
        try Task.checkCancellation()
        var candidate = try localProject(id)
        guard id == activeProjectID, let index = candidate.tracks.firstIndex(where: { $0.id == trackID }),
              candidate.tracks[index].mediaFilename == original.mediaFilename else { throw CuePointsImportError.unavailableTrack }
        let linked = try asset.linking(to: candidate.tracks[index])
        candidate.tracks[index] = linked.track
        try write(candidate)
        committed = true
        project = candidate
        DebugLog.shared.record("project", "cuepoints_media_linked", details: ["trackID": trackID.uuidString])
        return linked
    }

    func exportCuePointsCSV(trackID: UUID? = nil) throws -> URL {
        guard let id = activeProjectID else { throw LocalLibraryError.noSelection }
        try requireLiveProject(id)
        let csv = try CuePointsCSV.export(project: project, trackID: trackID)
        let title = trackID.flatMap { id in project.tracks.first(where: { $0.id == id })?.name } ?? project.name
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CuePoints-Exports")
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_"))
        let safe = String(title.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }.prefix(60))
        let url = directory.appendingPathComponent("CuePoints-" + safe + ".csv")
        do { try Data(csv.utf8).write(to: url, options: .atomic) }
        catch { try? FileManager.default.removeItem(at: directory); throw error }
        DebugLog.shared.record("project", "cuepoints_csv_exported", details: ["scope": trackID == nil ? "project" : "track"])
        return url
    }

    func mediaURL(for track: ShowTrack) -> URL? {
        guard hasActiveProject, project.tracks.contains(where: { $0.id == track.id }),
              let filename = track.mediaFilename else { return nil }
        // Defend here as well as at JSON validation, because views can draft tracks.
        guard !filename.isEmpty, !filename.hasPrefix("."),
              !filename.contains("/"), !filename.contains("\\"),
              !filename.contains(":"), !filename.contains("%") else { return nil }
        let url = mediaDirectoryURL.appendingPathComponent(filename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func exportGrandMA3() throws -> URL {
        do {
            guard let id = activeProjectID else { throw LocalLibraryError.noSelection }
            try requireLiveProject(id)
            let xml = try GrandMA3Export.xml(for: project)
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("CodeCues-MA3", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_"))
            let title = project.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let safe = String(title.prefix(60).unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
            let url = directory.appendingPathComponent(safe.isEmpty ? "CodeCues" : "CodeCues-" + safe)
                .appendingPathExtension("xml")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            do { try Data(xml.utf8).write(to: url, options: .atomic) }
            catch { try? FileManager.default.removeItem(at: directory); throw error }
            DebugLog.shared.record("project", "grandma3_exported", details: ["tracks": String(project.tracks.count)])
            return url
        } catch {
            DebugLog.shared.record("project", "grandma3_export_failed", details: diagnosticErrorFields(error))
            throw error
        }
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
        let filename = "CodeCues-\(basename)-\(UUID().uuidString.prefix(8)).csv"
        let url = directory.appendingPathComponent(filename)
        try Data(CueCSV.export(project: project).utf8).write(to: url, options: .atomic)
        return url
    }

    func recoverProjectLibrary() {
        guard needsRecovery, !isImporting else { return }
        do {
            try library.recoverSelection()
            activeProjectID = nil
            project = ShowProject(name: "", tracks: [])
            selectedTrackID = nil
            errorMessage = nil
            try loadLibrary()
            canPersist = true
            needsRecovery = false
            DebugLog.shared.record("project", "library_recovered")
        } catch {
            errorMessage = "The library could not be reopened. Its project files were preserved. " + error.localizedDescription
        }
    }

    private var selectedTrackIndex: Int? {
        project.tracks.firstIndex { $0.id == selectedTrackID }
    }

    private func commit(_ candidate: ShowProject, action: String, details: [String: String] = [:]) -> Bool {
        guard canPersist, hasActiveProject, candidate.id == activeProjectID else {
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
        let created = projects.first(where: { $0.id == candidate.id })?.createdAt ?? Date()
        let entry: LocalProjectEntry
        do { entry = try library.save(candidate, createdAt: created) }
        catch ProjectOrganizationError.deletedProject {
            reflectOrganization(try library.loadOrganization())
            throw ProjectOrganizationError.deletedProject
        }
        projects = LocalProjectLibrary.sorted(projects.filter { $0.id != entry.id } + [entry])
    }

    private func reportReadOnly(action: String) {
        DebugLog.shared.record("project", "read_only", details: ["operation": action])
        errorMessage = hasActiveProject ? "Editing is paused. Reopen the library from Projects to continue." : LocalLibraryError.noSelection.localizedDescription
    }


}

/// Localized error descriptions and userInfo may contain media names or paths.
func diagnosticErrorFields(_ error: Error) -> [String: String] {
    let problem = error as NSError
    return ["errorDomain": problem.domain, "errorCode": String(problem.code)]
}
