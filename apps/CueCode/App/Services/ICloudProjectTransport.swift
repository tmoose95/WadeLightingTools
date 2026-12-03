import CryptoKit
import Foundation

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

/// Transfers mergeable per-device project heads and immutable, content-addressed media. The local project
/// remains authoritative until the caller has validated, hydrated and committed a revision.
actor ICloudProjectTransport {
    private let replica: URL?
    private let manager = FileManager.default
    private let containerID = "iCloud.com.wadelightingtools.CueCode"
    private static let replicaWriteLock = NSLock()
    private let defaults: UserDefaults
    private var lastAccount: String?
    private var cachedRevisions: [URL: (stamp: FileStamp, data: Data)] = [:]
    private var cachedDigests: [URL: (stamp: FileStamp, digest: String)] = [:]
    private var cachedReferences: [URL: (stamp: FileStamp, reference: MediaReference)] = [:]
    private let installationID: UUID

    init(localReplica: URL? = nil, defaults: UserDefaults = .standard) {
        replica = localReplica
        self.defaults = defaults
        if localReplica != nil { installationID = UUID() }
        else if let saved = defaults.string(forKey: "CueCodeHandoffInstallationID"), let id = UUID(uuidString: saved) {
            installationID = id
        } else {
            installationID = UUID()
            defaults.set(installationID.uuidString, forKey: "CueCodeHandoffInstallationID")
        }
    }

    private struct FileStamp: Equatable {
        let size: Int
        let modified: Date
        let identifier: UInt64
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
        let key = "CueCodeHandoffUbiquityIdentity"
        if let stored = defaults.dictionary(forKey: key),
           let data = stored["token"] as? Data, let id = stored["id"] as? String,
           let previous = try? Self.unarchiveToken(data),
           token.isEqual(previous) { return id }
        let data = try NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: false)
        let id = UUID().uuidString
        defaults.set(["token": data, "id": id], forKey: key)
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
            cachedRevisions.removeAll()
            cachedDigests.removeAll()
            cachedReferences.removeAll()
            lastAccount = account
        }
        if let replica { return Location(root: replica, account: account) }
        guard let container = manager.url(forUbiquityContainerIdentifier: containerID) else {
            throw HandoffTransportError.unavailable
        }
        return Location(root: container.appendingPathComponent("Documents/CueCode", isDirectory: true), account: account)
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

    private func remoteRevisions(_ location: Location) async throws -> [URL] {
        if replica != nil { return [] }
        let result = try await HandoffMetadataIndex.shared.revisions(in: location.root, account: location.account)
        try checkAccount(location.account)
        return result
    }

    func projectIDs(expectedAccountID: String? = nil) async throws -> [UUID] {
        let target = try location(expectedAccountID)
        let remote = try await remoteRevisions(target)
        var ids = Set(remote.compactMap { UUID(uuidString: $0.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent) })
        for folder in try diskEntries(target.root.appendingPathComponent("Projects")) {
            if let id = UUID(uuidString: folder.lastPathComponent), try !diskRevisions(in: folder).isEmpty {
                ids.insert(id)
            }
        }
        return ids.sorted { $0.uuidString < $1.uuidString }
    }

    func readRevisions(projectID: UUID, expectedAccountID: String? = nil) async throws -> [Data] {
        let target = try location(expectedAccountID)
        let folder = projectFolder(projectID, at: target.root)
        let remote = try await remoteRevisions(target)
        let paths = Set(try diskRevisions(in: folder) + remote.filter {
            $0.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == projectID.uuidString
        })
        var result: [Data] = []
        for path in paths.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            try Task.checkCancellation()
            try requireDownloaded(path)
            let stamp = try fileStamp(path)
            if let cached = cachedRevisions[path], cached.stamp == stamp {
                result.append(cached.data)
            } else {
                let bytes = try readCloud(path) { try self.encodedManifest(at: $0, projectID: projectID) }
                cachedRevisions[path] = (stamp, bytes)
                result.append(bytes)
            }
            // Offline writers sharing a restored installation ID may still produce a provider conflict.
            if replica == nil {
                for version in NSFileVersion.unresolvedConflictVersionsOfItem(at: path) ?? [] {
                    let bytes = try encodedManifest(at: version.url, projectID: projectID)
                    if !result.contains(bytes) { result.append(bytes) }
                }
            }
        }
        try checkAccount(target.account)
        return result
    }

    func publish(revision: Data, id: UUID, projectID: UUID, media: [String],
                 localMediaDirectory: URL, deviceID: UUID? = nil, expectedAccountID: String? = nil) throws {
        let target = try location(expectedAccountID)
        let folder = projectFolder(projectID, at: target.root)
        let proposed = try JSONDecoder().decode(ProjectHandoff.self, from: revision)
        guard proposed.projectID == projectID else { throw HandoffTransportError.conflictingRevision }
        _ = try proposed.project
        for filename in Set(media + proposed.mediaFilenames).sorted() {
            try checkAccount(target.account)
            try validate(filename)
            let source = localMediaDirectory.appendingPathComponent(filename)
            if !manager.fileExists(atPath: source.path) {
                // A merged tombstone or concurrent alternative may reference media only a peer owns.
                let ref = try readReference(filename, in: folder)
                guard existsInCloud(blobURL(ref, in: folder)) else { throw HandoffTransportError.mediaMissing(filename) }
                continue
            }
            let reference = try mediaReference(for: source, filename: filename)
            let blob = blobURL(reference, in: folder)
            try coordinatedWrite(blob) { destination in
                if self.existsInCloud(destination) { return }
                try self.stageCopy(source, to: destination, reference: reference, account: target.account)
            }
            try installReference(reference, in: folder, account: target.account)
        }

        try checkAccount(target.account)
        let path = folder.appendingPathComponent("Revisions")
            .appendingPathComponent((deviceID ?? installationID).uuidString + ".cuecoderevision")
        let requestDigest = Self.hash(try Self.encode(proposed))
        try coordinatedWrite(path) { destination in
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
            if merged == previous?.manifest, conflicts.isEmpty { return }
            try self.checkAccount(target.account)
            try Self.encode(Head(revisionID: id, requestDigest: requestDigest, manifest: merged))
                .write(to: destination, options: .atomic)
            for version in conflicts { version.isResolved = true }
        }
        cachedRevisions.removeValue(forKey: path)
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
        let folder = projectFolder(projectID, at: target.root)
        try manager.createDirectory(at: localMediaDirectory, withIntermediateDirectories: true)
        for filename in Set(filenames).sorted() {
            try checkAccount(target.account)
            try validate(filename)
            let ref = try readReference(filename, in: folder)
            let destination = localMediaDirectory.appendingPathComponent(filename)
            if manager.fileExists(atPath: destination.path) {
                guard try mediaReference(for: destination, filename: filename) == ref else {
                    throw HandoffTransportError.mediaConflict(filename)
                }
                continue
            }
            try readCloud(blobURL(ref, in: folder)) { source in
                try self.stageCopy(source, to: destination, reference: ref, account: target.account)
            }
        }
        try checkAccount(target.account)
    }

    /// A coordinated write may complete offline. Confirm the provider has uploaded
    /// every published attachment as well as the project heads before reporting sync.
    func uploadsPending(projectID: UUID, media: [String], expectedAccountID: String? = nil) throws -> Bool {
        let target = try location(expectedAccountID)
        if replica != nil { return false }
        let folder = projectFolder(projectID, at: target.root)
        var paths = Set(try diskRevisions(in: folder))
        for filename in Set(media) {
            try validate(filename)
            let reference = try readReference(filename, in: folder)
            paths.insert(referenceURL(filename, in: folder))
            paths.insert(blobURL(reference, in: folder))
        }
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
        let attributes = try manager.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue, let modified = attributes[.modificationDate] as? Date else {
            throw HandoffTransportError.mediaMissing(url.lastPathComponent)
        }
        return FileStamp(size: size, modified: modified, identifier: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)
    }

    private static func hash(_ data: Data) -> String { hex(SHA256.hash(data: data)) }
    private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    private func mediaReference(for source: URL, filename: String) throws -> MediaReference {
        let stamp = try fileStamp(source)
        if let cached = cachedDigests[source], cached.stamp == stamp {
            return MediaReference(filename: filename, sha256: cached.digest, size: stamp.size)
        }
        let digest = try stream(source, into: nil).digest
        cachedDigests[source] = (stamp, digest)
        return MediaReference(filename: filename, sha256: digest, size: stamp.size)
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

    private func stageCopy(_ source: URL, to destination: URL, reference: MediaReference, account: String) throws {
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
        try checkAccount(account)
        try manager.moveItem(at: temporary, to: destination)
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
            throw HandoffTransportError.downloadPending(url.lastPathComponent)
        }
        if !manager.fileExists(atPath: url.path) {
            try? manager.startDownloadingUbiquitousItem(at: url)
            throw HandoffTransportError.downloadPending(url.lastPathComponent)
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

    private func coordinatedWrite(_ url: URL, _ body: (URL) throws -> Void) throws {
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if replica != nil { return try Self.replicaWriteLock.withLock { try body(url) } }
        var result: Result<Void, Error>?
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &coordinationError) { path in
            result = Result { try body(path) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        return try result.get()
    }
}
