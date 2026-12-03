import CryptoKit
import Foundation
import Darwin

enum HandoffTransportError: LocalizedError {
    case unavailable, accountChanged, discoveryPending, downloadPending(String)
    case invalidMediaName, mediaMissing(String), mediaConflict(String), conflictingRevision, corruptAttachment

    var errorDescription: String? {
        switch self {
        case .unavailable: return "iCloud Drive is unavailable. Your changes are saved on this device."
        case .accountChanged: return "The iCloud account changed. Choose whether to sync this project with the current account."
        case .discoveryPending: return "Waiting for iCloud to finish finding projects."
        case .downloadPending(let name): return "Waiting for iCloud to download \(name)."
        case .invalidMediaName: return "The project contains an invalid media filename."
        case .mediaMissing(let name): return "The media file \(name) is unavailable."
        case .mediaConflict(let name): return "Two different media files use the name \(name). Both originals have been preserved."
        case .conflictingRevision: return "Two different project versions have the same revision ID."
        case .corruptAttachment: return "A downloaded media file did not match its saved contents."
        }
    }
}

struct HandoffCatalogEntry: Equatable, Sendable {
    let projectID: UUID
    let name: String?
    let modifiedAt: Date
    let version: String
}

struct HandoffHeadSnapshot: Sendable {
    let version: String
    /// nil when the caller already has the verified versions of all these heads.
    let revisions: [Data]?
}

