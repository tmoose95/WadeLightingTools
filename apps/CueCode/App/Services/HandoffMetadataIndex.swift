import Foundation

struct HandoffMetadataRecord: Equatable, Sendable {
    let url: URL
    let projectID: UUID
    let writerID: UUID
    let title: String?
    let modifiedAt: Date
    let size: Int64
    let downloading: String
    let uploaded: Bool?
    let conflicted: Bool

    var version: String { "\(modifiedAt.timeIntervalSince1970.bitPattern)-\(size)-\(conflicted)" }

    static let titleExtension = "cuecodetitle"

    static func titleFile(for name: String) -> String {
        var bytes = Data(name.utf8.prefix(120))
        while String(data: bytes, encoding: .utf8) == nil { bytes.removeLast() }
        if name.utf8.count > bytes.count { bytes.append(contentsOf: "…".utf8) }
        let token = bytes.base64EncodedString().replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "=", with: "")
        return "title-" + token + "." + titleExtension
    }

    static func parse(url: URL, projects: URL, modified: Date, size: Int64 = 0, downloading: String = "",
                      uploaded: Bool? = nil, conflicted: Bool = false) -> Self? {
        let file = url.deletingPathExtension().lastPathComponent
        let parent = url.deletingLastPathComponent()
        let project: URL
        let writer: UUID
        let name: String?
        switch url.pathExtension {
        case "cuecoderevision":
            guard parent.lastPathComponent == "Revisions", let id = UUID(uuidString: file) else { return nil }
            project = parent.deletingLastPathComponent()
            writer = id
            name = nil
        case titleExtension:
            guard file.hasPrefix("title-"), let id = UUID(uuidString: parent.lastPathComponent),
                  parent.deletingLastPathComponent().lastPathComponent == "Catalog" else { return nil }
            let encoded = file.dropFirst(6).replacingOccurrences(of: "_", with: "/").replacingOccurrences(of: "-", with: "+")
            let padding = String(repeating: "=", count: (4 - encoded.count % 4) % 4)
            guard let bytes = Data(base64Encoded: encoded + padding),
                  let title = String(data: bytes, encoding: .utf8) else { return nil }
            project = parent.deletingLastPathComponent().deletingLastPathComponent()
            writer = id
            name = title
        default: return nil
        }
        // FileProvider and Foundation can return the same Apple container with /private/var
        // or /var. Normalizing those aliases avoids filesystem probes on the main run loop.
        func identity(_ url: URL) -> String {
            let path = url.standardizedFileURL.path
            return path.hasPrefix("/private/var/") ? String(path.dropFirst(8)) : path
        }
        guard identity(project.deletingLastPathComponent()) == identity(projects),
              let projectID = UUID(uuidString: project.lastPathComponent) else { return nil }
        return Self(url: url, projectID: projectID, writerID: writer, title: name, modifiedAt: modified,
                    size: size, downloading: downloading, uploaded: uploaded, conflicted: conflicted)
    }
}

/// Spotlight discovers cloud-only documents. Its live changes wake the sync coordinator
/// without downloading project data. All file reads and transfers run off the main actor.
@MainActor
final class HandoffMetadataIndex {
    static let shared = HandoffMetadataIndex()
    private var query: NSMetadataQuery?
    private var observers: [NSObjectProtocol] = []
    private var key = ""
    private var projects: URL?
    private var ready = false
    private var generation = 0
    private var records: [URL: HandoffMetadataRecord] = [:]
    private var byProject: [UUID: Set<URL>] = [:]
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var streams: [String: [UUID: AsyncStream<Set<UUID>>.Continuation]] = [:]
    private struct DownloadWatch {
        let query: NSMetadataQuery
        let observers: [NSObjectProtocol]
        let timeout: Task<Void, Never>
        var announcedPresence = false
    }
    private var downloads: [URL: DownloadWatch] = [:]

    struct Snapshot: Sendable {
        let records: [HandoffMetadataRecord]
        let gathered: Bool
    }

