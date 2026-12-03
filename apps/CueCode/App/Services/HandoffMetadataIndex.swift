import Foundation

/// iOS may know about a document long before its file has been downloaded.
/// Keep a metadata query alive on the main run loop; consumers poll its results
/// while the app is active. No network/file read runs on the main actor.
@MainActor
final class HandoffMetadataIndex {
    static let shared = HandoffMetadataIndex()
    private var query: NSMetadataQuery?
    private var observer: NSObjectProtocol?
    private var key = ""
    private var ready = false
    private var generation = 0
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    func revisions(in root: URL, account: String) async throws -> [URL] {
        let identity = account + root.standardizedFileURL.path
        if identity != key || query == nil { try start(identity: identity) }
        if !ready {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let id = UUID()
                waiters[id] = continuation
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 12_000_000_000)
                    self?.waiters.removeValue(forKey: id)?.resume(throwing: HandoffTransportError.discoveryPending)
                }
            }
        }
        try Task.checkCancellation()
        guard key == identity, let query else { throw HandoffTransportError.accountChanged }
        let prefix = root.appendingPathComponent("Projects").standardizedFileURL.resolvingSymlinksInPath().path
        query.disableUpdates()
        defer { query.enableUpdates() }
        return (0..<query.resultCount).compactMap { index in
            guard let item = query.result(at: index) as? NSMetadataItem,
                  let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL,
                  url.pathExtension == "cuecoderevision",
                  UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil else { return nil }
            let revisions = url.deletingLastPathComponent()
            let project = revisions.deletingLastPathComponent()
            guard revisions.lastPathComponent == "Revisions", UUID(uuidString: project.lastPathComponent) != nil,
                  project.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path == prefix else { return nil }
            return url
        }
    }

    private func start(identity: String) throws {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        query?.stop()
        finish(.failure(HandoffTransportError.accountChanged))
        key = identity
        ready = false
        let latest = NSMetadataQuery()
        latest.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        latest.predicate = NSPredicate(format: "%K LIKE %@", NSMetadataItemFSNameKey, "*.cuecoderevision")
        generation += 1
        let run = generation
        observer = NotificationCenter.default.addObserver(forName: .NSMetadataQueryDidFinishGathering,
                                                          object: latest, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == run else { return }
                self.ready = true
                self.finish(.success(()))
            }
        }
        query = latest
        guard latest.start() else {
            query = nil
            throw HandoffTransportError.discoveryPending
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        let pending = waiters
        waiters.removeAll()
        for continuation in pending.values { continuation.resume(with: result) }
    }
}
