import Foundation

struct LocalProjectEntry: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let name: String
    let createdAt: Date
    let updatedAt: Date
    let trackCount: Int
}

struct LocalProjectSelection: Codable {
    var version = 1
    var activeID: UUID?
    var tracks: [String: UUID] = [:]
}

enum LocalLibraryError: LocalizedError {
    case emptyName, noSelection, busy, unsupportedVersion, damagedProject, createdButNotOpened

    var errorDescription: String? {
        switch self {
        case .emptyName: return "Enter a project name."
        case .noSelection: return "Create or open a project first."
        case .busy: return "Finish the current import or editor before changing projects."
        case .unsupportedVersion: return "This project library was created with a newer version of CodeCues."
        case .damagedProject: return "This saved project could not be opened. Its files have been preserved."
        case .createdButNotOpened: return "The new project was saved. Open it from Projects to continue."
        }
    }
}

/// Each project has one atomic document containing both its list entry and its
/// content. A separate small selection file can change without rewriting tracks.
struct LocalProjectLibrary {
    let root: URL
    private var folder: URL { root.appendingPathComponent("Projects", isDirectory: true) }
    private static let organizationLock = NSLock()
    private var organizationURL: URL { folder.appendingPathComponent("organization.json") }
    private var selectionURL: URL { folder.appendingPathComponent("selection.json") }
    var legacyProjectURL: URL { root.appendingPathComponent("project.json") }
    private var handoffFolder: URL { root.appendingPathComponent("Handoff", isDirectory: true) }
    private var ownerURL: URL { handoffFolder.appendingPathComponent("legacy-media-owner.json") }
    private let files = FileManager.default

    private struct Document: Codable {
        let version: Int
        let entry: LocalProjectEntry
        let project: ShowProject
    }

    private struct Header: Decodable {
        let version: Int
        let entry: LocalProjectEntry
    }

    private struct Fingerprint: Codable, Equatable {
        let volume: UInt64
        let file: UInt64
        let bytes: UInt64
        let modified: Date
    }

    private struct CachedHeader: Codable {
        let version: Int
        let fingerprint: Fingerprint
        let entry: LocalProjectEntry
    }

    private struct PreviousCheckpoint: Decodable {
        let manifest: ProjectHandoff
    }

    struct Contents {
        var selection: LocalProjectSelection
        var entries: [LocalProjectEntry]
        var legacyMediaOwner: UUID?
        var unreadableEntries: Int
        var cachedHeaders: Int
    }

