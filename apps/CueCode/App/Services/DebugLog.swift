import CryptoKit
import Foundation

struct DebugEvent: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let sessionID: UUID
    let sequence: Int
    let timestamp: Date
    let category: String
    let action: String
    let details: [String: String]

    init(id: UUID = UUID(), sessionID: UUID, sequence: Int, timestamp: Date = Date(),
         category: String, action: String, details: [String: String] = [:]) {
        self.id = id
        self.sessionID = sessionID
        self.sequence = sequence
        self.timestamp = timestamp
        self.category = category
        self.action = action
        self.details = details
    }
}

extension Notification.Name {
    static let cueCodeDebugLogError = Notification.Name("CueCodeDebugLogError")
}

/// The queue owns all mutable state. Callers provide diagnostic metadata only.
/// Audio samples, media bytes, credentials and security bookmarks do not belong in events.
final class DebugLog: @unchecked Sendable {
    typealias Exporter = @MainActor @Sendable () async throws -> Void
    static let shared = DebugLog()

    let sessionID = UUID()
    private let queue = DispatchQueue(label: "com.wadelightingtools.CueCode.debug-log", qos: .utility)
    private let directory: URL
    private let segmentLimit: Int
    private let exportInterval: TimeInterval
    private let launchDate = Date()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private var sequence = 0
    private var pending: [DebugEvent] = []
    private var currentSegment = Data()
    private var segmentNumber = 0
    private var storageRetry: DispatchWorkItem?

    private var exporter: Exporter?
    private var destinationGeneration = 0
    private var revision = 0
    private var exportedRevision = 0
    private var exporting = false
    private var scheduled: DispatchWorkItem?
    private var flushWaiters: [(revision: Int, continuation: CheckedContinuation<Void, Error>)] = []
    private var lastNotifiedError: String?

