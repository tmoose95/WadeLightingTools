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
}