/// Transfers mergeable per-device project heads and immutable, content-addressed media. The local project
/// remains authoritative until the caller has validated, hydrated and committed a revision.
actor ICloudProjectTransport {
    private let replica: URL?
    private let manager = FileManager.default
    private let containerID = "iCloud.com.wadelightingtools.CueCode"
    private static let replicaWriteLock = NSLock()
    // UserDefaults supports concurrent access by the metadata and transfer actors.
    private final class Preferences: @unchecked Sendable {
        let storage: UserDefaults
        init(_ storage: UserDefaults) { self.storage = storage }
    }
    private nonisolated let preferences: Preferences
    private var defaults: UserDefaults { preferences.storage }
    private nonisolated let fingerprintDirectory: URL
    private nonisolated let transferDirectory: URL
    private static let accountLock = NSLock()
    private var identityCache: (token: NSObjectProtocol, id: String)?
    private var diskFingerprintCount = 0
    var mediaHashPasses: Int { diskFingerprintCount }
    private var lastAccount: String?
    private var cachedRevisions: [URL: (version: String, data: Data)] = [:]
    private var cachedOrganizations: [URL: (stamp: FileStamp, value: ProjectOrganization)] = [:]
    private var deletedProjects: Set<UUID> = []
    private var cachedDigests: [URL: (stamp: FileStamp, digest: String)] = [:]
    private var cachedReferences: [URL: (stamp: FileStamp, reference: MediaReference)] = [:]
    private var publishedTitles: [URL: String] = [:]
    private var nativeRoot: URL?
    private let installationID: UUID

    init(localReplica: URL? = nil, defaults: UserDefaults = .standard, localStateDirectory: URL? = nil) {
        replica = localReplica
        preferences = Preferences(defaults)
        let cache = localReplica == nil ? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CueCode", isDirectory: true)
            : FileManager.default.temporaryDirectory.appendingPathComponent("CueCodeReplicaFingerprints/" +
                Self.hash(Data(localReplica!.standardizedFileURL.path.utf8)), isDirectory: true)
        fingerprintDirectory = (localStateDirectory ?? cache).appendingPathComponent("MediaFingerprints", isDirectory: true)
        let support = localReplica == nil ? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CueCode", isDirectory: true) : cache
        transferDirectory = (localStateDirectory ?? support).appendingPathComponent("PendingHandoffMedia", isDirectory: true)
        if localReplica != nil { installationID = UUID() }
        else if let saved = defaults.string(forKey: "CueCodeHandoffInstallationID"), let id = UUID(uuidString: saved) {
            installationID = id
        } else {
            installationID = UUID()
            defaults.set(installationID.uuidString, forKey: "CueCodeHandoffInstallationID")
        }
    }

    nonisolated func transferWorker() -> ICloudProjectTransport {
        ICloudProjectTransport(copying: self)
    }

    private init(copying other: ICloudProjectTransport) {
        replica = other.replica
        preferences = other.preferences
        fingerprintDirectory = other.fingerprintDirectory
        transferDirectory = other.transferDirectory
        installationID = other.installationID
    }

    private struct FileStamp: Equatable, Codable {
        let size: Int
        let modifiedSeconds: Int
        let modifiedNanos: Int
        let changedSeconds: Int
        let changedNanos: Int
        let device: Int32
        let identifier: UInt64

        var version: String {
            "\(device):\(identifier):\(size):\(modifiedSeconds):\(modifiedNanos):\(changedSeconds):\(changedNanos)"
        }
    }

    private struct Fingerprint: Codable {
        let stamp: FileStamp
        let digest: String
    }

    private struct MediaReference: Codable, Equatable {
        let filename: String
        let sha256: String
        let size: Int
    }

    private struct Location {
        let root: URL
        let account: String
    }

    private struct Head: Codable {
        let revisionID: UUID
        let requestDigest: String
        let manifest: ProjectHandoff
    }

    func accountIdentifier() throws -> String {
        if let replica { return "replica-" + Self.hash(Data(replica.standardizedFileURL.path.utf8)) }
        guard let token = manager.ubiquityIdentityToken else { throw HandoffTransportError.unavailable }
        if let cached = identityCache, token.isEqual(cached.token) { return cached.id }
        let id: String = try Self.accountLock.withLock {
            let key = "CueCodeHandoffUbiquityIdentity"
            if let stored = defaults.dictionary(forKey: key),
               let data = stored["token"] as? Data, let id = stored["id"] as? String,
               let previous = try? Self.unarchiveToken(data), token.isEqual(previous) { return id }
            let data = try NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: false)
            let id = UUID().uuidString
            defaults.set(["token": data, "id": id], forKey: key)
            return id
        }
        identityCache = (token, id)
        return id
    }

    private static func unarchiveToken(_ data: Data) throws -> Any? {
        let reader = try NSKeyedUnarchiver(forReadingFrom: data)
        reader.requiresSecureCoding = false // Apple's opaque ubiquity token guarantees NSCoding.
        defer { reader.finishDecoding() }
        return reader.decodeObject(forKey: NSKeyedArchiveRootObjectKey)
    }

    private func location(_ expected: String?) throws -> Location {
        try Task.checkCancellation()
        let account = try accountIdentifier()
        if let expected, expected != account { throw HandoffTransportError.accountChanged }
        if account != lastAccount {
            cachedOrganizations.removeAll()
            deletedProjects.removeAll()
            cachedRevisions.removeAll()
            cachedDigests.removeAll()
            cachedReferences.removeAll()
            publishedTitles.removeAll()
            lastAccount = account
        }
        if let replica { return Location(root: replica, account: account) }
        guard let container = manager.url(forUbiquityContainerIdentifier: containerID) else {
            throw HandoffTransportError.unavailable
        }
        let root = container.appendingPathComponent("Documents/CueCode", isDirectory: true)
        nativeRoot = root
        return Location(root: root, account: account)
    }

    private func checkAccount(_ expected: String) throws {
        try Task.checkCancellation()
        guard try accountIdentifier() == expected else { throw HandoffTransportError.accountChanged }
    }

    private func projectFolder(_ id: UUID, at root: URL) -> URL {
        root.appendingPathComponent("Projects", isDirectory: true).appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func diskEntries(_ directory: URL) throws -> [URL] {
        guard manager.fileExists(atPath: directory.path) else { return [] }
        return try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    }

    private func organizationItems(in directory: URL, extension suffix: String) throws -> [URL] {
        try diskEntries(directory).compactMap { entry in
            var name = entry.lastPathComponent
            if name.hasPrefix("."), name.hasSuffix(".icloud") { name = String(name.dropFirst().dropLast(7)) }
            let url = directory.appendingPathComponent(name)
            guard url.pathExtension == suffix, UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil else { return nil }
            return url
        }
    }

    private func deletionURL(_ id: UUID, root: URL) -> URL {
        root.appendingPathComponent("DeletedProjects").appendingPathComponent(id.uuidString + ".cuecodedeleted")
    }

    private func requireLiveProject(_ id: UUID, at target: Location) throws {
        try checkAccount(target.account)
        if deletedProjects.contains(id) || existsInCloud(deletionURL(id, root: target.root)) {
            throw ProjectOrganizationError.deletedProject
        }
    }

    /// Marker filenames are available independently of another device's folder
    /// snapshot. The coordinator can apply removals while that download is pending.
    func observedDeletedProjectIDs(expectedAccountID: String) throws -> Set<UUID> {
        _ = try location(expectedAccountID)
        return deletedProjects
    }

    private func readOrganizationFile(_ path: URL) throws -> ProjectOrganization {
        try requireDownloaded(path)
        let stamp = try fileStamp(path)
        if let cached = cachedOrganizations[path], cached.stamp == stamp { return cached.value }
        let value = try readCloud(path) { try JSONDecoder().decode(ProjectOrganization.self, from: Data(contentsOf: $0)) }
        cachedOrganizations[path] = (stamp, value)
        return value
    }

    /// One small snapshot per writer avoids concurrent replacement by other devices.
    /// A zero-byte deletion marker is discoverable even before a snapshot downloads.
    func syncOrganization(_ local: ProjectOrganization, expectedAccountID: String? = nil) async throws -> ProjectOrganization {
        let target = try location(expectedAccountID)
        let directory = target.root.appendingPathComponent("Organization")
        let mine = directory.appendingPathComponent(installationID.uuidString + ".cuecodeorganization")
        var paths = Set(try organizationItems(in: directory, extension: "cuecodeorganization"))
        let markers = try organizationItems(in: target.root.appendingPathComponent("DeletedProjects"), extension: "cuecodedeleted")
        var visibleMarkers = Set(markers.compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) })
        if replica == nil {
            let index = try await HandoffMetadataIndex.shared.snapshot(in: target.root, account: target.account, waitForInitial: false)
            try checkAccount(target.account)
            paths.formUnion(index.organizationFiles)
            visibleMarkers.formUnion(index.deletedProjectIDs)
        }
        deletedProjects.formUnion(visibleMarkers)
        var wrote = false
        for id in local.deletedProjectIDs.subtracting(visibleMarkers) {
            let marker = deletionURL(id, root: target.root)
            if !existsInCloud(marker) {
                try coordinatedWrite(marker) { url in
                    try self.checkAccount(target.account)
                    if !self.existsInCloud(url) {
                        try Data().write(to: url, options: .atomic)
                        wrote = true
                    }
                }
            }
            deletedProjects.insert(id)
        }
        var remote = ProjectOrganization()
        for path in paths {
            try checkAccount(target.account)
            remote = try remote.merging(readOrganizationFile(path))
            if replica == nil {
                for conflict in NSFileVersion.unresolvedConflictVersionsOfItem(at: path) ?? [] {
                    let value = try JSONDecoder().decode(ProjectOrganization.self, from: Data(contentsOf: conflict.url))
                    remote = try remote.merging(value)
                }
            }
        }
        var merged = try remote.merging(local)
        for id in deletedProjects { merged.deleteProject(id) }
        if merged != remote {
            try coordinatedWrite(mine) { url in
                try self.checkAccount(target.account)
                if self.existsInCloud(url) {
                    try self.requireDownloaded(url)
                    let current = try JSONDecoder().decode(ProjectOrganization.self, from: Data(contentsOf: url))
                    merged = try merged.merging(current)
                    if current == merged { return }
                }
                try Self.encode(merged).write(to: url, options: .atomic)
                wrote = true
            }
        }
        deletedProjects.formUnion(merged.deletedProjectIDs)
        try checkAccount(target.account)
        if wrote {
            await HandoffMetadataIndex.shared.organizationChanged(root: target.root, account: target.account)
            try checkAccount(target.account)
        }
        return merged
    }

    private func revisionID(for url: URL) -> UUID? {
        guard url.pathExtension == "cuecoderevision" else { return nil }
        return UUID(uuidString: url.deletingPathExtension().lastPathComponent)
    }

    private func diskRevisions(in folder: URL) throws -> [URL] {
        try diskEntries(folder.appendingPathComponent("Revisions", isDirectory: true)).compactMap { entry in
            let name = entry.lastPathComponent
            let normalized = name.hasPrefix(".") && name.hasSuffix(".icloud")
                ? entry.deletingLastPathComponent().appendingPathComponent(String(name.dropFirst().dropLast(7))) : entry
            return revisionID(for: normalized) == nil ? nil : normalized
        }
    }

    func changes(expectedAccountID: String? = nil) async throws -> AsyncStream<Set<UUID>> {
        let target = try location(expectedAccountID)
        return try await HandoffMetadataIndex.shared.changes(in: target.root, account: target.account, native: replica == nil)
    }

    func projectIDs(expectedAccountID: String? = nil) async throws -> [UUID] {
        try await catalog(expectedAccountID: expectedAccountID).map(\.projectID)
    }

    /// Discover projects and their names from provider metadata; leave unrelated project
    /// manifests, attachment indices and media entirely untouched.
    func catalog(expectedAccountID: String? = nil) async throws -> [HandoffCatalogEntry] {
        let target = try location(expectedAccountID)
        let records: [HandoffMetadataRecord]
        if replica == nil {
            let index = try await HandoffMetadataIndex.shared.snapshot(in: target.root, account: target.account,
                                                                       waitForInitial: true)
            try checkAccount(target.account)
            deletedProjects.formUnion(index.deletedProjectIDs)
            records = index.records
        } else {
            let projects = target.root.appendingPathComponent("Projects")
            var local: [HandoffMetadataRecord] = []
            for folder in try diskEntries(projects) where UUID(uuidString: folder.lastPathComponent) != nil {
                var files = try diskRevisions(in: folder)
                for writer in try diskEntries(folder.appendingPathComponent("Catalog")) {
                    files += try diskEntries(writer)
                }
                for file in files {
                    let attributes = try file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                    if let entry = HandoffMetadataRecord.parse(url: file, projects: projects,
                        modified: attributes.contentModificationDate ?? .distantPast, size: Int64(attributes.fileSize ?? 0)) {
                        local.append(entry)
                    }
                }
            }
            records = local
        }
        try checkAccount(target.account)
        let markers = try organizationItems(in: target.root.appendingPathComponent("DeletedProjects"), extension: "cuecodedeleted")
        deletedProjects.formUnion(markers.compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) })
        return Dictionary(grouping: records, by: \.projectID).compactMap { id, items in
            guard !deletedProjects.contains(id) else { return nil }
            let heads = items.filter { $0.title == nil }.sorted { a, b in
                a.modifiedAt == b.modifiedAt ? a.writerID.uuidString > b.writerID.uuidString : a.modifiedAt > b.modifiedAt
            }
            guard let latest = heads.first else { return nil }
            let markers = items.filter { $0.title != nil }.sorted { $0.modifiedAt > $1.modifiedAt }
            let name = markers.first(where: { $0.writerID == latest.writerID })?.title ?? markers.first?.title
            let versions = items.map { $0.url.lastPathComponent + $0.version }.sorted().joined(separator: "|")
            return HandoffCatalogEntry(projectID: id, name: name, modifiedAt: latest.modifiedAt, version: Self.hash(Data(versions.utf8)))
        }.sorted { $0.projectID.uuidString < $1.projectID.uuidString }
    }

    func readRevisions(projectID: UUID, expectedAccountID: String? = nil) async throws -> [Data] {
        try await readLatest(projectID: projectID, expectedAccountID: expectedAccountID).revisions ?? []
    }

    /// Select by known project ID immediately, including on a cold launch. There is no
    /// dependency on unrelated downloads or on the global query finishing its first gather.
    func readLatest(projectID: UUID, since previousVersion: String? = nil,
                    expectedAccountID: String? = nil) async throws -> HandoffHeadSnapshot {
        let target = try location(expectedAccountID)
        try requireLiveProject(projectID, at: target)
        let folder = projectFolder(projectID, at: target.root)
        let state: HandoffMetadataIndex.Snapshot
        if replica == nil {
            state = try await HandoffMetadataIndex.shared.snapshot(in: target.root, account: target.account,
                                                                   waitForInitial: false, projectID: projectID)
        } else {
            state = HandoffMetadataIndex.Snapshot(records: [], gathered: true)
        }
        try checkAccount(target.account)
        deletedProjects.formUnion(state.deletedProjectIDs)
        try requireLiveProject(projectID, at: target)
        var cloud: [UUID: HandoffMetadataRecord] = [:]
        for item in state.records where item.title == nil { cloud[item.writerID] = item }
        let disk = try diskRevisions(in: folder)
        let writers = Set(disk.compactMap(revisionID(for:))).union(cloud.keys)
        if writers.isEmpty, !state.gathered { throw HandoffTransportError.discoveryPending }
        var heads: [(url: URL, version: String, conflicts: [NSFileVersion])] = []
        var tokens: [String] = []
        for writer in writers.sorted(by: { $0.uuidString < $1.uuidString }) {
            try Task.checkCancellation()
            let path = folder.appendingPathComponent("Revisions").appendingPathComponent(writer.uuidString + ".cuecoderevision")
            if replica == nil, previousVersion == nil, manager.isUbiquitousItem(at: path) {
                // Apple also uses this request to synchronize an already-local item
                // with the server. A fresh open requests only this project's small heads.
                try? manager.startDownloadingUbiquitousItem(at: path)
            }
            try requireDownloaded(path)
            let stamp = try fileStamp(path)
            let version = stamp.version + "|" + (cloud[writer]?.version ?? "")
            let conflicts = replica == nil ? NSFileVersion.unresolvedConflictVersionsOfItem(at: path) ?? [] : []
            let versions = conflicts.map { $0.url.path + String(($0.modificationDate ?? .distantPast).timeIntervalSince1970.bitPattern) }
            tokens.append(writer.uuidString + version + versions.sorted().joined(separator: ","))
            heads.append((path, version, conflicts))
        }
        let token = Self.hash(Data(tokens.joined(separator: "|").utf8))
        guard token != previousVersion else { return HandoffHeadSnapshot(version: token, revisions: nil) }
        var result: [Data] = []
        for head in heads {
            try Task.checkCancellation()
            if let cached = cachedRevisions[head.url], cached.version == head.version {
                result.append(cached.data)
            } else {
                let bytes = try readCloud(head.url) { try self.encodedManifest(at: $0, projectID: projectID) }
                cachedRevisions[head.url] = (head.version, bytes)
                result.append(bytes)
            }
            for conflict in head.conflicts {
                let bytes = try encodedManifest(at: conflict.url, projectID: projectID)
                if !result.contains(bytes) { result.append(bytes) }
            }
        }
        try checkAccount(target.account)
        return HandoffHeadSnapshot(version: token, revisions: result)
    }

    func publish(revision: Data, id: UUID, projectID: UUID, media: [String],
                 localMediaDirectory: URL, deviceID: UUID? = nil, expectedAccountID: String? = nil) throws {
        try publishMetadata(revision: revision, id: id, projectID: projectID, media: media,
                            localMediaDirectory: localMediaDirectory, deviceID: deviceID, expectedAccountID: expectedAccountID)
        try resumePendingUploads(projectID: projectID, localMediaDirectory: localMediaDirectory,
                                 expectedAccountID: expectedAccountID)
    }

    /// Bind media names to verified bytes and durably queue new uploads before publishing
    /// the head. A reader can open its cues while the originating device transfers media.
    func publishMetadata(revision: Data, id: UUID, projectID: UUID, media: [String],
                         localMediaDirectory: URL, deviceID: UUID? = nil, expectedAccountID: String? = nil) throws {
        let target = try location(expectedAccountID)
        try requireLiveProject(projectID, at: target)
        let folder = projectFolder(projectID, at: target.root)
        let proposed = try JSONDecoder().decode(ProjectHandoff.self, from: revision)
        guard proposed.projectID == projectID else { throw HandoffTransportError.conflictingRevision }
        _ = try proposed.project
        for filename in Set(media + proposed.mediaFilenames).sorted() {
            try checkAccount(target.account)
            try validate(filename)
            let source = localMediaDirectory.appendingPathComponent(filename)
            if !manager.fileExists(atPath: source.path) {
                // The originating peer owns delivery of an already bound, possibly pending
                // attachment. Its arrival is independent of subsequent cue edits on this device.
                _ = try readReference(filename, in: folder)
                continue
            }
            let reference = try mediaReference(for: source, filename: filename)
            let blob = blobURL(reference, in: folder)
            if existsInCloud(referenceURL(filename, in: folder)) {
                guard try readReference(filename, in: folder) == reference else { throw HandoffTransportError.mediaConflict(filename) }
            } else {
                try installReference(reference, in: folder, account: target.account)
            }
            if !existsInCloud(blob) { try queue(reference, projectID: projectID, account: target.account) }
        }

        try checkAccount(target.account)
        let writer = deviceID ?? installationID
        let path = folder.appendingPathComponent("Revisions").appendingPathComponent(writer.uuidString + ".cuecoderevision")
        let requestDigest = Self.hash(try Self.encode(proposed))
        var savedName: String?
        var headChanged = false
        try coordinatedWrite(path) { destination in
            try self.requireLiveProject(projectID, at: target)
            var merged = proposed
            var conflicts: [NSFileVersion] = []
            var previous: Head?
            if self.existsInCloud(destination) {
                try self.requireDownloaded(destination)
                let head = try self.readHead(at: destination, projectID: projectID)
                if head.revisionID == id && head.requestDigest != requestDigest {
                    throw HandoffTransportError.conflictingRevision
                }
                previous = head
                merged = try merged.merging(head.manifest)
                if self.replica == nil {
                    conflicts = NSFileVersion.unresolvedConflictVersionsOfItem(at: destination) ?? []
                    for version in conflicts {
                        merged = try merged.merging(self.readHead(at: version.url, projectID: projectID).manifest)
                    }
                }
            }
            savedName = try merged.project.name
            if merged == previous?.manifest, conflicts.isEmpty { return }
            try self.checkAccount(target.account)
            try Self.encode(Head(revisionID: id, requestDigest: requestDigest, manifest: merged))
                .write(to: destination, options: .atomic)
            headChanged = true
            for version in conflicts { version.isResolved = true }
        }
        if headChanged { cachedRevisions.removeValue(forKey: path) }
        let titleChanged = try savedName.map { try installTitle($0, writer: writer, in: folder, account: target.account) } ?? false
        if headChanged || titleChanged {
            Task { @MainActor in
                HandoffMetadataIndex.shared.localWrite(root: target.root, account: target.account, projectID: projectID)
            }
        }
    }

    private func pendingDirectory(projectID: UUID, account: String) -> URL {
        transferDirectory.appendingPathComponent(Self.hash(Data(account.utf8)), isDirectory: true)
            .appendingPathComponent(projectID.uuidString, isDirectory: true)
    }

    private func queue(_ ref: MediaReference, projectID: UUID, account: String) throws {
        let dir = pendingDirectory(projectID: projectID, account: account)
        try manager.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent(Self.hash(Data(ref.filename.utf8)) + ".json")
        if manager.fileExists(atPath: path.path) {
            guard try JSONDecoder().decode(MediaReference.self, from: Data(contentsOf: path)) == ref else {
                throw HandoffTransportError.mediaConflict(ref.filename)
            }
        } else {
            try Self.encode(ref).write(to: path, options: .atomic)
        }
    }

    func hasPendingUploads(projectID: UUID, expectedAccountID: String? = nil) throws -> Bool {
        let target = try location(expectedAccountID)
        try requireLiveProject(projectID, at: target)
        return try diskEntries(pendingDirectory(projectID: projectID, account: target.account)).contains { $0.pathExtension == "json" }
    }

    /// Also run when the local and remote heads already match: installing media is
    /// a separately durable operation. Never delete or relocate the user's local original.
    func resumePendingUploads(projectID: UUID, localMediaDirectory: URL, prioritizing filenames: [String] = [],
                              expectedAccountID: String? = nil) throws {
        let target = try location(expectedAccountID)
        try requireLiveProject(projectID, at: target)
        let folder = projectFolder(projectID, at: target.root)
        var firstError: Error?
        let preferred = Set(filenames.map { Self.hash(Data($0.utf8)) + ".json" })
        let jobs = try diskEntries(pendingDirectory(projectID: projectID, account: target.account))
            .filter { $0.pathExtension == "json" }.sorted { a, b in
                let first = preferred.contains(a.lastPathComponent), second = preferred.contains(b.lastPathComponent)
                return first != second ? first : a.lastPathComponent < b.lastPathComponent
            }
        for job in jobs {
            try requireLiveProject(projectID, at: target)
            do {
                guard manager.fileExists(atPath: job.path) else { continue }
                let ref = try JSONDecoder().decode(MediaReference.self, from: Data(contentsOf: job))
                try validate(ref.filename)
                guard try readReference(ref.filename, in: folder) == ref else { throw HandoffTransportError.mediaConflict(ref.filename) }
                let blob = blobURL(ref, in: folder)
                if !existsInCloud(blob) {
                    let source = localMediaDirectory.appendingPathComponent(ref.filename)
                    guard try mediaReference(for: source, filename: ref.filename) == ref else {
                        throw HandoffTransportError.mediaConflict(ref.filename)
                    }
                    try coordinatedWrite(blob) { destination in
                        guard !self.existsInCloud(destination) else { return }
                        try self.stageCopy(source, to: destination, reference: ref, projectID: projectID, location: target)
                    }
                    Task { @MainActor in
                        HandoffMetadataIndex.shared.localWrite(root: target.root, account: target.account, projectID: projectID)
                    }
                }
                try checkAccount(target.account)
                do { try manager.removeItem(at: job) }
                catch where !manager.fileExists(atPath: job.path) { /* Another worker acknowledged the same blob. */ }
            } catch is CancellationError { throw CancellationError() }
            catch HandoffTransportError.accountChanged { throw HandoffTransportError.accountChanged }
            catch { if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
    }

    /// The optional display name lives in a zero-byte, filename-encoded metadata
    /// marker. A new device can list titles without pulling manifests or media.
    private func installTitle(_ title: String, writer: UUID, in folder: URL, account: String) throws -> Bool {
        let directory = folder.appendingPathComponent("Catalog").appendingPathComponent(writer.uuidString, isDirectory: true)
        let marker = directory.appendingPathComponent(HandoffMetadataRecord.titleFile(for: title))
        if publishedTitles[directory] == marker.lastPathComponent, existsInCloud(marker) { return false }
        var changed = false
        if !existsInCloud(marker) {
            try coordinatedWrite(marker) { path in
                guard !self.existsInCloud(path) else { return }
                try self.checkAccount(account)
                try Data().write(to: path, options: .atomic)
                changed = true
            }
        }
        // Only replace this writer's decorative markers, after the current marker exists.
        for entry in try diskEntries(directory) where entry.lastPathComponent != marker.lastPathComponent
            && entry.lastPathComponent.hasPrefix("title-") && entry.pathExtension == HandoffMetadataRecord.titleExtension {
            try checkAccount(account)
            try coordinatedWrite(entry, options: .forDeleting) { path in
                if self.manager.fileExists(atPath: path.path) { try self.manager.removeItem(at: path) }
            }
            changed = true
        }
        publishedTitles[directory] = marker.lastPathComponent
        return changed
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private func readHead(at url: URL, projectID: UUID) throws -> Head {
        let head = try JSONDecoder().decode(Head.self, from: Data(contentsOf: url))
        guard head.manifest.projectID == projectID else { throw HandoffTransportError.conflictingRevision }
        _ = try head.manifest.project
        return head
    }

    private func encodedManifest(at url: URL, projectID: UUID) throws -> Data {
        try Self.encode(readHead(at: url, projectID: projectID).manifest)
    }

    /// Original local media are immutable. A partial download never appears at their paths.
    func prepareMedia(_ filenames: [String], projectID: UUID, in localMediaDirectory: URL,
                      expectedAccountID: String? = nil) throws {
        let target = try location(expectedAccountID)
        try requireLiveProject(projectID, at: target)
        let folder = projectFolder(projectID, at: target.root)
        try manager.createDirectory(at: localMediaDirectory, withIntermediateDirectories: true)
        for filename in Set(filenames).sorted() {
            try requireLiveProject(projectID, at: target)
            try validate(filename)
            let ref = try readReference(filename, in: folder)
            let destination = localMediaDirectory.appendingPathComponent(filename)
            if manager.fileExists(atPath: destination.path) {
                guard try mediaReference(for: destination, filename: filename) == ref else {
                    throw HandoffTransportError.mediaConflict(filename)
                }
                continue
            }
            let blob = blobURL(ref, in: folder)
            guard existsInCloud(blob) else {
                if replica == nil { watchDownload(blob) }
                throw HandoffTransportError.downloadPending(filename)
            }
            try readCloud(blob) { source in
                try self.stageCopy(source, to: destination, reference: ref, projectID: projectID, location: target)
            }
        }
        try checkAccount(target.account)
    }

    /// A coordinated write may complete offline. Confirm the provider has uploaded
    /// every published attachment as well as the project heads before reporting sync.
    func uploadsPending(projectID: UUID, media: [String], expectedAccountID: String? = nil) throws -> Bool {
        let target = try location(expectedAccountID)
        if try hasPendingUploads(projectID: projectID, expectedAccountID: target.account) { return true }
        let folder = projectFolder(projectID, at: target.root)
        var paths = Set(try diskRevisions(in: folder))
        for filename in Set(media) {
            try validate(filename)
            let reference = try readReference(filename, in: folder)
            if !existsInCloud(blobURL(reference, in: folder)) { return true }
            paths.insert(referenceURL(filename, in: folder))
            paths.insert(blobURL(reference, in: folder))
        }
        if replica != nil { return false }
        for path in paths {
            try Task.checkCancellation()
            // Apple performs its own coordinated read for these status properties.
            let values = try path.resourceValues(forKeys: [.ubiquitousItemIsUploadedKey, .ubiquitousItemUploadingErrorKey])
            if let error = values.ubiquitousItemUploadingError { throw error }
            if values.ubiquitousItemIsUploaded != true { return true }
        }
        try checkAccount(target.account)
        return paths.isEmpty
    }

    private func validate(_ filename: String) throws {
        guard !filename.isEmpty, !filename.hasPrefix("."), filename.utf8.count <= 255,
              filename.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:%").union(.controlCharacters)) == nil,
              filename.trimmingCharacters(in: .whitespacesAndNewlines) == filename else {
            throw HandoffTransportError.invalidMediaName
        }
    }

    private func referenceURL(_ filename: String, in folder: URL) -> URL {
        folder.appendingPathComponent("MediaIndex").appendingPathComponent(Self.hash(Data(filename.utf8)) + ".json")
    }

    private func blobURL(_ reference: MediaReference, in folder: URL) -> URL {
        folder.appendingPathComponent("Media").appendingPathComponent(reference.sha256 + ".blob")
    }

    private func readReference(_ filename: String, in folder: URL) throws -> MediaReference {
        let url = referenceURL(filename, in: folder)
        try requireDownloaded(url)
        let stamp = try fileStamp(url)
        let reference: MediaReference
        if let cached = cachedReferences[url], cached.stamp == stamp {
            reference = cached.reference
        } else {
            reference = try readCloud(url) { try JSONDecoder().decode(MediaReference.self, from: Data(contentsOf: $0)) }
        }
        guard reference.filename == filename, reference.size >= 0, reference.sha256.count == 64,
              reference.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw HandoffTransportError.corruptAttachment
        }
        if replica == nil {
            for version in NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? [] {
                let other = try JSONDecoder().decode(MediaReference.self, from: Data(contentsOf: version.url))
                guard other == reference else { throw HandoffTransportError.mediaConflict(filename) }
            }
        }
        cachedReferences[url] = (stamp, reference)
        return reference
    }

    private func installReference(_ reference: MediaReference, in folder: URL, account: String) throws {
        let url = referenceURL(reference.filename, in: folder)
        try coordinatedWrite(url) { destination in
            if self.existsInCloud(destination) {
                try self.requireDownloaded(destination)
                let existing = try JSONDecoder().decode(MediaReference.self, from: Data(contentsOf: destination))
                guard existing == reference else { throw HandoffTransportError.mediaConflict(reference.filename) }
            } else {
                try self.checkAccount(account)
                try JSONEncoder().encode(reference).write(to: destination, options: .atomic)
            }
        }
    }

    private func fileStamp(_ url: URL) throws -> FileStamp {
        var value = stat()
        let status = url.withUnsafeFileSystemRepresentation { path in path.map { lstat($0, &value) } ?? -1 }
        guard status == 0, value.st_mode & S_IFMT == S_IFREG, value.st_size >= 0 else {
            throw HandoffTransportError.mediaMissing(url.lastPathComponent)
        }
        return FileStamp(size: Int(value.st_size), modifiedSeconds: value.st_mtimespec.tv_sec,
            modifiedNanos: value.st_mtimespec.tv_nsec, changedSeconds: value.st_ctimespec.tv_sec,
            changedNanos: value.st_ctimespec.tv_nsec, device: value.st_dev, identifier: value.st_ino)
    }

    private static func hash(_ data: Data) -> String { hex(SHA256.hash(data: data)) }
    private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    private func mediaReference(for source: URL, filename: String) throws -> MediaReference {
        let stamp = try fileStamp(source)
        if let cached = cachedDigests[source], cached.stamp == stamp {
            return MediaReference(filename: filename, sha256: cached.digest, size: stamp.size)
        }
        let cacheFile = fingerprintURL(source)
        if let data = try? Data(contentsOf: cacheFile), let saved = try? JSONDecoder().decode(Fingerprint.self, from: data),
           saved.stamp == stamp, saved.digest.count == 64, saved.digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) {
            cachedDigests[source] = (stamp, saved.digest)
            return MediaReference(filename: filename, sha256: saved.digest, size: stamp.size)
        }
        let measured = try stream(source, into: nil)
        diskFingerprintCount += 1
        guard measured.count == stamp.size, try fileStamp(source) == stamp else { throw HandoffTransportError.corruptAttachment }
        let digest = measured.digest
        remember(digest, for: source, stamp: stamp)
        return MediaReference(filename: filename, sha256: digest, size: stamp.size)
    }

    private func fingerprintURL(_ file: URL) -> URL {
        fingerprintDirectory.appendingPathComponent(Self.hash(Data(file.standardizedFileURL.path.utf8)) + ".json")
    }

    private func remember(_ digest: String, for file: URL, stamp: FileStamp) {
        cachedDigests[file] = (stamp, digest)
        // A cache miss always falls back to a full digest. Caches may be evicted at any time.
        if let record = try? JSONEncoder().encode(Fingerprint(stamp: stamp, digest: digest)) {
            try? manager.createDirectory(at: fingerprintDirectory, withIntermediateDirectories: true)
            try? record.write(to: fingerprintURL(file), options: .atomic)
        }
    }

    private func stream(_ source: URL, into output: FileHandle?) throws -> (digest: String, count: Int) {
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        var hash = SHA256()
        var total = 0
        while true {
            try Task.checkCancellation()
            guard let chunk = try reader.read(upToCount: 1_048_576), !chunk.isEmpty else { break }
            hash.update(data: chunk)
            try output?.write(contentsOf: chunk)
            total += chunk.count
        }
        return (Self.hex(hash.finalize()), total)
    }

    private func stageCopy(_ source: URL, to destination: URL, reference: MediaReference,
                           projectID: UUID, location: Location) throws {
        // An Apple-managed staging directory is on the destination volume, outside
        // the document namespace. A process killed mid-copy never publishes a partial blob.
        let staging = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                      appropriateFor: destination.deletingLastPathComponent(), create: true)
        defer { try? manager.removeItem(at: staging) }
        let temporary = staging.appendingPathComponent("media.transfer")
        guard manager.createFile(atPath: temporary.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let output = try FileHandle(forWritingTo: temporary)
        let measured: (digest: String, count: Int)
        do {
            measured = try stream(source, into: output)
            try output.close()
        } catch {
            try? output.close()
            throw error
        }
        guard measured.digest == reference.sha256, measured.count == reference.size else {
            throw HandoffTransportError.corruptAttachment
        }
        try requireLiveProject(projectID, at: location)
        do {
            try manager.moveItem(at: temporary, to: destination)
        } catch {
            // A foreground open and background hydration may finish the same original together.
            guard manager.fileExists(atPath: destination.path) else { throw error }
            guard try mediaReference(for: destination, filename: reference.filename) == reference else {
                throw HandoffTransportError.mediaConflict(reference.filename)
            }
        }
        if let stamp = try? fileStamp(destination) { remember(measured.digest, for: destination, stamp: stamp) }
    }

    private func existsInCloud(_ url: URL) -> Bool {
        if manager.fileExists(atPath: url.path) { return true }
        guard replica == nil else { return false }
        if manager.isUbiquitousItem(at: url) { return true }
        return manager.fileExists(atPath: url.deletingLastPathComponent()
            .appendingPathComponent("." + url.lastPathComponent + ".icloud").path)
    }

    private func requireDownloaded(_ url: URL) throws {
        if replica != nil { return }
        let values = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .ubiquitousItemDownloadingErrorKey])
        if let error = values?.ubiquitousItemDownloadingError { throw error }
        if let status = values?.ubiquitousItemDownloadingStatus, status != .current {
            try manager.startDownloadingUbiquitousItem(at: url)
            watchDownload(url)
            throw HandoffTransportError.downloadPending(url.lastPathComponent)
        }
        if !manager.fileExists(atPath: url.path) {
            try? manager.startDownloadingUbiquitousItem(at: url)
            watchDownload(url)
            throw HandoffTransportError.downloadPending(url.lastPathComponent)
        }
    }

    private func watchDownload(_ url: URL) {
        guard let root = nativeRoot, let account = lastAccount else { return }
        let components = url.standardizedFileURL.pathComponents
        guard let index = components.lastIndex(of: "Projects"), components.indices.contains(index + 1),
              let projectID = UUID(uuidString: components[index + 1]) else { return }
        Task { @MainActor in
            HandoffMetadataIndex.shared.watchDownload(url: url, projectID: projectID, root: root, account: account)
        }
    }

    private func readCloud<T>(_ url: URL, _ body: (URL) throws -> T) throws -> T {
        try requireDownloaded(url)
        if replica != nil { return try body(url) }
        var result: Result<T, Error>?
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { path in
            result = Result { try body(path) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }

    private func coordinatedWrite(_ url: URL, options: NSFileCoordinator.WritingOptions = [], _ body: (URL) throws -> Void) throws {
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if replica != nil { return try Self.replicaWriteLock.withLock { try body(url) } }
        var result: Result<Void, Error>?
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: options, error: &coordinationError) { path in
            result = Result { try body(path) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        return try result.get()
    }
}
