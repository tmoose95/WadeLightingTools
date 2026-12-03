import XCTest
@testable import CueCode

final class ProjectResumeTests: XCTestCase {
    @MainActor
    func testCloudTrackCanBeEditedBeforeAudioArrivesAndKeepsItsFrame() throws {
        var track = ShowTrack(durationFrames: 45)
        track.audioRouting.generatorEnabled = true
        track.preRollEnabled = true
        track.preRollFrames = 30
        let player = PlaybackController()
        player.load(track: track, url: nil, awaitingDownload: true)
        XCTAssertTrue(player.isAwaitingDownload)
        player.seek(to: -7)
        player.toggle()
        XCTAssertNil(player.errorMessage)
        XCTAssertFalse(player.isPlaying)
        let media = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Reference", withExtension: "mp4"))
        player.load(track: track, url: media)
        XCTAssertFalse(player.isAwaitingDownload)
        XCTAssertEqual(player.positionFrame, -7)
        player.unload()
        XCTAssertNil(player.handoffPosition.trackID)
        XCTAssertEqual(player.positionFrame, 0)
        XCTAssertFalse(player.isPreparing)
    }

    @MainActor
    func testSyncIsOptInAndDisablingItKeepsLaterEditsLocal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Local")
        let replica = root.appendingPathComponent("CueCode")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = ShowProject(name: "Local rehearsal")
        try JSONEncoder().encode(project).write(to: folder.appendingPathComponent("project.json"))
        let prefs = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        defer { prefs.removePersistentDomain(forName: root.lastPathComponent) }
        let transport = ICloudProjectTransport(localReplica: replica)
        let sync = ProjectHandoffSync(defaults: prefs, transport: transport)
        let store = AppStore(projectDirectory: folder)
        let player = PlaybackController()
        sync.attach(store: store, playback: player)
        XCTAssertFalse(sync.enabled)
        try await sync.synchronize()
        let initial = try await transport.projectIDs()
        XCTAssertTrue(initial.isEmpty)

        sync.setEnabled(true)
        try await sync.synchronize()
        let published = try await transport.readRevisions(projectID: project.id)
        XCTAssertFalse(published.isEmpty)
        sync.setEnabled(false)
        store.renameProject("Private edit")
        sync.projectChanged()
        try await sync.synchronize()
        let after = try await transport.readRevisions(projectID: project.id)
        XCTAssertEqual(after, published)
        XCTAssertEqual(AppStore(projectDirectory: folder).project.name, "Private edit")
    }

    /// Two independent app installations use the production coordinator with a
    /// local replica directory, so this test can run without an Apple account.
    @MainActor
    func testResumeOnSecondInstallThenReturnWithAnEditedCue() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let replica = root.appendingPathComponent("CueCode")
        try FileManager.default.createDirectory(at: replica, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func install(_ name: String) throws -> (AppStore, PlaybackController, ProjectHandoffSync, UserDefaults) {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let local = ShowProject(name: name, tracks: [ShowTrack(name: "Setup")])
            try JSONEncoder().encode(local).write(to: folder.appendingPathComponent("project.json"))
            let store = AppStore(projectDirectory: folder)
            let playback = PlaybackController()
            let prefs = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent + name))
            let sync = ProjectHandoffSync(defaults: prefs, transport: ICloudProjectTransport(localReplica: replica))
            sync.attach(store: store, playback: playback)
            return (store, playback, sync, prefs)
        }
        let (phone, phonePlayer, phoneSync, phoneDefaults) = try install("Phone")
        let (pad, padPlayer, padSync, padDefaults) = try install("Tablet")
        defer {
            phoneSync.setEnabled(false)
            padSync.setEnabled(false)
            phoneDefaults.removePersistentDomain(forName: root.lastPathComponent + "Phone")
            padDefaults.removePersistentDomain(forName: root.lastPathComponent + "Tablet")
        }
        let originalTabletProject = pad.project.id
        let movie = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Reference", withExtension: "mp4"))
        let imported = await phone.importMedia(url: movie)
        let track = try XCTUnwrap(imported?.track)
        let tag = try XCTUnwrap(phone.addCustomTag(named: "Followspots"))
        let cue = try XCTUnwrap(phone.addCue(tag: tag, frame: 7))
        phonePlayer.load(track: track, url: phone.mediaURL(for: track))
        phoneSync.setEnabled(true)
        phonePlayer.seek(to: 11)
        phoneSync.projectChanged()
        try await phoneSync.synchronize()

        padSync.setEnabled(true)
        try await padSync.synchronize(open: phone.project.id)
        XCTAssertEqual(pad.project.id, phone.project.id)
        XCTAssertEqual(pad.selectedTrackID, track.id)
        XCTAssertEqual(padPlayer.positionFrame, 11)
        XCTAssertFalse(padPlayer.isPlaying)
        let downloaded = try XCTUnwrap(pad.selectedTrack)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(pad.mediaURL(for: downloaded))), try Data(contentsOf: movie))
        var receivedCue = try XCTUnwrap(downloaded.cues.first { $0.id == cue.id })
        XCTAssertEqual(pad.project.tag(for: receivedCue).id, tag.id)

        receivedCue.label = "Pick up stage right"
        pad.updateCue(receivedCue)
        padPlayer.seek(to: 17)
        padSync.projectChanged()
        try await padSync.synchronize()
        try await phoneSync.synchronize()
        XCTAssertEqual(phone.selectedTrack?.cues.first(where: { $0.id == cue.id })?.label, receivedCue.label)
        XCTAssertEqual(phonePlayer.positionFrame, 17)
        XCTAssertFalse(phonePlayer.isPlaying)
        let reopened = AppStore(projectDirectory: phone.directoryURL)
        XCTAssertEqual(reopened.project, phone.project)

        try await padSync.synchronize(open: originalTabletProject)
        XCTAssertEqual(pad.project.name, "Tablet")
        XCTAssertEqual(pad.project.tracks.map(\.name), ["Setup"])
    }
}
