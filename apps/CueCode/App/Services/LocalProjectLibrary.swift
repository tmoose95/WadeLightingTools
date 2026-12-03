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

    func load() throws -> Contents {
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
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
        return Contents(selection: selection, entries: Self.sorted(entries), legacyMediaOwner: owner,
                        unreadableEntries: unreadable, cachedHeaders: cachedHeaders)
    }

    private func migrate(unreadable: inout Int, skipDamagedActive: Bool = false) throws -> LocalProjectSelection {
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
            if let project = old {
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
                guard let id = UUID(uuidString: folder.lastPathComponent) else { continue }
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
        let document = try read(Document.self, from: documentURL(id))
        guard document.version == 1 else { throw LocalLibraryError.unsupportedVersion }
        guard document.entry.id == id, document.project.id == id else { throw LocalLibraryError.damagedProject }
        return try document.project.validated()
    }

    func save(_ project: ShowProject, createdAt: Date, updatedAt: Date = Date()) throws -> LocalProjectEntry {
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

    func select(_ selection: LocalProjectSelection) throws {
        try JSONEncoder().encode(selection).write(to: selectionURL, options: .atomic)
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
