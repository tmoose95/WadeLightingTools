import Foundation
import XCTest
@testable import CueCode

@MainActor
final class ProjectOrganizationTests: XCTestCase {
    private struct Device {
        let store: AppStore
        let player: PlaybackController
        let sync: ProjectHandoffSync
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func device(_ name: String, in root: URL) throws -> Device {
        let replica = root.appendingPathComponent("Replica", isDirectory: true)
        try FileManager.default.createDirectory(at: replica, withIntermediateDirectories: true)
        let suite = "ProjectOrganizationTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let transport = ICloudProjectTransport(localReplica: replica, defaults: defaults,
                                              localStateDirectory: root.appendingPathComponent(name + "-transfer"))
        let store = AppStore(projectDirectory: root.appendingPathComponent(name, isDirectory: true))
        let player = PlaybackController()
        let log = DebugLog(directory: root.appendingPathComponent(name + "-logs", isDirectory: true))
        let sync = ProjectHandoffSync(defaults: defaults, transport: transport, log: log)
        sync.attach(store: store, playback: player)
        addTeardownBlock { @MainActor in
            sync.setEnabled(false)
            try await log.flush()
            defaults.removePersistentDomain(forName: suite)
        }
        return Device(store: store, player: player, sync: sync)
    }

    func testPreFolderLibraryOpensUnfiledAndMovesPreserveTracksCuesAndMedia() throws {
        // Build 5 stored a version-1 document and a separate selection pointer,
        // without a library-organization file, folder IDs, or deleted IDs.
        struct PreviousEntry: Encodable {
            let id: UUID
            let name: String
            let createdAt: Date
            let updatedAt: Date
            let trackCount: Int
        }
        struct PreviousDocument: Encodable {
            let version = 1
            let entry: PreviousEntry
            let project: ShowProject
        }
        let root = try directory()
        let projects = root.appendingPathComponent("Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let track = ShowTrack(name: "Act I", durationFrames: 120, mediaFilename: "fixture.wav",
                              cues: [Cue(label: "Opening", frame: 42)])
        let project = ShowProject(name: "Existing show", tracks: [track])
        let entry = PreviousEntry(id: project.id, name: project.name, createdAt: Date(), updatedAt: Date(), trackCount: 1)
        let encoder = JSONEncoder()
        try encoder.encode(PreviousDocument(entry: entry, project: project))
            .write(to: projects.appendingPathComponent(project.id.uuidString + ".json"))
        let pointer = LocalProjectSelection(activeID: project.id, tracks: [project.id.uuidString: track.id])
        try encoder.encode(pointer).write(to: projects.appendingPathComponent("selection.json"))

        let store = AppStore(projectDirectory: root)
        XCTAssertEqual(store.selectedTrack, track)
        XCTAssertNil(store.organization.folderID(for: project.id))
        XCTAssertTrue(store.organization.folders.isEmpty)
        let media = store.mediaDirectory(for: project.id)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let source = media.appendingPathComponent("fixture.wav")
        let bytes = Data([1, 4, 9])
        try bytes.write(to: source)
        let tour = try store.createFolder(named: "Tour")
        let stage = try store.createFolder(named: "Stage")
        try store.moveProject(project.id, to: tour)
        let sibling = try store.createProject(named: "Preview", in: tour)
        try store.renameFolder(tour, to: "Tour 2027")
        XCTAssertEqual(store.organization.folderID(for: project.id), tour)
        XCTAssertEqual(store.organization.folderID(for: sibling), tour)
        XCTAssertEqual(store.activeProjectID, sibling)

        let reopened = AppStore(projectDirectory: root)
        XCTAssertEqual(reopened.organization.folders.first(where: { $0.id == tour })?.name, "Tour 2027")
        try reopened.moveProject(project.id, to: stage)
        try reopened.deleteFolder(tour)
        XCTAssertNil(reopened.organization.folderID(for: sibling))
        XCTAssertEqual(reopened.organization.folderID(for: project.id), stage)
        try reopened.moveProject(project.id, to: nil)
        try reopened.openProject(project.id)
        XCTAssertEqual(reopened.project, project)
        XCTAssertEqual(reopened.selectedTrackID, track.id)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(reopened.mediaURL(for: track))), bytes)
        XCTAssertFalse(AppStore(projectDirectory: root).organization.folders.contains { $0.id == tour })
    }

    func testDeleteInactiveActiveAndLastProjectsSurvivesRelaunchAndRejectsOldCopies() throws {
        let root = try directory()
        let store = AppStore(projectDirectory: root)
        let first = try store.createProject(named: "First")
        let second = try store.createProject(named: "Second")
        let remaining = try store.createProject(named: "Remaining")
        try store.openProject(second)
        let selected = ShowTrack(name: "Selected", durationFrames: 240)
        var secondDocument = store.project
        secondDocument.tracks = [selected]
        try store.activateHandoff(secondDocument, selection: selected.id)
        let staleStore = AppStore(projectDirectory: root)
        XCTAssertEqual(staleStore.activeProjectID, second)

        try store.deleteProject(first)
        XCTAssertEqual(store.activeProjectID, second)
        XCTAssertEqual(store.selectedTrackID, selected.id)
        try store.deleteProject(second)
        XCTAssertNil(store.activeProjectID)
        XCTAssertNil(store.selectedTrackID)
        XCTAssertEqual(store.projects.map(\.id), [remaining])
        XCTAssertThrowsError(try staleStore.openProject(second))
        XCTAssertThrowsError(try staleStore.cacheProject(secondDocument))
        XCTAssertNil(staleStore.activeProjectID)

        let afterDelete = AppStore(projectDirectory: root)
        XCTAssertNil(afterDelete.activeProjectID)
        XCTAssertEqual(afterDelete.organization.deletedProjectIDs, [first, second])
        XCTAssertThrowsError(try afterDelete.openProject(second))
        XCTAssertThrowsError(try afterDelete.activateHandoff(secondDocument, selection: selected.id))
        XCTAssertThrowsError(try afterDelete.cacheProject(secondDocument))
        try afterDelete.openProject(remaining)
        try afterDelete.deleteProject(remaining)
        let empty = AppStore(projectDirectory: root)
        XCTAssertFalse(empty.hasActiveProject)
        XCTAssertTrue(empty.projects.isEmpty)
        XCTAssertTrue(empty.organization.deletedProjectIDs.contains(remaining))
        let replacement = try empty.createProject(named: "Second")
        XCTAssertNotEqual(replacement, second)
        XCTAssertEqual(empty.projects.map(\.id), [replacement])
    }

    func testDeleteReclaimsOnlyOwnedCopiesAndFinishesInterruptedCleanupOnRelaunch() throws {
        let sandbox = try directory()
        let fm = FileManager.default
        let root = sandbox.appendingPathComponent("Device", isDirectory: true)
        let shared = root.appendingPathComponent("Media/shared.wav")
        let original = sandbox.appendingPathComponent("Files/shared.wav")
        func put(_ bytes: Data, at url: URL) throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)
        }
        let legacy = ShowProject(name: "Legacy", tracks: [ShowTrack(durationFrames: 20, mediaFilename: "shared.wav")])
        try put(Data([1]), at: shared)
        try put(Data([2]), at: original)
        try put(JSONEncoder().encode(legacy), at: root.appendingPathComponent("project.json"))
        let store = AppStore(projectDirectory: root)
        let gone = try store.createProject(named: "To remove")
        let keeper = try store.createProject(named: "Keep")
        let ownedFile = store.mediaDirectory(for: gone).appendingPathComponent("shared.wav")
        let keptFile = store.mediaDirectory(for: keeper).appendingPathComponent("shared.wav")
        try put(Data([3]), at: ownedFile)
        try put(Data([4]), at: keptFile)
        let checkpoint = root.appendingPathComponent("Handoff/" + gone.uuidString + "/checkpoint.json")
        try put(Data("test checkpoint".utf8), at: checkpoint)
        let document = root.appendingPathComponent("Projects/" + gone.uuidString + ".json")
        let header = root.appendingPathComponent("Projects/Headers/" + gone.uuidString + ".json")
        let previous = try Data(contentsOf: document)
        try store.deleteProject(gone)
        for file in [ownedFile, document, header, checkpoint] {
            XCTAssertFalse(fm.fileExists(atPath: file.path), file.lastPathComponent)
        }

        // Model a crash after saving the tombstone but before all disk cleanup.
        try put(previous, at: document)
        try put(Data([3]), at: ownedFile)
        try put(Data("test checkpoint".utf8), at: checkpoint)
        let restarted = AppStore(projectDirectory: root)
        XCTAssertNil(restarted.errorMessage)
        XCTAssertTrue(restarted.organization.deletedProjectIDs.contains(gone))
        XCTAssertFalse(restarted.projects.contains { $0.id == gone })
        for file in [ownedFile, document, checkpoint] {
            XCTAssertFalse(fm.fileExists(atPath: file.path), file.lastPathComponent)
        }
        try restarted.deleteProject(legacy.id)
        XCTAssertEqual(try Data(contentsOf: shared), Data([1]))
        XCTAssertEqual(try Data(contentsOf: original), Data([2]))
        XCTAssertEqual(try Data(contentsOf: keptFile), Data([4]))
        XCTAssertEqual(restarted.activeProjectID, keeper)
    }

    func testConflictingFolderRenamesAndMovesConvergeAcrossMergeOrderAndReplay() throws {
        let project = UUID(), a = UUID(), b = UUID(), c = UUID()
        var initial = ProjectOrganization()
        try initial.createFolder(id: a, named: "First")
        try initial.createFolder(id: b, named: "Second")
        try initial.createFolder(id: c, named: "Third")
        try initial.moveProject(project, to: a)
        var phone = initial, tablet = initial
        try phone.renameFolder(a, to: "Phone edit")
        try tablet.renameFolder(a, to: "Tablet edit")
        try phone.moveProject(project, to: b)
        try tablet.moveProject(project, to: c)
        let merged = try phone.merging(tablet)
        XCTAssertEqual(merged, try tablet.merging(phone))
        XCTAssertEqual(merged, try merged.merging(phone))
        XCTAssertTrue([b, c].contains(try XCTUnwrap(merged.folderID(for: project))))
        var later = merged
        try later.moveProject(project, to: nil)
        try later.renameFolder(a, to: "Final name")
        let restored = try JSONDecoder().decode(ProjectOrganization.self, from: JSONEncoder().encode(later))
        XCTAssertEqual(try restored.merging(merged), later)
        XCTAssertNil(restored.folderID(for: project))
        XCTAssertEqual(restored.folders.first { $0.id == a }?.name, "Final name")
    }

    func testOrganizationMetadataAcceptsOnlyScopedSnapshotsAndDeletionMarkers() {
        let root = URL(fileURLWithPath: "/var/mobile/TestCloud/Documents/CodeCues", isDirectory: true)
        let providerRoot = URL(fileURLWithPath: "/private" + root.path, isDirectory: true)
        let id = UUID()
        let marker = id.uuidString + ".cuecodedeleted"
        let snapshot = id.uuidString + ".cuecodeorganization"
        let expected = root.appendingPathComponent("Organization/" + snapshot)
        XCTAssertEqual(HandoffOrganizationFile.parse(url: expected, root: root), .snapshot(expected))
        let placeholder = providerRoot.appendingPathComponent("Organization/." + snapshot + ".icloud")
        XCTAssertEqual(HandoffOrganizationFile.parse(url: placeholder, root: root), .snapshot(expected))
        let deletion = providerRoot.appendingPathComponent("DeletedProjects/." + marker + ".icloud")
        XCTAssertEqual(HandoffOrganizationFile.parse(url: deletion, root: root), .deletion(id))
        let sibling = root.deletingLastPathComponent().appendingPathComponent("CodeCues-other/DeletedProjects/" + marker)
        for unrelated in [
            sibling, root.appendingPathComponent("Organization/" + marker),
            root.appendingPathComponent("DeletedProjects/" + snapshot),
            root.appendingPathComponent("DeletedProjects/nested/" + marker),
            root.appendingPathComponent("DeletedProjects/arbitrary.cuecodedeleted")
        ] {
            XCTAssertNil(HandoffOrganizationFile.parse(url: unrelated, root: root), unrelated.path)
        }
    }

    func testFolderOrganizationSyncsIncludingRemoteOnlyMoveAndConcurrentOfflineChanges() async throws {
        let root = try directory()
        let phone = try device("Phone", in: root)
        let tablet = try device("Tablet", in: root)
        let tour = try await phone.sync.createFolder(named: "Tour")
        let archive = try await phone.sync.createFolder(named: "Archive")
        try await phone.sync.createProject(named: "Opener", in: tour)
        let opener = try XCTUnwrap(phone.store.activeProjectID)
        try await phone.sync.createProject(named: "Encore", in: tour)
        let encore = try XCTUnwrap(phone.store.activeProjectID)
        phone.sync.setEnabled(true)
        try await phone.sync.synchronize()
        tablet.sync.setEnabled(true)
        await tablet.sync.refreshProjects()
        XCTAssertEqual(Set(tablet.sync.projects.map(\.id)), [opener, encore])
        XCTAssertEqual(tablet.store.organization.folderID(for: opener), tour)
        XCTAssertNil(tablet.store.activeProjectID)
        // Move a catalog-only project without changing the active workspace.
        try await tablet.sync.moveProject(encore, to: nil)
        XCTAssertNil(tablet.store.activeProjectID)
        try await tablet.sync.synchronize()
        await phone.sync.refreshProjects()
        XCTAssertNil(phone.store.organization.folderID(for: encore))

        try await tablet.sync.openProject(opener)
        phone.sync.setEnabled(false)
        tablet.sync.setEnabled(false)
        try await phone.sync.renameFolder(tour, to: "Tour schedule")
        try await tablet.sync.moveProject(opener, to: archive)
        phone.sync.setEnabled(true)
        try await phone.sync.synchronize()
        tablet.sync.setEnabled(true)
        try await tablet.sync.synchronize()
        await phone.sync.refreshProjects()
        for client in [phone, tablet] {
            XCTAssertEqual(client.store.organization.folders.first(where: { $0.id == tour })?.name, "Tour schedule")
            XCTAssertEqual(client.store.organization.folderID(for: opener), archive)
            XCTAssertNil(client.store.organization.folderID(for: encore))
        }
        // A disconnected rename of a subsequently deleted folder must not
        // recreate the folder or orphan its member project.
        tablet.sync.setEnabled(false)
        try await tablet.sync.renameFolder(archive, to: "Stale archive")
        try await phone.sync.deleteFolder(archive)
        try await phone.sync.synchronize()
        tablet.sync.setEnabled(true)
        try await tablet.sync.synchronize()
        await tablet.sync.refreshProjects()
        XCTAssertNil(tablet.store.organization.folderID(for: opener))
        XCTAssertFalse(tablet.store.organization.folders.contains { $0.id == archive })
        XCTAssertEqual(tablet.store.activeProjectID, opener)
        XCTAssertEqual(Set(tablet.sync.projects.map(\.id)), [opener, encore])
    }

    func testOfflineWriterAndLegacyHeadCannotRestoreDeletedProject() async throws {
        let root = try directory()
        let phone = try device("Phone", in: root)
        let tablet = try device("Tablet", in: root)
        try await phone.sync.createProject(named: "Removed rehearsal")
        let removed = try XCTUnwrap(phone.store.activeProjectID)
        let initial = phone.store.project
        try await phone.sync.createProject(named: "Independent rehearsal")
        let keeper = try XCTUnwrap(phone.store.activeProjectID)
        phone.sync.setEnabled(true)
        try await phone.sync.synchronize()
        tablet.sync.setEnabled(true)
        try await tablet.sync.openProject(removed)
        try await tablet.sync.synchronize()
        tablet.sync.setEnabled(false)
        try await tablet.sync.renameProject(removed, to: "Stale tablet edit")

        // Prepare an independent old writer's valid head while it is offline.
        let legacyReplica = root.appendingPathComponent("LegacyReplica", isDirectory: true)
        let legacyWriter = UUID(), revisionID = UUID()
        var staleProject = initial
        staleProject.name = "Older device"
        let manifest = try ProjectHandoff(project: staleProject, position: HandoffPosition(trackID: nil, frame: 0), deviceID: legacyWriter)
        let bytes = try JSONEncoder().encode(manifest)
        let isolatedTransport = ICloudProjectTransport(localReplica: legacyReplica)
        try await isolatedTransport.publish(revision: bytes, id: revisionID, projectID: removed, media: [],
                                            localMediaDirectory: root, deviceID: legacyWriter)
        let headPath = "Projects/" + removed.uuidString + "/Revisions/" + legacyWriter.uuidString + ".cuecoderevision"
        let disconnectedHead = try Data(contentsOf: legacyReplica.appendingPathComponent(headPath))

        try await phone.sync.deleteProject(removed)
        try await phone.sync.synchronize()
        XCTAssertEqual(phone.store.activeProjectID, keeper)
        tablet.sync.setEnabled(true)
        try await tablet.sync.synchronize()
        await tablet.sync.refreshProjects()
        XCTAssertNil(tablet.store.activeProjectID)
        XCTAssertNil(tablet.player.handoffPosition.trackID)
        XCTAssertEqual(tablet.sync.projects.map(\.id), [keeper])
        XCTAssertTrue(tablet.store.organization.deletedProjectIDs.contains(removed))

        let sharedReplica = root.appendingPathComponent("Replica", isDirectory: true)
        let currentTransport = ICloudProjectTransport(localReplica: sharedReplica)
        do {
            try await currentTransport.publish(revision: bytes, id: revisionID, projectID: removed, media: [],
                                               localMediaDirectory: root, deviceID: legacyWriter)
            XCTFail("The current transport accepted a deleted project's head")
        } catch ProjectOrganizationError.deletedProject { }
        // Deliver the disconnected file through the filesystem, as a client
        // predating tombstones would. A new installation must ignore it.
        let lateHead = sharedReplica.appendingPathComponent(headPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lateHead.path))
        try disconnectedHead.write(to: lateHead, options: .atomic)
        let newcomer = try device("Fresh", in: root)
        newcomer.sync.setEnabled(true)
        await newcomer.sync.refreshProjects()
        XCTAssertEqual(newcomer.sync.projects.map(\.id), [keeper])
        do {
            try await newcomer.sync.openProject(removed)
            XCTFail("A deleted project was reopened from an old head")
        } catch {
            XCTAssertNil(newcomer.store.activeProjectID)
        }
        XCTAssertFalse(newcomer.sync.projects.contains { $0.id == removed })
    }
}
