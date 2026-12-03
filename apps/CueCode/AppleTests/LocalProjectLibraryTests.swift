import Foundation
import XCTest
@testable import CueCode

final class LocalProjectLibraryTests: XCTestCase {
    private var folder: URL!
    private let files = FileManager.default

    override func setUpWithError() throws {
        folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try files.removeItem(at: folder) }

    private func writeCheckpoint(_ project: ShowProject) throws -> URL {
        struct BuildFourCheckpoint: Encodable { let revision: UUID; let manifest: ProjectHandoff }
        let dir = folder.appendingPathComponent("Handoff/" + project.id.uuidString, isDirectory: true)
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("checkpoint.json")
        let resume = HandoffPosition(trackID: project.tracks.last?.id, frame: 0)
        let manifest = try ProjectHandoff(project: project, position: resume, deviceID: UUID())
        try JSONEncoder().encode(BuildFourCheckpoint(revision: UUID(), manifest: manifest)).write(to: url)
        return url
    }

    @MainActor
    func testFreshLaunchHasNoProjectsMediaOrPlaceholderCheckpoint() throws {
        let store = AppStore(projectDirectory: folder)
        XCTAssertNil(store.errorMessage)
        XCTAssertNil(store.activeProjectID)
        XCTAssertTrue(store.projects.isEmpty)
        try store.prepareHandoffStorage()
        XCTAssertFalse(files.fileExists(atPath: folder.appendingPathComponent("Media/Practice.wav").path))
        XCTAssertFalse(files.fileExists(atPath: folder.appendingPathComponent("project.json").path))
        XCTAssertFalse(files.fileExists(atPath: folder.appendingPathComponent("Handoff/legacy-media-owner.json").path))
        XCTAssertTrue(AppStore(projectDirectory: folder).projects.isEmpty)
        XCTAssertThrowsError(try store.createProject(named: "  "))
        XCTAssertTrue(store.projects.isEmpty)
    }