    func loadOrganization() throws -> ProjectOrganization {
        do { return try ProjectOrganization().merging(read(ProjectOrganization.self, from: organizationURL)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return ProjectOrganization()
        }
    }

    private func updateOrganization(_ edit: (inout ProjectOrganization) throws -> Void) throws -> ProjectOrganization {
        try Self.organizationLock.withLock {
            let previous = try loadOrganization()
            var next = previous
            try edit(&next)
            if next != previous {
                try files.createDirectory(at: folder, withIntermediateDirectories: true)
                try JSONEncoder().encode(next).write(to: organizationURL, options: .atomic)
                // Only reclaim files once the durable state makes every stale write invisible.
                reclaim(deleted: next.deletedProjectIDs.subtracting(previous.deletedProjectIDs))
            }
            return next
        }
    }

    func mergeOrganization(_ incoming: ProjectOrganization) throws -> ProjectOrganization {
        try updateOrganization { $0 = try $0.merging(incoming) }
    }

    func createFolder(id: UUID, named name: String) throws -> ProjectOrganization {
        try updateOrganization { try $0.createFolder(id: id, named: name) }
    }

    func renameFolder(_ id: UUID, to name: String) throws -> ProjectOrganization {
        try updateOrganization { try $0.renameFolder(id, to: name) }
    }

    func deleteFolder(_ id: UUID) throws -> ProjectOrganization {
        try updateOrganization { $0.deleteFolder(id) }
    }

    func moveProject(_ id: UUID, to folderID: UUID?) throws -> ProjectOrganization {
        try updateOrganization { try $0.moveProject(id, to: folderID) }
    }

    func deleteProject(_ id: UUID) throws -> ProjectOrganization {
        try updateOrganization { $0.deleteProject(id) }
    }

    /// Older installs may share root/Media. Only paths owned by this project's UUID
    /// are eligible. A failed removal is retried from the persisted tombstones on launch.
    private func reclaim(deleted ids: Set<UUID>) {
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        for id in ids {
            let ownedPaths = [
                ["Projects", id.uuidString + ".json"],
                ["Projects", "Headers", id.uuidString + ".json"],
                ["Handoff", id.uuidString]
            ]
            for components in ownedPaths {
                let path = components.reduce(canonicalRoot) { $0.appendingPathComponent($1) }
                let parent = path.deletingLastPathComponent().standardizedFileURL
                guard parent.resolvingSymlinksInPath().standardizedFileURL.path == parent.path else { continue }
                do { try files.removeItem(at: path) }
                catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { continue }
                catch {
                    DebugLog.shared.record("project", "deleted_files_cleanup_pending", details: ["projectID": id.uuidString])
                }
            }
        }
    }

    private func filtered(_ selection: LocalProjectSelection, deleting ids: Set<UUID>) -> LocalProjectSelection {
        var result = selection
        if let id = selection.activeID, ids.contains(id) { result.activeID = nil }
        for id in ids { result.tracks.removeValue(forKey: id.uuidString) }
        return result
    }

    private struct PendingImport: Codable {
        let id: UUID
        let previous: LocalProjectSelection
    }

    private var importJournal: URL { folder.appendingPathComponent("pending-cuepoints-import.json") }

    /// The document is the commit point. A crash before it exists rolls back the
    /// selection, the folder assignment and any promoted media at the next open.
    func installImportedProject(_ project: ShowProject, in folderID: UUID?, stagedMediaDirectory: URL?)
        throws -> (entry: LocalProjectEntry, organization: ProjectOrganization, selection: LocalProjectSelection) {
        try Self.organizationLock.withLock {
            try recoverInterruptedImport()
            _ = try project.validated()
            let destination = documentURL(project.id)
            guard !files.fileExists(atPath: destination.path) else { throw CocoaError(.fileWriteFileExists) }
            let current = try loadOrganization()
            guard !current.deletedProjectIDs.contains(project.id) else { throw ProjectOrganizationError.deletedProject }
            var organized = current
            if let folderID { try organized.moveProject(project.id, to: folderID) }
            let previous = try read(LocalProjectSelection.self, from: selectionURL)
            var next = filtered(previous, deleting: organized.deletedProjectIDs)
            next.activeID = project.id
            next.tracks[project.id.uuidString] = project.tracks.first?.id
            let owned = handoffFolder.appendingPathComponent(project.id.uuidString, isDirectory: true)
            guard !files.fileExists(atPath: owned.path) else { throw CocoaError(.fileWriteFileExists) }
            try JSONEncoder().encode(PendingImport(id: project.id, previous: previous)).write(to: importJournal, options: .atomic)
            do {
                if let stagedMediaDirectory {
                    try files.createDirectory(at: owned, withIntermediateDirectories: true)
                    try files.moveItem(at: stagedMediaDirectory, to: owned.appendingPathComponent("Media", isDirectory: true))
                }
                if current != organized { try JSONEncoder().encode(organized).write(to: organizationURL, options: .atomic) }
                try JSONEncoder().encode(next).write(to: selectionURL, options: .atomic)
                let now = Date()
                let entry = try writeDocument(project, createdAt: now, updatedAt: now)
                // If deletion fails, the committed document lets recovery finish safely.
                try? files.removeItem(at: importJournal)
                return (entry, organized, next)
            } catch {
                try recoverInterruptedImport()
                throw error
            }
        }
    }

    private func recoverInterruptedImport() throws {
        let pending: PendingImport
        do { pending = try read(PendingImport.self, from: importJournal) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return }
        do {
            _ = try files.attributesOfItem(atPath: documentURL(pending.id).path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            var org = try loadOrganization()
            let before = org
            org.discardUnpublishedMembership(for: pending.id)
            if org != before { try JSONEncoder().encode(org).write(to: organizationURL, options: .atomic) }
            let selected = try read(LocalProjectSelection.self, from: selectionURL)
            if selected.activeID == pending.id {
                let previous = filtered(pending.previous, deleting: org.deletedProjectIDs)
                try JSONEncoder().encode(previous).write(to: selectionURL, options: .atomic)
            }
            let owned = handoffFolder.appendingPathComponent(pending.id.uuidString)
            if files.fileExists(atPath: owned.path) { try files.removeItem(at: owned) }
        }
        try files.removeItem(at: importJournal)
    }

    func load() throws -> Contents {
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.organizationLock.withLock { try recoverInterruptedImport() }
        let deleted = try loadOrganization().deletedProjectIDs
        reclaim(deleted: deleted)
        var unreadable = 0
        let selection: LocalProjectSelection
        if files.fileExists(atPath: selectionURL.path) {
            selection = try read(LocalProjectSelection.self, from: selectionURL)
            guard selection.version == 1 else { throw LocalLibraryError.unsupportedVersion }
        } else {
            selection = try migrate(unreadable: &unreadable)
        }
        var entries = [LocalProjectEntry]()
        var cachedHeaders = 0
        for url in try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            guard url.pathExtension == "json", let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { continue }
            guard !deleted.contains(id) else { continue }
            do {
                let fingerprint = try? fingerprint(of: url)
                if let fingerprint, let cached = try? read(CachedHeader.self, from: headerURL(id)),
                   cached.version == 1, cached.entry.id == id, cached.fingerprint == fingerprint {
                    entries.append(cached.entry)
                    cachedHeaders += 1
                    continue
                }
                let header = try read(Header.self, from: url)
                guard header.version == 1, header.entry.id == id else { throw LocalLibraryError.damagedProject }
                entries.append(header.entry)
                if let fingerprint, fingerprint == (try? self.fingerprint(of: url)) {
                    cache(header.entry, fingerprint: fingerprint)
                }
            } catch { unreadable += 1 }
        }
        var owner: UUID?
        if files.fileExists(atPath: ownerURL.path) {
            let data = try Data(contentsOf: ownerURL)
            do { owner = try JSONDecoder().decode(UUID.self, from: data) }
            catch {
                // An ambiguous legacy owner must not expose Media to another
                // project. Modern project-specific folders remain available.
                unreadable += 1
            }
        }
        return Contents(selection: filtered(selection, deleting: deleted), entries: Self.sorted(entries), legacyMediaOwner: owner,
                        unreadableEntries: unreadable, cachedHeaders: cachedHeaders)
    }

    private func migrate(unreadable: inout Int, skipDamagedActive: Bool = false) throws -> LocalProjectSelection {
        let deleted = try loadOrganization().deletedProjectIDs
        var selection = LocalProjectSelection()
        var activeTrackIDs = Set<UUID>()
        if files.fileExists(atPath: legacyProjectURL.path) {
            let old: ShowProject?
            let data = try Data(contentsOf: legacyProjectURL)
            do { old = try JSONDecoder().decode(ShowProject.self, from: data).validated() }
            catch {
                guard skipDamagedActive else { throw error }
                unreadable += 1
                old = nil
            }
            if let project = old, !deleted.contains(project.id) {
                // Build 4 may already have switched away from its original media
                // owner. Its persisted mapping takes precedence over the active ID.
                if !files.fileExists(atPath: ownerURL.path) {
                    try files.createDirectory(at: handoffFolder, withIntermediateDirectories: true)
                    try JSONEncoder().encode(project.id).write(to: ownerURL, options: .atomic)
                }
                try migrateProject(project, from: legacyProjectURL)
                selection.activeID = project.id
                activeTrackIDs.formUnion(project.tracks.map(\.id))
            }
        }
        if files.fileExists(atPath: handoffFolder.path) {
            for folder in try files.contentsOfDirectory(at: handoffFolder, includingPropertiesForKeys: nil) {
                guard let id = UUID(uuidString: folder.lastPathComponent), !deleted.contains(id) else { continue }
                let source = folder.appendingPathComponent("checkpoint.json")
                let data: Data
                do { data = try Data(contentsOf: source) }
                catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                    continue
                }
                let project: ShowProject
                let position: HandoffPosition
                do {
                    let manifest = try JSONDecoder().decode(PreviousCheckpoint.self, from: data).manifest
                    project = try manifest.project
                    position = try manifest.position
                    guard project.id == id else { throw LocalLibraryError.damagedProject }
                } catch {
                    unreadable += 1
                    continue
                }
                if id == selection.activeID {
                    if let track = position.trackID, activeTrackIDs.contains(track) { selection.tracks[id.uuidString] = track }
                } else {
                    try migrateProject(project, from: source)
                    selection.tracks[id.uuidString] = position.trackID
                }
            }
        }
        // The marker is committed last. An interrupted migration is retryable.
        try select(selection)
        return selection
    }

