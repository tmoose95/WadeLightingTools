import Foundation
import XCTest
@testable import CueCode

final class ICloudProjectTransportTests: XCTestCase {
    private var directory: URL!
    private var replica: URL!
    private var phone: URL!
    private var tablet: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        replica = directory.appendingPathComponent("CueCode", isDirectory: true)
        phone = directory.appendingPathComponent("Phone", isDirectory: true)
        tablet = directory.appendingPathComponent("iPad", isDirectory: true)
        for folder in [replica!, phone!, tablet!] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    private func show() -> ShowProject {
        ShowProject(name: "Synthetic handoff test", tracks: [
            ShowTrack(name: "Fixture", durationFrames: 300, mediaFilename: "fixture.wav")
        ])
    }

    private func publish(_ handoff: ProjectHandoff, using transport: ICloudProjectTransport, from local: URL,
                         writer: UUID, revision: UUID = UUID()) async throws {
        try await transport.publish(revision: JSONEncoder().encode(handoff), id: revision,
                                    projectID: handoff.projectID, media: handoff.mediaFilenames,
                                    localMediaDirectory: local, deviceID: writer)
    }

    func testPhoneToTabletRestoresOriginalMediaAndBoundsRevisionsByWriter() async throws {
        let project = show(), writer = UUID(), other = UUID()
        let position = HandoffPosition(trackID: project.tracks[0].id, frame: 0)
        var first = try ProjectHandoff(project: project, position: position, deviceID: writer)
        var second = first
        let source = Data(repeating: 0x36, count: 2_100_000)
        try source.write(to: phone.appendingPathComponent("fixture.wav"))
        let one = ICloudProjectTransport(localReplica: replica)
        let two = ICloudProjectTransport(localReplica: replica)
        let rev = UUID()
        try await publish(first, using: one, from: phone, writer: writer, revision: rev)
        try await publish(first, using: one, from: phone, writer: writer, revision: rev)
        let ids = try await two.projectIDs()
        XCTAssertEqual(ids, [project.id])
        let initialHeads = try await two.readRevisions(projectID: project.id)
        XCTAssertEqual(initialHeads.count, 1)
        let uploading = try await two.uploadsPending(projectID: project.id, media: first.mediaFilenames)
        XCTAssertFalse(uploading)
        try await two.prepareMedia(first.mediaFilenames, projectID: project.id, in: tablet)
        XCTAssertEqual(try Data(contentsOf: tablet.appendingPathComponent("fixture.wav")), source)
        XCTAssertEqual(try Data(contentsOf: phone.appendingPathComponent("fixture.wav")), source)

        for frame in 1...8 {
            try first.update(project: project, position: HandoffPosition(trackID: project.tracks[0].id, frame: Int64(frame)),
                             deviceID: writer)
            try await publish(first, using: one, from: phone, writer: writer)
        }
        var edited = project
        edited.name = "Renamed on iPad"
        try second.update(project: edited, position: position, deviceID: other)
        // A peer that hasn't staged the old attachment can reuse its existing immutable blob.
        let freshMedia = directory.appendingPathComponent("NoLocalMedia")
        try await publish(second, using: two, from: freshMedia, writer: other)
        let data = try await two.readRevisions(projectID: project.id)
        XCTAssertEqual(data.count, 2)
        let heads = try data.map { try JSONDecoder().decode(ProjectHandoff.self, from: $0) }
        let merged = try heads[0].merging(heads[1])
        XCTAssertEqual(try merged.project.name, "Renamed on iPad")
        XCTAssertEqual(try merged.position.frame, 8)
        let blobs = replica.appendingPathComponent("Projects/\(project.id.uuidString)/Media")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: blobs.path).count, 1)
    }

    func testConcurrentPublishesToOneRestoredInstallationKeepBothEdits() async throws {
        let storeID = UUID(), editorA = UUID(), editorB = UUID()
        let project = ShowProject(name: "Source", tracks: [ShowTrack(name: "Track", durationFrames: 100)])
        let start = HandoffPosition(trackID: project.tracks[0].id, frame: 0)
        let original = try ProjectHandoff(project: project, position: start, deviceID: UUID())
        var a = original, b = original
        var renamed = project
        renamed.name = "Different title"
        try a.update(project: renamed, position: start, deviceID: editorA)
        try b.update(project: project, position: .init(trackID: start.trackID, frame: 9), deviceID: editorB)
        let folder = try XCTUnwrap(phone)
        let first = ICloudProjectTransport(localReplica: replica)
        let second = ICloudProjectTransport(localReplica: replica)
        let bytesA = try JSONEncoder().encode(a), bytesB = try JSONEncoder().encode(b)
        async let left: Void = first.publish(revision: bytesA, id: UUID(), projectID: project.id,
                                             media: [], localMediaDirectory: folder, deviceID: storeID)
        async let right: Void = second.publish(revision: bytesB, id: UUID(), projectID: project.id,
                                               media: [], localMediaDirectory: folder, deviceID: storeID)
        _ = try await (left, right)
        let data = try await first.readRevisions(projectID: project.id)
        XCTAssertEqual(data.count, 1)
        let head = try JSONDecoder().decode(ProjectHandoff.self, from: XCTUnwrap(data.first))
        XCTAssertEqual(try head.project.name, "Different title")
        XCTAssertEqual(try head.position.frame, 9)
    }

    func testFileCollisionPreservesBothOriginalsAndDoesNotPublishAHead() async throws {
        let project = show(), id = UUID()
        let head = try ProjectHandoff(project: project, position: .init(trackID: nil, frame: 0), deviceID: id)
        let transport = ICloudProjectTransport(localReplica: replica)
        let local = phone.appendingPathComponent("fixture.wav"), other = tablet.appendingPathComponent("fixture.wav")
        try Data([1, 2, 3]).write(to: local)
        try Data([3, 2, 1]).write(to: other)
        try await publish(head, using: transport, from: phone, writer: id)
        do {
            try await publish(head, using: transport, from: tablet, writer: UUID())
            XCTFail("Same local filename with different media must not overwrite the project attachment")
        } catch HandoffTransportError.mediaConflict { }
        do {
            try await transport.prepareMedia(["fixture.wav"], projectID: project.id, in: tablet)
            XCTFail("A conflicting original on the receiving device must survive")
        } catch HandoffTransportError.mediaConflict { }
        let heads = try await transport.readRevisions(projectID: project.id)
        XCTAssertEqual(heads.count, 1)
        XCTAssertEqual(try Data(contentsOf: local), Data([1, 2, 3]))
        XCTAssertEqual(try Data(contentsOf: other), Data([3, 2, 1]))
    }

    func testDamagedTransferOrAccountChangeCannotInstallPartialFiles() async throws {
        let project = show(), id = UUID()
        let head = try ProjectHandoff(project: project, position: .init(trackID: nil, frame: 0), deviceID: id)
        let transport = ICloudProjectTransport(localReplica: replica)
        try Data([5, 4, 3, 2]).write(to: phone.appendingPathComponent("fixture.wav"))
        do {
            try await transport.publish(revision: JSONEncoder().encode(head), id: UUID(), projectID: project.id,
                                        media: head.mediaFilenames, localMediaDirectory: phone, expectedAccountID: "prior-account")
            XCTFail("Account switch must stop publication")
        } catch HandoffTransportError.accountChanged { }
        let before = try await transport.projectIDs()
        XCTAssertTrue(before.isEmpty)
        try await publish(head, using: transport, from: phone, writer: id)
        let blobs = replica.appendingPathComponent("Projects/\(project.id.uuidString)/Media")
        let blob = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: blobs, includingPropertiesForKeys: nil).first)
        try Data([5, 4, 3, 8]).write(to: blob, options: .atomic)
        do {
            try await transport.prepareMedia(["fixture.wav"], projectID: project.id, in: tablet)
            XCTFail("Downloaded media must match its digest before appearing in the local media directory")
        } catch HandoffTransportError.corruptAttachment { }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tablet.path), [])
        do {
            try await transport.prepareMedia(["../outside"], projectID: project.id, in: tablet)
            XCTFail("Remote filenames cannot escape the local media directory")
        } catch HandoffTransportError.invalidMediaName { }
    }
    func testCatalogDisclosesTitlesWithoutReadingUnrelatedHeadsAndBuildFourStillOpens() async throws {
        let one = ICloudProjectTransport(localReplica: replica), writer = UUID()
        let two = one.transferWorker()
        var wanted = show()
        wanted.name = "Luces / Medellín 🎵"
        var unrelated = show()
        unrelated.name = "Other show"
        let current = try ProjectHandoff(project: wanted, position: .init(trackID: nil, frame: 0), deviceID: writer)
        let other = try ProjectHandoff(project: unrelated, position: .init(trackID: nil, frame: 0), deviceID: writer)
        try Data([1, 6, 8]).write(to: phone.appendingPathComponent("fixture.wav"))
        try await publish(current, using: one, from: phone, writer: writer)
        try await publish(other, using: one, from: phone, writer: writer)
        let folders = replica.appendingPathComponent("Projects")
        let otherFile = folders.appendingPathComponent("\(unrelated.id)/Revisions/\(writer.uuidString).cuecoderevision")
        try Data("unavailable unrelated head".utf8).write(to: otherFile, options: .atomic)
        let entries = try await two.catalog()
        XCTAssertEqual(entries.first { $0.projectID == wanted.id }?.name, wanted.name)
        XCTAssertEqual(entries.first { $0.projectID == unrelated.id }?.name, unrelated.name)
        // A build 4 publisher wrote the identical Head but had no metadata-only title marker.
        try FileManager.default.removeItem(at: folders.appendingPathComponent("\(wanted.id)/Catalog"))
        let legacy = try await two.catalog()
        XCTAssertNotNil(legacy.first { $0.projectID == wanted.id })
        XCTAssertNil(legacy.first { $0.projectID == wanted.id }?.name)
        let first = try await two.readLatest(projectID: wanted.id)
        let bytes = try XCTUnwrap(first.revisions?.first)
        XCTAssertEqual(try JSONDecoder().decode(ProjectHandoff.self, from: bytes).project.name, wanted.name)
        let idle = try await two.readLatest(projectID: wanted.id, since: first.version)
        XCTAssertNil(idle.revisions)
        XCTAssertEqual(idle.version, first.version)
        let staged = try FileManager.default.contentsOfDirectory(atPath: tablet.path)
        XCTAssertEqual(staged, [])
    }

    func testLiveCrossTransportChangeAndSelectedHeadVersionAdvance() async throws {
        let writer = UUID(), project = show()
        let selected = HandoffPosition(trackID: project.tracks.first?.id, frame: 1)
        var head = try ProjectHandoff(project: project, position: selected, deviceID: writer)
        let primary = ICloudProjectTransport(localReplica: replica)
        let writerTransport = primary.transferWorker()
        try Data([9, 8, 7]).write(to: phone.appendingPathComponent("fixture.wav"))
        try await publish(head, using: writerTransport, from: phone, writer: writer)
        let initial = try await primary.readLatest(projectID: project.id)
        let events = try await primary.changes()
        let changed = expectation(description: "Targeted cloud head update")
        let consumer = Task {
            for await affected in events where affected.contains(project.id) {
                changed.fulfill()
                break
            }
        }
        defer { consumer.cancel() }
        var renamed = project
        renamed.name = "New name"
        try head.update(project: renamed, position: .init(trackID: selected.trackID, frame: 19), deviceID: writer)
        try await publish(head, using: writerTransport, from: phone, writer: writer)
        await fulfillment(of: [changed], timeout: 5)
        let latest = try await primary.readLatest(projectID: project.id, since: initial.version)
        XCTAssertNotEqual(initial.version, latest.version)
        let bytes = try XCTUnwrap(latest.revisions?.first)
        XCTAssertEqual(try JSONDecoder().decode(ProjectHandoff.self, from: bytes).position.frame, 19)
        let entries = try await primary.catalog()
        XCTAssertEqual(entries.first?.name, renamed.name)
    }

    func testRestartReusesVerifiedFingerprintAndChecksSameSizeReplacements() async throws {
        let project = show(), id = UUID()
        let head = try ProjectHandoff(project: project, position: .init(trackID: nil, frame: 0), deviceID: id)
        let source = phone.appendingPathComponent("fixture.wav")
        let bytes = Data(repeating: 0x42, count: 1_100_000)
        try bytes.write(to: source)
        let publisher = ICloudProjectTransport(localReplica: replica)
        try await publish(head, using: publisher, from: phone, writer: id)
        let restarted = ICloudProjectTransport(localReplica: replica)
        try await publish(head, using: restarted, from: phone, writer: id)
        let hashCount = await restarted.mediaHashPasses
        XCTAssertEqual(hashCount, 0)
        try await restarted.prepareMedia(["fixture.wav"], projectID: project.id, in: tablet)
        let receiver = restarted.transferWorker()
        try await receiver.prepareMedia(["fixture.wav"], projectID: project.id, in: tablet)
        let receiverHashes = await receiver.mediaHashPasses
        XCTAssertEqual(receiverHashes, 0)
        let modified = try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        try Data(repeating: 0x43, count: bytes.count).write(to: source, options: .atomic)
        if let modified { try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: source.path) }
        do {
            try await publish(head, using: restarted, from: phone, writer: id)
            XCTFail("An equal length and modification date must not hide changed media.")
        } catch HandoffTransportError.mediaConflict { }
        let destination = tablet.appendingPathComponent("fixture.wav")
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
    }

    func testNewHeadAppearsBeforeBlobAndInterruptedOriginRetriesAnAlreadyPublishedRevision() async throws {
        let project = show(), device = UUID()
        let initial = try ProjectHandoff(project: project, position: .init(trackID: project.tracks.first?.id, frame: 8),
                                         deviceID: device)
        let bytes = Data(repeating: 0x74, count: 2_097_299)
        let source = phone.appendingPathComponent("fixture.wav")
        try bytes.write(to: source)
        let publisherState = directory.appendingPathComponent("PhoneAppSupport")
        let receiverState = directory.appendingPathComponent("TabletAppSupport")
        let origin = ICloudProjectTransport(localReplica: replica, localStateDirectory: publisherState)
        let receiver = ICloudProjectTransport(localReplica: replica, localStateDirectory: receiverState)
        try await origin.publishMetadata(revision: JSONEncoder().encode(initial), id: UUID(), projectID: project.id,
                                         media: initial.mediaFilenames, localMediaDirectory: phone, deviceID: device)
        let early = try await receiver.readLatest(projectID: project.id)
        let earlyManifest = try JSONDecoder().decode(ProjectHandoff.self, from: XCTUnwrap(early.revisions?.first))
        XCTAssertEqual(try earlyManifest.project.name, project.name)
        XCTAssertEqual(try earlyManifest.position.frame, 8)
        let catalogue = try await receiver.catalog()
        XCTAssertEqual(catalogue.first?.name, project.name)
        let sourceQueued = try await origin.hasPendingUploads(projectID: project.id)
        XCTAssertTrue(sourceQueued)
        let awaitingBytes = try await receiver.uploadsPending(projectID: project.id, media: initial.mediaFilenames)
        XCTAssertTrue(awaitingBytes)
        do {
            try await receiver.prepareMedia(initial.mediaFilenames, projectID: project.id, in: tablet)
            XCTFail("An announced, pending attachment cannot become a playable local file")
        } catch HandoffTransportError.downloadPending { }
        let destination = tablet.appendingPathComponent("fixture.wav")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))

        let restarted = ICloudProjectTransport(localReplica: replica, localStateDirectory: publisherState)
        // Cancel once, then restore an unavailable source: neither failure can discard the outbox.
        let canceled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await restarted.resumePendingUploads(projectID: project.id, localMediaDirectory: phone)
        }
        do { try await canceled.value; XCTFail("Cancellation must keep the job") } catch is CancellationError { }
        let away = directory.appendingPathComponent("temporarily-unavailable.wav")
        try FileManager.default.moveItem(at: source, to: away)
        do {
            try await restarted.resumePendingUploads(projectID: project.id, localMediaDirectory: phone)
            XCTFail("A missing original cannot be acknowledged")
        } catch HandoffTransportError.mediaMissing { }
        let retained = try await restarted.hasPendingUploads(projectID: project.id)
        XCTAssertTrue(retained)
        try FileManager.default.moveItem(at: away, to: source)
        try await restarted.resumePendingUploads(projectID: project.id, localMediaDirectory: phone,
                                                 prioritizing: ["fixture.wav"])
        let clear = try await restarted.hasPendingUploads(projectID: project.id)
        XCTAssertFalse(clear)
        try await receiver.prepareMedia(initial.mediaFilenames, projectID: project.id, in: tablet)
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
        let sameHead = try await receiver.readLatest(projectID: project.id, since: early.version)
        XCTAssertNil(sameHead.revisions)
    }

}
