import Foundation
import XCTest
@testable import CueCode

final class DiagnosticsTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("private-cuecode-fixture-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    @MainActor
    private func store(with tracks: [ShowTrack]) throws -> AppStore {
        let project = ShowProject(name: "Private project title", tracks: tracks)
        try JSONEncoder().encode(project.validated()).write(to: directory.appendingPathComponent("project.json"))
        let store = AppStore(projectDirectory: directory)
        XCTAssertNil(store.errorMessage)
        return store
    }

    @MainActor
    func testDebugReportIncludesSyncTimingsWithoutProjectNameOrPath() async throws {
        let name = "Private rehearsal \(UUID().uuidString)"
        let root = try XCTUnwrap(directory)
        let replica = root.appendingPathComponent("Private replica")
        try FileManager.default.createDirectory(at: replica, withIntermediateDirectories: true)
        let store = AppStore(projectDirectory: root.appendingPathComponent("Phone"))
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let sync = ProjectHandoffSync(defaults: defaults, transport: ICloudProjectTransport(localReplica: replica, defaults: defaults))
        let player = PlaybackController()
        defer {
            sync.setEnabled(false)
            defaults.removePersistentDomain(forName: suite)
        }
        sync.attach(store: store, playback: player)
        try await sync.createProject(named: name)
        let started = Date()
        sync.setEnabled(true)
        try await sync.synchronize()
        let events = try await DebugLog.shared.events().filter { $0.category == "sync" && $0.timestamp >= started }
        let timing = try XCTUnwrap(events.first { $0.action == "manifest_applied" })
        XCTAssertNotNil(Int(try XCTUnwrap(timing.details["elapsedMilliseconds"])))
        XCTAssertNotNil(timing.details["trigger"])
        let report = DebugReport.capture(store: store, playback: player, events: events)
        let bytes = try JSONEncoder().encode(report)
        let json = String(decoding: bytes, as: UTF8.self)
        XCTAssertFalse(json.contains(name))
        XCTAssertFalse(json.contains(root.lastPathComponent))
        XCTAssertFalse(json.contains(replica.lastPathComponent))
    }

    private func json(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @MainActor
    func testDebugReportCapturesTimecodeAndRoutingWithoutProjectContent() throws {
        let cue = Cue(label: "Private rehearsal cue", kind: .audio, frame: 5, note: "Private stage note")
        let routing = AudioRouting(channels: [.audioMono, .ltc, .mute], musicGain: 0.5, ltcGain: 0.125)
        let track = ShowTrack(name: "Private song title", rate: .fps25, durationFrames: 250,
                              timecodeStartFrames: 90_000, mediaFilename: "private-session.wav",
                              cues: [cue], audioRouting: routing, preRollEnabled: true, preRollFrames: 75)
        let store = try store(with: [track])
        let playback = PlaybackController()
        let event = DebugEvent(sessionID: UUID(), sequence: 7, category: "playback", action: "pause")
        let url = try DebugReport.capture(store: store, playback: playback, events: [event]).write(to: directory)
        XCTAssertTrue(url.lastPathComponent.hasPrefix("CodeCues-Debug-"))
        XCTAssertTrue(DebugReport.acceptsLinkedFilename(url.lastPathComponent))
        XCTAssertTrue(DebugReport.acceptsLinkedFilename("CueCode-Debug-existing.json"))
        XCTAssertFalse(DebugReport.acceptsLinkedFilename("CueCode-Debug-../outside.json"))
        XCTAssertEqual(url.pathExtension, "json")
        let report = try json(at: url)
        XCTAssertEqual(report["schemaVersion"] as? Int, 1)
        XCTAssertNotNil(report["appVersion"] as? String)
        XCTAssertNotNil(report["buildNumber"] as? String)
        XCTAssertNotNil(report["capturedAt"])
        XCTAssertNotNil(report["audioRoute"] as? [String: Any])
        let recordedEvents = try XCTUnwrap(report["events"] as? [[String: Any]])
        XCTAssertEqual(recordedEvents.count, 1)
        XCTAssertEqual(recordedEvents.first?["action"] as? String, "pause")
        XCTAssertEqual(recordedEvents.first?["sequence"] as? Int, 7)
        let transport = try XCTUnwrap(report["transport"] as? [String: Any])
        XCTAssertEqual(transport["positionFrame"] as? Int, 0)
        let settings = try XCTUnwrap(report["track"] as? [String: Any])
        XCTAssertEqual(settings["frameRate"] as? Int, 25)
        XCTAssertEqual(settings["musicStart"] as? String, "01:00:00:00")
        XCTAssertEqual(settings["sourceTimecode"] as? String, "none")
        XCTAssertEqual(settings["generatorEnabled"] as? Bool, true)
        XCTAssertEqual(settings["configuredPreRollSeconds"] as? Int, 3)
        XCTAssertEqual(settings["effectivePreRollSeconds"] as? Int, 3)
        XCTAssertEqual(settings["outputAssignments"] as? [String], ["audioMono", "ltc", "mute"])
        XCTAssertEqual(settings["musicGain"] as? Double, 0.5)
        XCTAssertEqual(settings["ltcGain"] as? Double, 0.125)
        XCTAssertEqual(settings["cueCount"] as? Int, 1)
        XCTAssertEqual(settings["durationFrames"] as? Int, 250)
        XCTAssertEqual(settings["isVideo"] as? Bool, false)
        let text = try String(contentsOf: url, encoding: .utf8)
        for privateValue in [store.project.name, track.name, "private-session.wav", cue.label,
                             cue.note, directory.lastPathComponent] {
            XCTAssertFalse(text.contains(privateValue), "Report leaked a fixture value")
        }
    }

    @MainActor
    func testSavingAgainAtTheSameTimestampPreservesBothJSONFiles() throws {
        let store = try store(with: [])
        let report = DebugReport.capture(store: store, playback: PlaybackController())
        let fixedTime = Date(timeIntervalSince1970: 1_800_000_000)
        let first = try report.write(to: directory, now: fixedTime)
        let original = try Data(contentsOf: first)
        let second = try report.write(to: directory, now: fixedTime)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try Data(contentsOf: first), original)
        for url in [first, second] {
            XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL, directory.standardizedFileURL)
            let object = try json(at: url)
            XCTAssertTrue(object["track"] == nil || object["track"] is NSNull)
            XCTAssertEqual(object["schemaVersion"] as? Int, 1)
        }
    }

    @MainActor
    func testReplacingOneReportUpdatesStripeAndRetainsPreviousExport() throws {
        var track = ShowTrack(durationFrames: 300, audioRouting: .tcRight,
                              preRollEnabled: true, preRollFrames: 60)
        let store = try store(with: [track])
        let playback = PlaybackController()
        let firstCapture = DebugReport.capture(store: store, playback: playback)
        let snapshot = try firstCapture.write(to: directory)
        let snapshotData = try Data(contentsOf: snapshot)
        let liveReport = try firstCapture.write(to: directory)

        track.audioRouting.selectSourceStripe(.left)
        store.updateTrack(track)
        XCTAssertNil(store.errorMessage)
        try DebugReport.capture(store: store, playback: playback).replace(at: liveReport)
        let live = try XCTUnwrap(json(at: liveReport)["track"] as? [String: Any])
        XCTAssertEqual(live["sourceTimecode"] as? String, "left")
        XCTAssertEqual(live["generatorEnabled"] as? Bool, false)
        XCTAssertEqual(live["configuredPreRollSeconds"] as? Int, 2)
        XCTAssertEqual(live["effectivePreRollSeconds"] as? Int, 0)
        XCTAssertEqual(try Data(contentsOf: snapshot), snapshotData)
    }

    @MainActor
    func testProjectChangesAndTransportProducePrivateOrderedDebugEvents() async throws {
        var track = ShowTrack(name: "Private testing track", durationFrames: 90, mediaFilename: "private-track.wav")
        let store = try store(with: [track])
        var cue = try XCTUnwrap(store.addCue(kind: .audio, frame: 3))
        cue.label = "Private edited cue"
        cue.note = "Private test note"
        cue.frame = 7
        store.updateCue(cue)
        var invalid = cue
        invalid.frame = 91
        store.updateCue(invalid)
        XCTAssertNotNil(store.errorMessage)
        store.deleteCue(cue.id)
        track.audioRouting.selectSourceStripe(.left)
        store.updateTrack(track)

        let playback = PlaybackController()
        playback.load(track: track, url: nil)
        playback.seek(to: 5)
        playback.step(frames: 1)
        playback.scrub(to: 14)
        playback.scrub(to: 20)
        playback.finishScrub()
        playback.stop()

        let events = try await DebugLog.shared.events().filter { $0.details["trackID"] == track.id.uuidString }
        let expected = ["cue_added", "cue_edited", "save_failed", "cue_deleted", "track_settings_saved",
                        "track_loaded", "media_unavailable", "seek", "step", "scrub", "stopped"]
        XCTAssertEqual(events.map(\.action).filter { expected.contains($0) }, expected)
        let failure = try XCTUnwrap(events.first { $0.action == "save_failed" })
        XCTAssertEqual(failure.details["cueID"], cue.id.uuidString)
        XCTAssertEqual(failure.details["operation"], "cue_edited")
        XCTAssertNotNil(failure.details["errorDomain"])
        XCTAssertNotNil(failure.details["errorCode"])
        let scrub = try XCTUnwrap(events.first { $0.action == "scrub" })
        XCTAssertEqual(scrub.details["fromFrame"], "6")
        XCTAssertEqual(scrub.details["toFrame"], "20")
        let report = DebugReport.capture(store: store, playback: playback, events: events)
        let json = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        for privateValue in [track.name, try XCTUnwrap(track.mediaFilename), cue.label, cue.note,
                             store.project.name, directory.lastPathComponent] {
            XCTAssertFalse(json.contains(privateValue), "A user-provided value was included in the diagnostic report")
        }
    }
}
