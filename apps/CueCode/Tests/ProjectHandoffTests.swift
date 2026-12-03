import XCTest
@testable import CueCodeCore

final class ProjectHandoffTests: XCTestCase {
    private let first = UUID(), second = UUID(), third = UUID()

    private func fixture() -> ShowProject {
        ShowProject(name: "Programming", tracks: [
            ShowTrack(name: "Track A", durationFrames: 300, mediaFilename: "synthetic.wav",
                      cues: [Cue(number: "1", label: "First", frame: 45)])
        ])
    }

    private func resume(_ project: ShowProject, at frame: Int64 = 0) -> HandoffPosition {
        HandoffPosition(trackID: project.tracks.first?.id, frame: frame)
    }

    func testSchemaTwoProjectSurvivesRoundTripAndAnUnchangedUpdate() throws {
        let initial = fixture()
        let legacy = try JSONDecoder().decode(ShowProject.self, from: JSONEncoder().encode(initial))
        let original = try ProjectHandoff(project: legacy, position: resume(legacy, at: 400), deviceID: first)
        var copy = try JSONDecoder().decode(ProjectHandoff.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(try copy.project, initial)
        XCTAssertEqual(try copy.position, resume(initial, at: 300))
        XCTAssertEqual(copy.mediaFilenames, ["synthetic.wav"])
        try copy.update(project: initial, position: resume(initial, at: 300), deviceID: second)
        XCTAssertEqual(copy, original)
        XCTAssertEqual(try copy.merging(original), copy)
    }

    func testOfflineRenamesCueEditsAndResumeMergeAcrossThreeDevicesInAnyOrder() throws {
        let base = fixture()
        let initial = try ProjectHandoff(project: base, position: resume(base), deviceID: first)
        var a = initial, b = initial, c = initial
        var aProject = base, bProject = base, cProject = base
        aProject.name = "New project title"
        aProject.tracks[0].cues[0].note = "Warm"
        bProject.tracks[0].cues[0].label = "Intro"
        cProject.tracks[0].name = "New track title"
        try a.update(project: aProject, position: resume(base), deviceID: first)
        try b.update(project: bProject, position: resume(base, at: 64), deviceID: second)
        try c.update(project: cProject, position: resume(base), deviceID: third)
        let joined = try a.merging(b).merging(c)
        XCTAssertEqual(joined, try c.merging(a).merging(b))
        XCTAssertEqual(joined, try joined.merging(initial))
        XCTAssertEqual(joined.conflictCount, 0)
        let project = try joined.project
        XCTAssertEqual(project.name, "New project title")
        XCTAssertEqual(project.tracks[0].name, "New track title")
        XCTAssertEqual(project.tracks[0].cues[0].label, "Intro")
        XCTAssertEqual(project.tracks[0].cues[0].note, "Warm")
        XCTAssertEqual(try joined.position, resume(base, at: 64))
    }

    func testSameFieldConflictRetainsBothAlternativesUntilExplicitResolution() throws {
        let base = fixture()
        let original = try ProjectHandoff(project: base, position: resume(base), deviceID: first)
        var a = original, b = original
        var aProject = base, bProject = base
        aProject.tracks[0].cues[0].label = "Blue"
        bProject.tracks[0].cues[0].label = "Amber"
        try a.update(project: aProject, position: resume(base), deviceID: first)
        try b.update(project: bProject, position: resume(base), deviceID: second)
        var joined = try a.merging(b)
        let conflict = try XCTUnwrap(joined.conflicts.first)
        XCTAssertEqual(joined.conflictCount, 1)
        XCTAssertEqual(conflict.field, "label")
        let values = try conflict.alternatives.map { try JSONDecoder().decode(String.self, from: $0.value) }
        XCTAssertEqual(Set(values), ["Blue", "Amber"])
        let keep = try XCTUnwrap(conflict.alternatives.first(where: { $0.version.deviceID == second }))
        try joined.resolve(row: conflict.row, field: conflict.field, choosing: keep.version, deviceID: third)
        XCTAssertEqual(try joined.project.tracks[0].cues[0].label, "Amber")
        XCTAssertEqual(joined.conflictCount, 0)
        XCTAssertEqual(try joined.merging(a), joined)
        XCTAssertEqual(try joined.merging(b), joined)
    }

    func testOfflineTrackDeletionKeepsConcurrentChildAndSequentialDeletionStaysDeleted() throws {
        let base = fixture()
        let original = try ProjectHandoff(project: base, position: resume(base), deviceID: first)
        var deleting = original, editing = original
        var removed = base, updated = base
        removed.tracks = []
        updated.tracks[0].cues[0].note = "A new edit"
        try deleting.update(project: removed, position: resume(removed), deviceID: first)
        try editing.update(project: updated, position: resume(updated), deviceID: second)
        XCTAssertEqual(try deleting.merging(original).project.tracks, [])
        var joined = try editing.merging(deleting)
        XCTAssertEqual(try joined.project.tracks[0].cues[0].note, "A new edit")
        try joined.update(project: removed, position: resume(removed), deviceID: second)
        XCTAssertEqual(try joined.merging(editing).project.tracks, [])
        XCTAssertEqual(try joined.merging(deleting).project.tracks, [])
    }

    func testIndependentlyCreatedSameNamedTagsKeepBothIDsAndCueAssignments() throws {
        let base = fixture()
        let original = try ProjectHandoff(project: base, position: resume(base), deviceID: first)
        var a = original, b = original
        var aProject = base, bProject = base
        let leftTag = try aProject.addCustomTag(named: "Media")
        let rightTag = try bProject.addCustomTag(named: "media")
        var left = Cue(label: "Screen", frame: 30), right = Cue(label: "Camera", frame: 60)
        left.assign(tag: leftTag); right.assign(tag: rightTag)
        aProject.tracks[0].cues.append(left); bProject.tracks[0].cues.append(right)
        try a.update(project: aProject, position: resume(base), deviceID: first)
        try b.update(project: bProject, position: resume(base), deviceID: second)
        let merged = try a.merging(b)
        let project = try merged.project
        XCTAssertEqual(Set(project.customTags.map(\.id)), [leftTag.id, rightTag.id])
        XCTAssertEqual(Set(project.customTags.map { $0.displayName.lowercased() }), ["media", "media (2)"])
        XCTAssertEqual(project.tracks[0].cues.count, 3)
        XCTAssertEqual(project.tracks[0].cues.first(where: { $0.id == left.id })?.customTagID, leftTag.id)
        XCTAssertEqual(project.tracks[0].cues.first(where: { $0.id == right.id })?.customTagID, rightTag.id)
        XCTAssertEqual(try b.merging(a), merged)
    }

    func testDifferentProjectAndForkedDeviceRevisionDoNotOverwriteInputs() throws {
        let initial = fixture(), other = fixture()
        let base = try ProjectHandoff(project: initial, position: resume(initial), deviceID: first)
        let separate = try ProjectHandoff(project: other, position: resume(other), deviceID: second)
        XCTAssertThrowsError(try base.merging(separate))
        var a = base, b = base, p = initial
        p.name = "Revision A"
        try a.update(project: p, position: resume(initial), deviceID: first)
        p.name = "Revision B"
        try b.update(project: p, position: resume(initial), deviceID: first)
        XCTAssertThrowsError(try a.merging(b))
        XCTAssertEqual(try a.project.name, "Revision A")
        XCTAssertEqual(try b.project.name, "Revision B")
    }

    func testChangedFrameRateAndOfflinePreRollCueRemainAtTheSameTime() throws {
        var base = fixture()
        base.tracks[0].preRollEnabled = true
        base.tracks[0].preRollFrames = 90
        let original = try ProjectHandoff(project: base, position: resume(base), deviceID: first)
        var changing = original, marking = original, newRate = base, newCue = base
        newRate.tracks[0].rate = .fps24
        newRate.tracks[0].durationFrames = 240
        newRate.tracks[0].cues[0].frame = 36
        newRate.tracks[0].preRollEnabled = false
        newRate.tracks[0].preRollFrames = 0
        let cue = Cue(label: "Pre-roll cue", frame: -60)
        newCue.tracks[0].cues.append(cue)
        try changing.update(project: newRate, position: resume(newRate), deviceID: first)
        try marking.update(project: newCue, position: resume(newCue), deviceID: second)
        let merged = try changing.merging(marking).project
        XCTAssertEqual(merged.tracks[0].rate, .fps24)
        XCTAssertEqual(merged.tracks[0].cues.first(where: { $0.id == cue.id })?.frame, -48)
        XCTAssertEqual(merged.tracks[0].configuredPreRollFrames, 48)
    }
}