    @MainActor
    func testCreateRenameSwitchAndReopenKeepProjectsIndependent() throws {
        let store = AppStore(projectDirectory: folder)
        let a = try store.createProject(named: " Show A "), b = try store.createProject(named: "Show B")
        XCTAssertEqual(store.activeProjectID, b)
        XCTAssertTrue(store.project.tracks.isEmpty)
        try store.renameProject(a, to: "Rehearsal")
        XCTAssertEqual(store.activeProjectID, b)
        XCTAssertEqual(try store.localProject(a).name, "Rehearsal")
        XCTAssertThrowsError(try store.renameProject(b, to: "\n"))
        XCTAssertEqual(store.project.name, "Show B")

        var projectA = try store.localProject(a)
        projectA.tracks = [ShowTrack(name: "Act I", durationFrames: 120, mediaFilename: "same.wav"),
                           ShowTrack(name: "Act II", durationFrames: 100)]
        let dirA = store.mediaDirectory(for: a), dirB = store.mediaDirectory(for: b)
        XCTAssertNotEqual(dirA, dirB)
        for (dir, bytes) in [(dirA, Data([1, 2])), (dirB, Data([3, 4]))] {
            try files.createDirectory(at: dir, withIntermediateDirectories: true)
            try bytes.write(to: dir.appendingPathComponent("same.wav"))
        }
        try store.activateHandoff(projectA, selection: projectA.tracks.last?.id)
        let cue = try XCTUnwrap(store.addCue(kind: .video, frame: 72))
        try store.openProject(b)
        XCTAssertTrue(store.project.tracks.isEmpty)
        XCTAssertNil(store.mediaURL(for: projectA.tracks[0]))
        var projectB = store.project
        projectB.tracks = [ShowTrack(name: "Different song", durationFrames: 240, mediaFilename: "same.wav")]
        try store.activateHandoff(projectB, selection: projectB.tracks[0].id)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.mediaURL(for: projectB.tracks[0]))), Data([3, 4]))
        try store.openProject(a)
        XCTAssertEqual(store.selectedTrackID, projectA.tracks.last?.id)
        XCTAssertEqual(store.selectedTrack?.cues.first?.id, cue.id)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.mediaURL(for: projectA.tracks[0]))), Data([1, 2]))
        let reopened = AppStore(projectDirectory: folder)
        XCTAssertEqual(reopened.selectedTrackID, projectA.tracks.last?.id)
        XCTAssertEqual(Set(reopened.projects.map(\.name)), ["Rehearsal", "Show B"])
        XCTAssertEqual(try reopened.localProject(b), projectB)
    }

    @MainActor
    func testBuildFourMigrationKeepsActiveEditsAndAllInactiveCheckpointProjects() throws {
        var active = ShowProject.demo()
        let stale = active
        active.tracks[0].cues[0].label = "Edited on this phone"
        let original = try JSONEncoder().encode(active)
        let oldFile = folder.appendingPathComponent("project.json")
        try original.write(to: oldFile)
        let oldMedia = folder.appendingPathComponent("Media", isDirectory: true)
        try files.createDirectory(at: oldMedia, withIntermediateDirectories: true)
        try Data([5]).write(to: oldMedia.appendingPathComponent("Practice.wav"))
        _ = try writeCheckpoint(stale)
        let archived = ShowProject(name: "Previous show", tracks: [ShowTrack(name: "Check", durationFrames: 15)])
        let checkpoint = try writeCheckpoint(archived)
        let checkpointBytes = try Data(contentsOf: checkpoint)

        let store = AppStore(projectDirectory: folder)
        XCTAssertEqual(store.project, active)
        XCTAssertEqual(Set(store.projects.map(\.id)), [active.id, archived.id])
        XCTAssertEqual(try store.localProject(archived.id), archived)
        XCTAssertEqual(store.mediaDirectory(for: active.id), oldMedia)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.mediaURL(for: active.tracks[0]))), Data([5]))
        try store.openProject(archived.id)
        try store.renameProject(active.id, to: "Preserved practice edits")
        let reopened = AppStore(projectDirectory: folder)
        XCTAssertEqual(reopened.activeProjectID, archived.id)
        XCTAssertEqual(try reopened.localProject(active.id).tracks[0].cues[0].label, "Edited on this phone")
        XCTAssertEqual(try Data(contentsOf: oldFile), original)
        XCTAssertEqual(try Data(contentsOf: checkpoint), checkpointBytes)
    }

    @MainActor
    func testMetadataFirstActivationRetainsUncachedTrackAndStrictModeProtectsCurrentProject() throws {
        let store = AppStore(projectDirectory: folder)
        let current = try store.createProject(named: "On device")
        let remote = ShowProject(name: "Other device", tracks: [ShowTrack(durationFrames: 90, mediaFilename: "pending.caf")])
        XCTAssertThrowsError(try store.activateHandoff(remote, selection: remote.tracks[0].id))
        XCTAssertEqual(store.activeProjectID, current)
        try store.activateHandoff(remote, selection: remote.tracks[0].id, allowPendingMedia: true)
        XCTAssertEqual(store.selectedTrack, remote.tracks[0])
        XCTAssertNil(store.mediaURL(for: remote.tracks[0]))
        let editor = UUID()
        store.beginEditing(editor)
        XCTAssertThrowsError(try store.openProject(current))
        XCTAssertEqual(store.activeProjectID, remote.id)
        store.finishEditing(editor)
        try store.openProject(current)
        XCTAssertEqual(try store.localProject(remote.id), remote)
    }

    @MainActor
    func testDamagedLegacyFileSurvivesRecoveryAlongsideReadableCheckpoints() throws {
        let damaged = Data("incomplete old project".utf8)
        let old = folder.appendingPathComponent("project.json")
        try damaged.write(to: old)
        let sound = ShowProject(name: "Intact", tracks: [])
        _ = try writeCheckpoint(sound)
        let store = AppStore(projectDirectory: folder)
        XCTAssertTrue(store.needsRecovery)
        store.recoverProjectLibrary()
        XCTAssertFalse(store.needsRecovery)
        XCTAssertEqual(store.projects.map(\.id), [sound.id])
        XCTAssertNil(store.activeProjectID)
        XCTAssertEqual(try Data(contentsOf: old), damaged)
        try store.openProject(sound.id)
        XCTAssertEqual(store.project, sound)
    }

    @MainActor
    func testUnreadableLegacyMappingNeverExposesSharedMediaToUnrelatedProjects() throws {
        let old = ShowProject.demo()
        try JSONEncoder().encode(old).write(to: folder.appendingPathComponent("project.json"))
        let handoff = folder.appendingPathComponent("Handoff", isDirectory: true)
        try files.createDirectory(at: handoff, withIntermediateDirectories: true)
        let owner = handoff.appendingPathComponent("legacy-media-owner.json")
        let unreadable = Data("invalid owner".utf8)
        try unreadable.write(to: owner)
        let common = folder.appendingPathComponent("Media", isDirectory: true)
        try files.createDirectory(at: common, withIntermediateDirectories: true)
        try Data([5]).write(to: common.appendingPathComponent("Practice.wav"))
        let store = AppStore(projectDirectory: folder)
        XCTAssertFalse(store.needsRecovery)
        XCTAssertEqual(store.project, old)
        XCTAssertNil(store.mediaURL(for: old.tracks[0]))
        let next = try store.createProject(named: "Independent show")
        XCTAssertNotEqual(store.mediaDirectory(for: next), common)
        XCTAssertEqual(try Data(contentsOf: owner), unreadable)
    }

    @MainActor
    func testCheckpointReadErrorCanRetryMigration() throws {
        let legacy = ShowProject(name: "Initially unavailable")
        let source = try writeCheckpoint(legacy)
        let bytes = try Data(contentsOf: source)
        try files.removeItem(at: source)
        try files.createDirectory(at: source, withIntermediateDirectories: true)
        let firstAttempt = AppStore(projectDirectory: folder)
        XCTAssertTrue(firstAttempt.needsRecovery)
        XCTAssertFalse(files.fileExists(atPath: folder.appendingPathComponent("Projects/selection.json").path))
        try files.removeItem(at: source)
        try bytes.write(to: source)
        let reopened = AppStore(projectDirectory: folder)
        XCTAssertFalse(reopened.needsRecovery)
        XCTAssertEqual(try reopened.localProject(legacy.id), legacy)
    }

    @MainActor
    func testCloudMetadataCannotReplaceAnUnreadableOrFutureLocalDocument() throws {
        let empty = AppStore(projectDirectory: folder)
        XCTAssertTrue(empty.projects.isEmpty)
        for bytes in [Data("corrupt local document".utf8), Data(#"{"version":99,"newFormat":"opaque"}"#.utf8)] {
            let remote = ShowProject(name: "Remote copy")
            let local = folder.appendingPathComponent("Projects/" + remote.id.uuidString + ".json")
            try bytes.write(to: local)
            let store = AppStore(projectDirectory: folder)
            XCTAssertFalse(store.projects.contains(where: { $0.id == remote.id }))
            XCTAssertThrowsError(try store.cacheProject(remote))
            XCTAssertThrowsError(try store.activateHandoff(remote, selection: nil, allowPendingMedia: true))
            XCTAssertEqual(try Data(contentsOf: local), bytes)
            XCTAssertNil(store.activeProjectID)
        }
    }

    @MainActor
    func testFailedCreateSelectionCanBeRetriedWithoutDuplicateProjects() throws {
        let store = AppStore(projectDirectory: folder)
        let selection = folder.appendingPathComponent("Projects/selection.json")
        try files.removeItem(at: selection)
        try files.createDirectory(at: selection, withIntermediateDirectories: true)
        try Data([42]).write(to: selection.appendingPathComponent("fixture"))
        XCTAssertThrowsError(try store.createProject(named: "First show"))
        XCTAssertTrue(store.projects.isEmpty)
        try files.removeItem(at: selection)
        try store.createProject(named: "First show")
        XCTAssertEqual(AppStore(projectDirectory: folder).projects.map(\.name), ["First show"])
    }

    func testLargeProjectListingUsesSmallHeadersAndRebuildsStaleOrUnreadableCache() throws {
        let library = LocalProjectLibrary(root: folder)
        _ = try library.load()
        let note = String(repeating: "fixture note ", count: 80_000)
        let project = ShowProject(name: "First version", tracks: [
            ShowTrack(durationFrames: 30, cues: [Cue(label: "Cue", frame: 5, note: note)])
        ])
        _ = try library.save(project, createdAt: Date())
        let dir = folder.appendingPathComponent("Projects")
        let basename = project.id.uuidString + ".json"
        let header = dir.appendingPathComponent("Headers/" + basename)
        let document = dir.appendingPathComponent(basename)
        XCTAssertGreaterThan(try Data(contentsOf: document).count, 900_000)
        XCTAssertLessThan(try Data(contentsOf: header).count, 2048)
        XCTAssertEqual(try library.load().cachedHeaders, 1)

        try Data("unreadable".utf8).write(to: header, options: .atomic)
        let rebuilt = try library.load()
        XCTAssertEqual(rebuilt.cachedHeaders, 0)
        XCTAssertEqual(rebuilt.entries.map(\.name), ["First version"])
        XCTAssertEqual(try library.load().cachedHeaders, 1)

        var restored = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: document)) as? [String: Any])
        var entry = try XCTUnwrap(restored["entry"] as? [String: Any])
        var content = try XCTUnwrap(restored["project"] as? [String: Any])
        entry["name"] = "Restored copy"
        content["name"] = "Restored copy"
        restored["entry"] = entry
        restored["project"] = content
        try JSONSerialization.data(withJSONObject: restored).write(to: document, options: .atomic)
        let refreshed = try library.load()
        XCTAssertEqual(refreshed.cachedHeaders, 0)
        XCTAssertEqual(refreshed.entries.map(\.name), ["Restored copy"])
        XCTAssertEqual(try library.load().cachedHeaders, 1)
    }

    @MainActor
    func testTagEditsStayWithTheirProjectAndExistingCuesAcrossLaunches() throws {
        let store = AppStore(projectDirectory: folder)
        let a = try store.createProject(named: "A")
        var withTrack = store.project
        withTrack.tracks = [ShowTrack(durationFrames: 300)]
        try store.activateHandoff(withTrack, selection: withTrack.tracks[0].id)
        let old = try XCTUnwrap(store.addCue(kind: .video, frame: 10))
        let reordered = try store.updateTag(id: "video", name: "Camera", icon: .camera, color: .pink)
        let fresh = try XCTUnwrap(store.addCue(kind: .video, frame: 20))
        XCTAssertEqual(fresh.label, "Camera cue")
        XCTAssertEqual(old.label, "Video cue")
        let custom = try store.createTag(named: "Solos", icon: .mic, color: .orange)
        let marked = try XCTUnwrap(store.addCue(tag: custom, frame: 15))
        let edited = try store.updateTag(id: custom.id, name: "Vocals", icon: .headphones, color: .blue)
        XCTAssertThrowsError(try store.updateTag(id: custom.id, name: "camera", icon: .flag, color: .red))

        _ = try store.createProject(named: "B")
        XCTAssertEqual(store.project.tag(for: old), CueTag(kind: .video))
        XCTAssertTrue(store.project.customTags.isEmpty)
        let reopened = AppStore(projectDirectory: folder)
        try reopened.openProject(a)
        XCTAssertEqual(reopened.project.tag(for: old), reordered)
        XCTAssertEqual(reopened.project.tag(for: marked), edited)
        XCTAssertEqual(reopened.selectedTrack?.cues.map(\.id), [old.id, fresh.id, marked.id])
        let csv = try reopened.exportCSV()
        defer { try? files.removeItem(at: csv) }
        let text = try String(contentsOf: csv, encoding: .utf8)
        XCTAssertTrue(text.contains("\"Camera\",\"Video cue\""))
        XCTAssertTrue(text.contains("\"Vocals\",\"Solos cue\""))
    }
}