    init(directory: URL? = nil, segmentLimit: Int = 65_536, exportInterval: TimeInterval = 3) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CueCode/Diagnostics", isDirectory: true)
        self.segmentLimit = max(1, segmentLimit)
        self.exportInterval = max(0, exportInterval)
        encoder.outputFormatting = [.sortedKeys]
        // Preserve sub-second timing. Report exporters can choose their own date representation.
        encoder.dateEncodingStrategy = .millisecondsSince1970
        decoder.dateDecodingStrategy = .millisecondsSince1970
    }

    /// Enqueue from application control paths. The caller never waits on file I/O.
    func record(_ category: String, _ action: String, details: [String: String] = [:]) {
        let timestamp = Date()
        queue.async {
            self.sequence += 1
            let event = DebugEvent(sessionID: self.sessionID, sequence: self.sequence, timestamp: timestamp,
                                   category: category, action: action, details: Self.metadata(details))
            self.pending.append(event)
            self.revision += 1
            do {
                try self.persistPending()
            } catch {
                self.notify(error)
            }
            self.scheduleExport(after: self.exportInterval)
        }
    }

    private static func metadata(_ details: [String: String]) -> [String: String] {
        let privateFields = ["password", "authorization", "credential", "accesstoken", "refreshtoken",
                             "apikey", "privatekey", "bookmarkdata", "securityscopedbookmark",
                             "mediabytes", "audiobytes", "audiosamples", "pcmsamples"]
        return details.reduce(into: [:]) { output, item in
            let name = item.key.lowercased().filter { $0.isLetter || $0.isNumber }
            output[item.key] = privateFields.contains(where: name.contains) ? "[redacted]" : item.value
        }
    }

    func events() async throws -> [DebugEvent] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    try self.persistPending()
                    continuation.resume(returning: try self.readHistory())
                } catch {
                    self.notify(error)
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Install after the user links a destination (including on relaunch). The exporter can
    /// await events() for a snapshot. It must not call flush() or log its own report writes.
    func setAutomaticExport(_ exporter: Exporter?) {
        queue.async {
            self.scheduled?.cancel()
            self.scheduled = nil
            self.destinationGeneration += 1
            self.exporter = exporter
            if exporter == nil {
                self.finishWaiters(upTo: self.revision, result: .failure(CancellationError()))
            } else {
                self.revision += 1
                self.startExport()
            }
        }
    }

    /// Wait until the local journal and the linked export include events enqueued before this call.
    func flush() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.persistPending()
                } catch {
                    self.notify(error)
                    continuation.resume(throwing: error)
                    return
                }
                guard self.exporter != nil, self.exportedRevision < self.revision else {
                    continuation.resume()
                    return
                }
                self.flushWaiters.append((self.revision, continuation))
                self.scheduled?.cancel()
                self.scheduled = nil
                self.startExport()
            }
        }
    }

    private func persistPending() throws {
        guard !pending.isEmpty else { return }
        var committed = 0
        defer {
            pending.removeFirst(committed)
            if pending.isEmpty {
                storageRetry?.cancel()
                storageRetry = nil
            } else if storageRetry == nil {
                let retry = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.storageRetry = nil
                    do { try self.persistPending() } catch { self.notify(error) }
                }
                storageRetry = retry
                queue.asyncAfter(deadline: .now() + 15, execute: retry)
            }
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Atomically replace only the small active segment. A killed process leaves either
        // complete version on disk. Every sealed segment remains available to future exports.
        for event in pending {
            var line = try encoder.encode(event)
            line.append(0x0A)
            let rotate = !currentSegment.isEmpty && currentSegment.count + line.count > segmentLimit
            let number = rotate ? segmentNumber + 1 : segmentNumber
            var data = rotate ? Data() : currentSegment
            data.append(line)
            let name = String(format: "%020lld_%@_%08d.jsonl",
                              Int64(launchDate.timeIntervalSince1970 * 1_000_000), sessionID.uuidString, number)
            try data.write(to: directory.appendingPathComponent(name), options: .atomic)
            segmentNumber = number
            currentSegment = data
            committed += 1
        }
    }

    private func readHistory() throws -> [DebugEvent] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let segments = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "jsonl" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var history: [DebugEvent] = []
        for file in segments {
            let data = try Data(contentsOf: file)
            for (index, line) in data.split(separator: 0x0A, omittingEmptySubsequences: false).enumerated() {
                if line.isEmpty { continue }
                do {
                    history.append(try decoder.decode(DebugEvent.self, from: Data(line)))
                } catch {
                    // Keep the original bytes. Mark damaged records in the export and continue
                    // with all subsequent valid records, even in a previous process's journal.
                    let name = file.deletingPathExtension().lastPathComponent
                    let fields = name.split(separator: "_")
                    guard fields.count == 3, let start = Int64(fields[0]),
                          let session = UUID(uuidString: String(fields[1])) else { throw error }
                    let digest = Array(SHA256.hash(data: Data("\(name):\(index)".utf8)).prefix(16))
                    let markerID = NSUUID(uuidBytes: digest) as UUID
                    let stamp = history.last(where: { $0.sessionID == session })?.timestamp
                        ?? Date(timeIntervalSince1970: Double(start) / 1_000_000)
                    history.append(DebugEvent(id: markerID, sessionID: session, sequence: 0,
                                              timestamp: stamp, category: "diagnostics", action: "journalRecordUnreadable",
                                              details: ["segment": String(fields[2]), "line": String(index + 1),
                                                        "byteCount": String(line.count)]))
                }
            }
        }
        return history
    }

    private func scheduleExport(after delay: TimeInterval) {
        guard exporter != nil, !exporting, scheduled == nil, revision > exportedRevision else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.scheduled = nil
            self?.startExport()
        }
        scheduled = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func startExport() {
        guard let exporter, !exporting, revision > exportedRevision else { return }
        let target = revision
        let generation = destinationGeneration
        exporting = true
        Task { @MainActor in
            let result: Result<Void, Error>
            do {
                try await exporter()
                result = .success(())
            } catch {
                result = .failure(error)
            }
            queue.async {
                self.exporting = false
                guard generation == self.destinationGeneration else {
                    self.startExport()
                    return
                }
                switch result {
                case .success:
                    self.lastNotifiedError = nil
                    self.exportedRevision = target
                    self.finishWaiters(upTo: target, result: result)
                    if self.flushWaiters.isEmpty {
                        self.scheduleExport(after: self.exportInterval)
                    } else {
                        self.startExport()
                    }
                case .failure(let error):
                    self.notify(error)
                    self.finishWaiters(upTo: self.revision, result: result)
                    // A temporarily unavailable file provider can recover without new interactions.
                    self.scheduleExport(after: max(15, self.exportInterval))
                }
            }
        }
    }

    private func finishWaiters(upTo target: Int, result: Result<Void, Error>) {
        for waiter in flushWaiters where waiter.revision <= target {
            waiter.continuation.resume(with: result)
        }
        flushWaiters.removeAll { $0.revision <= target }
    }

    private func notify(_ error: Error) {
        let message = error.localizedDescription
        guard lastNotifiedError != message else { return }
        lastNotifiedError = message
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .cueCodeDebugLogError, object: self,
                                            userInfo: ["message": message])
        }
    }
}
