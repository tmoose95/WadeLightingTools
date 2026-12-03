import Foundation
import XCTest
@testable import CueCode

final class DebugLogTests: XCTestCase {
    private func directory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testConcurrentEventsRotateWithoutLossAndSurviveRelaunch() async throws {
        let directory = directory()
        let first = DebugLog(directory: directory, segmentLimit: 800)
        DispatchQueue.concurrentPerform(iterations: 40) { index in
            first.record("routing", "outputSelected", details: ["channel": String(index)])
        }
        try await first.flush()
        let segments = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertGreaterThan(segments.count, 1)
        let next = DebugLog(directory: directory)
        next.record("lifecycle", "active")
        let recovered = try await next.events()
        let previous = recovered.filter { $0.sessionID == first.sessionID }
        XCTAssertEqual(previous.map(\.sequence), Array(1...40))
        XCTAssertEqual(Set(previous.compactMap { $0.details["channel"] }), Set((0..<40).map(String.init)))
        XCTAssertEqual(recovered.filter { $0.sessionID == next.sessionID }.map(\.sequence), [1])
        XCTAssertEqual(recovered.count, 41)
        XCTAssertEqual(Set(recovered.map(\.id)).count, 41)
    }

    func testPartialLastLineIsPreservedAndMarkedWithoutLosingLaterSessions() async throws {
        let directory = directory()
        let first = DebugLog(directory: directory)
        first.record("transport", "play")
        try await first.flush()
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"incomplete\"".utf8))
        try handle.close()
        let original = try Data(contentsOf: file)

        let next = DebugLog(directory: directory)
        next.record("lifecycle", "active")
        let events = try await next.events()
        XCTAssertEqual(events.map(\.action), ["play", "journalRecordUnreadable", "active"])
        XCTAssertEqual(events[1].sessionID, first.sessionID)
        XCTAssertEqual(events[1].details["line"], "2")
        let reread = try await next.events()
        XCTAssertEqual(events.map(\.id), reread.map(\.id))
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testTemporaryLocalWriteFailureRetainsPendingEventsInOrder() async throws {
        let url = directory()
        try Data().write(to: url)
        let log = DebugLog(directory: url)
        log.record("project", "opened")
        log.record("routing", "changed")
        do {
            try await log.flush()
            XCTFail("Writing into a regular file should fail")
        } catch { }
        try FileManager.default.removeItem(at: url)
        let events = try await log.events()
        XCTAssertEqual(events.map(\.action), ["opened", "changed"])
        XCTAssertEqual(events.map(\.sequence), [1, 2])
    }

    func testSensitiveMetadataIsRemovedBeforeItReachesDisk() async throws {
        let directory = directory()
        let log = DebugLog(directory: directory)
        log.record("media", "linked", details: ["sampleRate": "48000", "access_token": "UNSAFE-CREDENTIAL",
                                               "audioBytes": "UNSAFE-MEDIA", "bookmarkData": "UNSAFE-BOOKMARK"])
        let events = try await log.events()
        let event = try XCTUnwrap(events.first)
        XCTAssertEqual(event.details["sampleRate"], "48000")
        for key in ["access_token", "audioBytes", "bookmarkData"] {
            XCTAssertEqual(event.details[key], "[redacted]")
        }
        let segment = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let journal = try String(contentsOf: segment, encoding: .utf8)
        XCTAssertFalse(journal.contains("UNSAFE"))
    }

    @MainActor
    func testCoalescedExportWritesTrailingEventsAndNeverOverlaps() async throws {
        let log = DebugLog(directory: directory(), exportInterval: 60)
        let began = expectation(description: "first export began")
        var releaseFirst: CheckedContinuation<Void, Never>?
        var inFlight = 0
        var maxInFlight = 0
        var snapshots = [[String]]()
        log.setAutomaticExport {
            inFlight += 1
            maxInFlight = max(maxInFlight, inFlight)
            defer { inFlight -= 1 }
            snapshots.append(try await log.events().map(\.action))
            if snapshots.count == 1 {
                await withCheckedContinuation { continuation in
                    releaseFirst = continuation
                    began.fulfill()
                }
            }
        }
        await fulfillment(of: [began], timeout: 3)
        for _ in 0..<12 { log.record("transport", "play") }
        releaseFirst?.resume()
        try await log.flush()
        XCTAssertEqual(snapshots.count, 2)
        XCTAssertEqual(snapshots.last, Array(repeating: "play", count: 12))
        XCTAssertEqual(maxInFlight, 1)
        log.setAutomaticExport(nil)
        log.record("transport", "stop")
        try await log.flush()
        XCTAssertEqual(snapshots.count, 2)
        let events = try await log.events()
        XCTAssertEqual(events.last?.action, "stop")
    }

    @MainActor
    func testFailedExportRemainsPendingForExplicitRetry() async throws {
        let log = DebugLog(directory: directory(), exportInterval: 60)
        var attempts = 0
        var successful: [[String]] = []
        log.setAutomaticExport {
            attempts += 1
            if attempts == 2 { throw CocoaError(.fileWriteUnknown) }
            successful.append(try await log.events().map(\.action))
        }
        try await log.flush()
        log.record("transport", "pause")
        do {
            try await log.flush()
            XCTFail("The caller must learn that the linked report write failed")
        } catch { }
        try await log.flush()
        XCTAssertEqual(successful.last, ["pause"])
        log.setAutomaticExport(nil)
    }
}