    private func migrateProject(_ project: ShowProject, from url: URL) throws {
        guard !files.fileExists(atPath: documentURL(project.id).path) else { return }
        let dates = try url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        let modified = dates.contentModificationDate ?? Date()
        _ = try save(project, createdAt: dates.creationDate ?? modified, updatedAt: modified)
    }

    func project(_ id: UUID) throws -> ShowProject {
        guard try !loadOrganization().deletedProjectIDs.contains(id) else { throw ProjectOrganizationError.deletedProject }
        let document = try read(Document.self, from: documentURL(id))
        guard document.version == 1 else { throw LocalLibraryError.unsupportedVersion }
        guard document.entry.id == id, document.project.id == id else { throw LocalLibraryError.damagedProject }
        return try document.project.validated()
    }

    func save(_ project: ShowProject, createdAt: Date, updatedAt: Date = Date()) throws -> LocalProjectEntry {
        try Self.organizationLock.withLock {
            try writeDocument(project, createdAt: createdAt, updatedAt: updatedAt)
        }
    }

    private func writeDocument(_ project: ShowProject, createdAt: Date, updatedAt: Date) throws -> LocalProjectEntry {
        guard try !loadOrganization().deletedProjectIDs.contains(project.id) else { throw ProjectOrganizationError.deletedProject }
        _ = try project.validated()
        let destination = documentURL(project.id)
        if files.fileExists(atPath: destination.path) {
            // A damaged or newer local record also owns this UUID. Discovery
            // may omit it, but a same-ID cloud download must never replace it.
            _ = try self.project(project.id)
        }
        let entry = LocalProjectEntry(id: project.id, name: project.name, createdAt: createdAt,
                                      updatedAt: updatedAt, trackCount: project.tracks.count)
        let file = Document(version: 1, entry: entry, project: project)
        try JSONEncoder().encode(file).write(to: destination, options: .atomic)
        if let fingerprint = try? fingerprint(of: destination) { cache(entry, fingerprint: fingerprint) }
        return entry
    }