    func snapshot(in root: URL, account: String, waitForInitial: Bool, projectID: UUID? = nil) async throws -> Snapshot {
        let identity = account + root.standardizedFileURL.path
        if identity != key || query == nil { try start(identity: identity, root: root) }
        if waitForInitial && !ready {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                    waiters[id] = continuation
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(12))
                        self?.waiters.removeValue(forKey: id)?.resume(throwing: HandoffTransportError.discoveryPending)
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.waiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
            }
        }
        try Task.checkCancellation()
        guard key == identity else { throw HandoffTransportError.accountChanged }
        let selected = projectID.map { (byProject[$0] ?? []).compactMap { records[$0] } }
        return Snapshot(records: selected ?? Array(records.values), gathered: ready)
    }

    func changes(in root: URL, account: String, native: Bool) throws -> AsyncStream<Set<UUID>> {
        let identity = account + root.standardizedFileURL.path
        if native, identity != key || query == nil { try start(identity: identity, root: root) }
        let id = UUID()
        let (stream, continuation) = AsyncStream<Set<UUID>>.makeStream(bufferingPolicy: .bufferingNewest(8))
        streams[identity, default: [:]][id] = continuation
        continuation.yield([])
        continuation.onTermination = { @Sendable [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.streams[identity]?[id] = nil
                if self.streams[identity]?.isEmpty == true {
                    self.streams[identity] = nil
                    if native, self.key == identity, self.waiters.isEmpty { self.stopQuery() }
                }
            }
        }
        return stream
    }

    func localWrite(root: URL, account: String, projectID: UUID) {
        emit([projectID], to: account + root.standardizedFileURL.path)
    }

    /// Watch only an item that a caller actually requested. A current-song file
    /// becoming local wakes playback preparation without indexing an entire media library.
    func watchDownload(url: URL, projectID: UUID, root: URL, account: String) {
        let identity = account + root.standardizedFileURL.path
        guard identity == key, downloads[url] == nil, downloads.count < 8 else { return }
        let itemQuery = NSMetadataQuery()
        itemQuery.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        itemQuery.predicate = NSPredicate(format: "%K == %@", NSMetadataItemFSNameKey, url.lastPathComponent)
        itemQuery.notificationBatchingInterval = 0.25
        let center = NotificationCenter.default
        let listeners = [Notification.Name.NSMetadataQueryDidFinishGathering, .NSMetadataQueryDidUpdate].map { event in
            center.addObserver(forName: event, object: itemQuery, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let query = self.downloads[url]?.query else { return }
                    let expected = url.pathComponents.suffix(5)
                    for index in 0..<query.resultCount {
                        guard let item = query.result(at: index) as? NSMetadataItem,
                              let found = item.value(forAttribute: NSMetadataItemURLKey) as? URL,
                              found.pathComponents.suffix(5).elementsEqual(expected) else { continue }
                        let status = item.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String
                        if status == NSMetadataUbiquitousItemDownloadingStatusCurrent ||
                            item.value(forAttribute: NSMetadataUbiquitousItemDownloadingErrorKey) != nil {
                            self.stopDownload(url)
                            self.emit([projectID], to: identity)
                            break
                        }
                        // A head can arrive before its originating device has staged this
                        // blob. Its first metadata appearance allows a fresh download request.
                        if self.downloads[url]?.announcedPresence == false {
                            self.downloads[url]?.announcedPresence = true
                            self.emit([projectID], to: identity)
                        }
                    }
                }
            }
        }
        let timeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(90)) } catch { return }
            self?.stopDownload(url)
        }
        downloads[url] = DownloadWatch(query: itemQuery, observers: listeners, timeout: timeout)
        if !itemQuery.start() { stopDownload(url) }
    }

    private func stopDownload(_ url: URL) {
        guard let watch = downloads.removeValue(forKey: url) else { return }
        watch.timeout.cancel()
        watch.observers.forEach(NotificationCenter.default.removeObserver)
        watch.query.stop()
    }

    private func emit(_ changed: Set<UUID>, to identity: String) {
        for stream in streams[identity]?.values ?? [:].values {
            if case .dropped = stream.yield(changed) { stream.yield([]) } // a full refresh covers dropped IDs
        }
    }

    private func start(identity: String, root: URL) throws {
        stopQuery()
        key = identity
        projects = root.appendingPathComponent("Projects", isDirectory: true)
        let latest = NSMetadataQuery()
        latest.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        latest.predicate = NSPredicate(format: "%K LIKE %@ OR %K LIKE %@", NSMetadataItemFSNameKey, "*.cuecoderevision",
                                       NSMetadataItemFSNameKey, "*." + HandoffMetadataRecord.titleExtension)
        latest.notificationBatchingInterval = 0.35
        let run = generation
        let center = NotificationCenter.default
        for notification in [Notification.Name.NSMetadataQueryDidFinishGathering, .NSMetadataQueryDidUpdate] {
            observers.append(center.addObserver(forName: notification, object: latest, queue: .main) { [weak self] note in
                // Observers run on the Cocoa main queue. Consume query items here, before
                // Spotlight can change an item's attributes; only sendable records escape.
                MainActor.assumeIsolated {
                    guard let self, self.generation == run else { return }
                    self.receive(note)
                }
            })
        }
        observers.append(center.addObserver(forName: .NSUbiquityIdentityDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.generation == run else { return }
                self.emit([], to: identity)
                self.stopQuery()
            }
        })
        query = latest
        guard latest.start() else { stopQuery(); throw HandoffTransportError.discoveryPending }
    }

    private func stopQuery() {
        generation += 1
        for url in Array(downloads.keys) { stopDownload(url) }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        query?.stop()
        query = nil
        ready = false
        records.removeAll()
        byProject.removeAll()
        finish(.failure(HandoffTransportError.accountChanged))
    }

    private func record(_ item: NSMetadataItem) -> HandoffMetadataRecord? {
        guard let projects, let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL else { return nil }
        return HandoffMetadataRecord.parse(url: url, projects: projects,
            modified: item.value(forAttribute: NSMetadataItemFSContentChangeDateKey) as? Date ?? .distantPast,
            size: (item.value(forAttribute: NSMetadataItemFSSizeKey) as? NSNumber)?.int64Value ?? 0,
            downloading: item.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String ?? "",
            uploaded: item.value(forAttribute: NSMetadataUbiquitousItemIsUploadedKey) as? Bool,
            conflicted: item.value(forAttribute: NSMetadataUbiquitousItemHasUnresolvedConflictsKey) as? Bool ?? false)
    }

    private func receive(_ note: Notification) {
        guard let query else { return }
        let initial = note.name == .NSMetadataQueryDidFinishGathering
        query.disableUpdates()
        defer { query.enableUpdates() }
        var changed = Set<UUID>()
        let info = note.userInfo ?? [:]
        if initial || [NSMetadataQueryUpdateAddedItemsKey, NSMetadataQueryUpdateChangedItemsKey, NSMetadataQueryUpdateRemovedItemsKey]
            .allSatisfy({ info[$0] == nil }) {
            let previous = records
            records.removeAll(keepingCapacity: true)
            byProject.removeAll(keepingCapacity: true)
            for index in 0..<query.resultCount {
                guard let item = query.result(at: index) as? NSMetadataItem, let value = record(item) else { continue }
                records[value.url] = value
                byProject[value.projectID, default: []].insert(value.url)
                if previous[value.url] != value { changed.insert(value.projectID) }
            }
            for (url, old) in previous where records[url] == nil { changed.insert(old.projectID) }
        } else {
            for item in info[NSMetadataQueryUpdateRemovedItemsKey] as? [NSMetadataItem] ?? [] {
                if let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL,
                   let old = records.removeValue(forKey: url) {
                    byProject[old.projectID]?.remove(url)
                    changed.insert(old.projectID)
                }
            }
            for kind in [NSMetadataQueryUpdateAddedItemsKey, NSMetadataQueryUpdateChangedItemsKey] {
                for item in info[kind] as? [NSMetadataItem] ?? [] {
                    guard let value = record(item), records[value.url] != value else { continue }
                    records[value.url] = value
                    byProject[value.projectID, default: []].insert(value.url)
                    changed.insert(value.projectID)
                }
            }
        }
        if initial {
            ready = true
            finish(.success(()))
        }
        if initial || !changed.isEmpty { emit(changed, to: key) }
    }

    private func finish(_ result: Result<Void, Error>) {
        let pending = waiters
        waiters.removeAll()
        for continuation in pending.values { continuation.resume(with: result) }
    }
}
