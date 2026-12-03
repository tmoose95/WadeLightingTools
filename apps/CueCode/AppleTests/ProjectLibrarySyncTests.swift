import Combine
import Foundation
import XCTest
@testable import CueCode

@MainActor
final class ProjectLibrarySyncTests: XCTestCase {
    private struct Installation {
        let log: DebugLog
        let store: AppStore
        let player: PlaybackController
        let sync: ProjectHandoffSync
        let prefs: UserDefaults
        let suite: String
        @MainActor func cleanUp() {
            sync.setEnabled(false)
            prefs.removePersistentDomain(forName: suite)
        }
    }

    private func install(_ name: String, in root: URL, replica: URL) throws -> Installation {
        let suite = "CueCode-tests-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        let transport = ICloudProjectTransport(localReplica: replica, defaults: prefs,
                                              localStateDirectory: root.appendingPathComponent(name + "State"))
        let store = AppStore(projectDirectory: root.appendingPathComponent(name))
        let player = PlaybackController()
        let log = DebugLog(directory: root.appendingPathComponent(name + "Log"))
        let sync = ProjectHandoffSync(defaults: prefs, transport: transport, log: log)
        sync.attach(store: store, playback: player)
        return Installation(log: log, store: store, player: player, sync: sync, prefs: prefs, suite: suite)
    }

    private func workspace() throws -> (URL, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let replica = root.appendingPathComponent("CueCode")
        try FileManager.default.createDirectory(at: replica, withIntermediateDirectories: true)
        return (root, replica)
    }

    func testCreateRenameSwitchOfflineAndPublishEveryProjectAfterEnabling() async throws {
        let (root, replica) = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = try install("Phone", in: root, replica: replica)
        defer { phone.cleanUp() }
        XCTAssertNil(phone.store.activeProjectID)
        XCTAssertTrue(phone.sync.projects.isEmpty)
        try await phone.sync.createProject(named: "First")
        let first = try XCTUnwrap(phone.store.activeProjectID)
        try await phone.sync.createProject(named: "Second")
        let second = try XCTUnwrap(phone.store.activeProjectID)
        try await phone.sync.renameProject(first, to: "Rehearsal")
        XCTAssertEqual(phone.store.activeProjectID, second)
        try await phone.sync.openProject(first)
        XCTAssertEqual(phone.store.project.name, "Rehearsal")
        try await phone.sync.openProject(second)
        let reader = ICloudProjectTransport(localReplica: replica)
        let before = try await reader.projectIDs()
        XCTAssertTrue(before.isEmpty)
        XCTAssertEqual(Set(phone.sync.projects.map(\.name)), ["Rehearsal", "Second"])

        phone.sync.setEnabled(true)
        try await phone.sync.synchronize()
        let cloud = try await reader.catalog()
        XCTAssertEqual(Set(cloud.map(\.projectID)), [first, second])
        XCTAssertEqual(Set(cloud.compactMap(\.name)), ["Rehearsal", "Second"])
        let tablet = try install("Tablet", in: root, replica: replica)
        defer { tablet.cleanUp() }
        tablet.sync.setEnabled(true)
        await tablet.sync.refreshProjects()
        XCTAssertNil(tablet.store.activeProjectID)
        XCTAssertEqual(Set(tablet.sync.projects.map(\.id)), [first, second])
        try await tablet.sync.openProject(second)
        try await tablet.sync.renameProject(first, to: "Afternoon")
        XCTAssertEqual(tablet.store.activeProjectID, second)
        try await tablet.sync.synchronize()
        let renamed = try await reader.catalog()
        XCTAssertEqual(renamed.first(where: { $0.projectID == first })?.name, "Afternoon")
    }

    func testRelaunchHonorsPersistedTrackChangeEvenIfPreviousFrameCheckpointWasInterrupted() throws {
        let (root, replica) = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = ShowTrack(name: "First track", durationFrames: 180)
        let second = ShowTrack(name: "Second track", durationFrames: 90)
        let project = ShowProject(name: "Selection", tracks: [first, second])
        let directory = root.appendingPathComponent("Phone")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(project).write(to: directory.appendingPathComponent("project.json"))
        let phone = try install("Phone", in: root, replica: replica)
        defer { phone.cleanUp() }
        phone.player.seek(to: 43)
        phone.sync.projectChanged()
        phone.store.selectTrack(second.id)
        // Simulate termination between AppStore's durable selection and SwiftUI's onChange.
        let relaunched = try install("Phone", in: root, replica: replica)
        defer { relaunched.cleanUp() }
        XCTAssertEqual(relaunched.store.selectedTrackID, second.id)
        XCTAssertEqual(relaunched.player.handoffPosition, HandoffPosition(trackID: second.id, frame: second.firstPlayableFrame))
    }

    func testCoordinatorCompletesInterruptedMediaUploadEvenWhenRemoteHeadAlreadyMatches() async throws {
        struct Saved: Decodable { let revision: UUID; let manifest: ProjectHandoff }
        let (root, replica) = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let track = ShowTrack(name: "Synthetic", durationFrames: 60, mediaFilename: "sample.wav")
        let project = ShowProject(name: "Pending", tracks: [track])
        let directory = root.appendingPathComponent("Phone")
        let media = directory.appendingPathComponent("Media")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try JSONEncoder().encode(project).write(to: directory.appendingPathComponent("project.json"))
        // A single synthetic silent PCM sample with a standard little-endian WAV header.
        let wav = Data([82,73,70,70,38,0,0,0,87,65,86,69,102,109,116,32,16,0,0,0,1,0,1,0,
                        128,187,0,0,0,119,1,0,2,0,16,0,100,97,116,97,2,0,0,0,0,0])
        try wav.write(to: media.appendingPathComponent("sample.wav"))
        let phone = try install("Phone", in: root, replica: replica)
        defer { phone.cleanUp() }
        phone.sync.projectChanged()
        let path = directory.appendingPathComponent("Handoff/\(project.id.uuidString)/checkpoint.json")
        let saved = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: path))
        let writer = ICloudProjectTransport(localReplica: replica, defaults: phone.prefs,
                                            localStateDirectory: root.appendingPathComponent("PhoneState"))
        let device = try XCTUnwrap(phone.prefs.string(forKey: "handoff.device").flatMap(UUID.init(uuidString:)))
        try await writer.publishMetadata(revision: JSONEncoder().encode(saved.manifest), id: saved.revision,
                                         projectID: project.id, media: ["sample.wav"], localMediaDirectory: media, deviceID: device)
        let queued = try await writer.hasPendingUploads(projectID: project.id)
        XCTAssertTrue(queued)

        phone.sync.setEnabled(true)
        try await phone.sync.synchronize()
        let remains = try await writer.hasPendingUploads(projectID: project.id)
        XCTAssertFalse(remains)
        XCTAssertEqual(phone.prefs.stringArray(forKey: "handoff.outbox"), [])
        let receiver = root.appendingPathComponent("Receiver")
        try await writer.prepareMedia(["sample.wav"], projectID: project.id, in: receiver)
        XCTAssertEqual(try Data(contentsOf: receiver.appendingPathComponent("sample.wav")), wav)
    }

    func testOpenShowsMetadataAndPausedPositionBeforeSelectedMediaIsReadyDespiteUnrelatedInvalidHead() async throws {
        let (root, replica) = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "synthetic.wav"
        try Data(repeating: 0x45, count: 100).write(to: root.appendingPathComponent(name))
        let track = ShowTrack(name: "Synthetic track", durationFrames: 120, mediaFilename: name,
                              cues: [Cue(label: "New cue", frame: 37)])
        let project = ShowProject(name: "Wanted project", tracks: [track])
        let manifest = try ProjectHandoff(project: project, position: HandoffPosition(trackID: track.id, frame: 37), deviceID: UUID())
        let transport = ICloudProjectTransport(localReplica: replica)
        try await transport.publish(revision: JSONEncoder().encode(manifest), id: UUID(), projectID: project.id,
                                    media: [name], localMediaDirectory: root)
        let projects = replica.appendingPathComponent("Projects")
        let mediaDir = projects.appendingPathComponent(project.id.uuidString).appendingPathComponent("Media")
        let blob = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: mediaDir, includingPropertiesForKeys: nil).first)
        try FileManager.default.removeItem(at: blob)
        let foreign = projects.appendingPathComponent(UUID().uuidString).appendingPathComponent("Revisions")
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
        try Data("unreadable unrelated revision".utf8).write(to: foreign.appendingPathComponent(UUID().uuidString + ".cuecoderevision"))

        let tablet = try install("Tablet", in: root, replica: replica)
        defer { tablet.cleanUp() }
        tablet.sync.setEnabled(true)
        try await tablet.sync.openProject(project.id)
        XCTAssertEqual(tablet.store.project.tracks.first?.cues.first?.label, "New cue")
        XCTAssertEqual(tablet.player.positionFrame, 37)
        XCTAssertFalse(tablet.player.isPlaying)
        XCTAssertTrue(tablet.player.isAwaitingDownload)
        XCTAssertNil(tablet.store.mediaURL(for: track))
        XCTAssertNotNil(tablet.sync.selectedMediaStatus)
    }

    func testForegroundAndProviderNotificationReceiveChangesBeforeFallbackPoll() async throws {
        let (root, replica) = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = try install("Phone", in: root, replica: replica)
        let tablet = try install("Tablet", in: root, replica: replica)
        defer { phone.cleanUp(); tablet.cleanUp() }

        try await phone.sync.createProject(named: "First rehearsal")
        let id = try XCTUnwrap(phone.store.activeProjectID)
        phone.sync.setEnabled(true)
        try await phone.sync.synchronize()
        tablet.sync.setEnabled(true)
        try await tablet.sync.openProject(id)
        try await tablet.sync.synchronize()

        try await phone.sync.renameProject(id, to: "Foreground change")
        try await phone.sync.synchronize()
        let immediate = expectation(description: "Refresh immediately on foreground")
        let arrival = tablet.store.$project.first(where: { $0.name == "Foreground change" })
            .sink { _ in immediate.fulfill() }
        defer { arrival.cancel() }
        let began = Date()
        let task = Task { await tablet.sync.foreground() }
        defer { task.cancel() }
        await fulfillment(of: [immediate], timeout: 7)
        XCTAssertLessThan(Date().timeIntervalSince(began), 7)

        let notified = expectation(description: "Provider event refreshes selected project")
        let notification = tablet.store.$project.first(where: { $0.name == "Incoming event" })
            .sink { _ in notified.fulfill() }
        defer { notification.cancel() }
        let second = Date()
        try await phone.sync.renameProject(id, to: "Incoming event")
        try await phone.sync.synchronize()
        await fulfillment(of: [notified], timeout: 7)
        XCTAssertLessThan(Date().timeIntervalSince(second), 7)
        let events = try await tablet.log.events()
        XCTAssertTrue(events.contains { $0.timestamp >= second && $0.category == "sync" &&
            $0.action == "check_started" && $0.details["trigger"] == "cloud_change" })
    }
}