    @discardableResult
    func select(_ selection: LocalProjectSelection) throws -> LocalProjectSelection {
        try Self.organizationLock.withLock {
            let safe = try filtered(selection, deleting: loadOrganization().deletedProjectIDs)
            try JSONEncoder().encode(safe).write(to: selectionURL, options: .atomic)
            return safe
        }
    }

    func discardNewDocument(_ expected: ShowProject) throws {
        guard try project(expected.id) == expected else { throw LocalLibraryError.damagedProject }
        try files.removeItem(at: documentURL(expected.id))
        try? files.removeItem(at: headerURL(expected.id))
    }

    func recoverSelection() throws {
        // Retain every document and legacy file. Only the small broken selection
        // record needs a separate backup before starting a fresh selection.
        if files.fileExists(atPath: selectionURL.path) {
            try files.copyItem(at: selectionURL, to: root.appendingPathComponent("selection-recovery-" + UUID().uuidString + ".json"))
            try select(LocalProjectSelection())
        } else {
            var ignored = 0
            _ = try migrate(unreadable: &ignored, skipDamagedActive: true)
        }
    }

    static func sorted(_ entries: [LocalProjectEntry]) -> [LocalProjectEntry] {
        entries.sorted { $0.updatedAt == $1.updatedAt ? $0.id.uuidString < $1.id.uuidString : $0.updatedAt > $1.updatedAt }
    }

    private func documentURL(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".json") }

    private func headerURL(_ id: UUID) -> URL {
        folder.appendingPathComponent("Headers", isDirectory: true).appendingPathComponent(id.uuidString + ".json")
    }

    private func fingerprint(of url: URL) throws -> Fingerprint {
        let metadata = try files.attributesOfItem(atPath: url.path)
        guard let volume = metadata[.systemNumber] as? NSNumber, let file = metadata[.systemFileNumber] as? NSNumber,
              let bytes = metadata[.size] as? NSNumber, let modified = metadata[.modificationDate] as? Date else {
            throw LocalLibraryError.damagedProject
        }
        return Fingerprint(volume: volume.uint64Value, file: file.uint64Value, bytes: bytes.uint64Value, modified: modified)
    }

    private func cache(_ entry: LocalProjectEntry, fingerprint: Fingerprint) {
        // This index is expendable. The project document remains authoritative
        // for opening, replacing, migrating, and rebuilding any stale header.
        let url = headerURL(entry.id)
        do {
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let header = CachedHeader(version: 1, fingerprint: fingerprint, entry: entry)
            try JSONEncoder().encode(header).write(to: url, options: .atomic)
        } catch { /* Retry the optional cache on the next successful read. */ }
    }

    private func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }
}
