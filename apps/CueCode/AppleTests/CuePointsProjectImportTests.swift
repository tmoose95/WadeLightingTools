import AVFoundation
import XCTest
@testable import CueCode

final class CuePointsProjectImportTests: XCTestCase {
    private var root: URL!
    private var library: URL!
    private var source: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        library = root.appendingPathComponent("Library")
        source = root.appendingPathComponent("Files")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func audio(_ name: String, frames: Int, recorded: Bool = false) throws -> URL {
        let url = source.appendingPathComponent(name + ".caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = buffer.frameCapacity
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for frame in 0..<frames {
            channels[0][frame] = Float(0.3 * sin(Double(frame) * 2 * .pi * 317 / 48_000))
            channels[1][frame] = 0
        }
        if recorded { cc_ltc_render(channels[1], frames, 0, 48_000, 25, 25 * 7_200, 0.7) }
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        try AVAudioFile(forWriting: url, settings: settings).write(from: buffer)
        return url
    }

    @MainActor
    private func show(_ store: AppStore) async throws -> ShowProject {
        let csv = source.appendingPathComponent("Cue list.csv")
        try Data("""
        Track,Type,Position,Cue No,Label,Fade,Notes
        First,LX,01:00:01:00,1,House out,2,Stand by
        Second,Video,02:00:01:00,2,Roll,0,Go
        """.utf8).write(to: csv)
        let doc = try await store.readCuePointsFile(csv)
        var timings: [Int: CuePointsTrackTiming] = [:]
        for track in doc.tracks {
            timings[track.id] = CuePointsTrackTiming(rate: track.name == "First" ? .fps24 : .fps25,
                musicStart: track.name == "First" ? "01:00:00:00" : "02:00:00:00")
        }
        return try doc.makeProject(named: "Imported show", timings: timings)
    }

    @MainActor
    func testImportStagesMediaAndKeepsUnmatchedCuesEditableOnRelaunch() async throws {
        let store = AppStore(projectDirectory: library)
        let folder = try store.createFolder(named: "Tour")
        let prior = try store.createProject(named: "Previous")
        let firstSource = try audio("First", frames: 96_000)
        let project = try await show(store)
        let notices = try await store.importCuePoints(project, in: folder, mediaFolder: source)
        XCTAssertTrue(notices.isEmpty)
        let id = try XCTUnwrap(store.activeProjectID)
        XCTAssertNotEqual(id, prior)
        XCTAssertEqual(store.projects.count, 2)
        let reopened = AppStore(projectDirectory: library)
        XCTAssertEqual(reopened.activeProjectID, id)
        XCTAssertEqual(reopened.organization.folderID(for: id), folder)
        XCTAssertEqual(reopened.project.tracks.count, 2)
        let linked = reopened.project.tracks[0]
        XCTAssertEqual(linked.rate, .fps24)
        XCTAssertEqual(linked.durationFrames, 48)
        XCTAssertEqual(linked.cues, project.tracks[0].cues)
        let copied = try XCTUnwrap(reopened.mediaURL(for: linked))
        XCTAssertNotEqual(copied, firstSource)
        XCTAssertEqual(try Data(contentsOf: copied), try Data(contentsOf: firstSource))
        XCTAssertNil(reopened.project.tracks[1].mediaFilename)
        XCTAssertEqual(reopened.project.tracks[1].cues, project.tracks[1].cues)
        let outbound = try reopened.exportCuePointsCSV()
        let single = try reopened.exportCuePointsCSV(trackID: project.tracks[1].id)
        let again = try reopened.exportCuePointsCSV()
        XCTAssertNotEqual(outbound, again)
        XCTAssertNotEqual(outbound, single)
        let all = try await reopened.readCuePointsFile(outbound)
        let only = try await reopened.readCuePointsFile(single)
        XCTAssertEqual(all.tracks.map(\.name), ["First", "Second"])
        XCTAssertEqual(only.tracks.map(\.name), ["Second"])
    }

    @MainActor
    func testBatchRejectsShortSecondFileWithoutSavingProjectOrChangingSelection() async throws {
        let store = AppStore(projectDirectory: library)
        let prior = try store.createProject(named: "Previous")
        let first = try audio("First", frames: 96_000)
        _ = try audio("Second", frames: 12_000)
        let expected = try Data(contentsOf: first)
        let project = try await show(store)
        do {
            _ = try await store.importCuePoints(project, mediaFolder: source)
            XCTFail("Import accepted a file shorter than a cue.")
        } catch CuePointsImportError.tooShort(let track, _, _) { XCTAssertEqual(track, "Second") }
        let reopened = AppStore(projectDirectory: library)
        XCTAssertEqual(reopened.activeProjectID, prior)
        XCTAssertEqual(reopened.projects.map(\.id), [prior])
        XCTAssertEqual(try Data(contentsOf: first), expected)
        XCTAssertFalse(store.isImporting)
    }

    @MainActor
    func testLaunchRollsBackAnInterruptedImportBeforeOpeningSelection() throws {
        let store = AppStore(projectDirectory: library)
        let prior = try store.createProject(named: "Existing")
        let tour = try store.createFolder(named: "Tour")
        let pending = UUID()
        let disk = LocalProjectLibrary(root: library)
        let previous = try disk.load().selection
        let journal = library.appendingPathComponent("Projects/pending-cuepoints-import.json")
        struct Journal: Codable { let id: UUID; let previous: LocalProjectSelection }
        try JSONEncoder().encode(Journal(id: pending, previous: previous)).write(to: journal)
        _ = try disk.moveProject(pending, to: tour)
        var interrupted = previous
        interrupted.activeID = pending
        try disk.select(interrupted)
        let partial = library.appendingPathComponent("Handoff/" + pending.uuidString + "/Media/partial.wav")
        try FileManager.default.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1, 2]).write(to: partial)

        let recovered = AppStore(projectDirectory: library)
        XCTAssertFalse(recovered.needsRecovery)
        XCTAssertEqual(recovered.activeProjectID, prior)
        XCTAssertEqual(recovered.projects.map(\.id), [prior])
        XCTAssertNil(recovered.organization.folderID(for: pending))
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    }

    @MainActor
    func testRelinkIsAtomicAndConflictingStripeCannotPlayAsMusic() async throws {
        let store = AppStore(projectDirectory: library)
        let project = try await show(store)
        _ = try await store.importCuePoints(project)
        var endMarker = try XCTUnwrap(store.project.tracks[0].cues.first)
        endMarker.frame = 36
        store.updateCue(endMarker)
        let original = store.project.tracks[0]
        XCTAssertEqual(original.durationFrames, 36)
        let outgoing = try store.exportCuePointsCSV(trackID: original.id)
        let moved = try await store.readCuePointsFile(outgoing)
        XCTAssertEqual(moved.tracks.first?.firstPosition, "01:00:01:12")
        let striped = try audio("Recorded", frames: 96_000, recorded: true)
        let linked = try await store.linkCuePointsMedia(url: striped, to: original.id)
        XCTAssertNotNil(linked.notice)
        XCTAssertEqual(linked.track.audioRouting.sourceStripe, .right)
        XCTAssertFalse(linked.track.audioRouting.generatorEnabled)
        XCTAssertEqual(linked.track.audioRouting.channels, [.audioLeft, .mute])
        XCTAssertEqual(linked.track.rate, original.rate)
        XCTAssertEqual(linked.track.timecodeStartFrames, original.timecodeStartFrames)
        XCTAssertEqual(linked.track.cues, original.cues)
        let mediaDirectory = store.mediaDirectory(for: store.project.id)
        let before = try FileManager.default.contentsOfDirectory(atPath: mediaDirectory.path)
        let short = try audio("Short", frames: 60_000)
        do {
            _ = try await store.linkCuePointsMedia(url: short, to: original.id)
            XCTFail("An invalid replacement changed an existing linked track.")
        } catch CuePointsImportError.tooShort { }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mediaDirectory.path), before)
        let reopened = AppStore(projectDirectory: library)
        XCTAssertEqual(reopened.project.tracks.count, 2)
        XCTAssertEqual(reopened.project.tracks[0], linked.track)
        XCTAssertNotNil(reopened.mediaURL(for: linked.track))
    }
    @MainActor
    func testEditorPreservesEmptyAndPaddedCSVFieldsThroughSaveReopenAndExport() async throws {
        let store = AppStore(projectDirectory: library)
        let csv = """
        Track,Type,Position,Cue No,Label,Fade,Notes
        Track,LX,23:59:59:10,,,0,first
        Track,LX,23:59:59:05,"  LX 09A ","  House lights  ",2,second
        """
        let doc = try CuePointsCSV.parse(Data(csv.utf8))
        let timing = CuePointsTrackTiming(rate: .fps25, musicStart: "23:59:59:00", preRollSeconds: 2)
        let candidate = try doc.makeProject(named: "Cue text", timings: [0: timing])
        _ = try await store.importCuePoints(candidate)
        let track = try XCTUnwrap(store.selectedTrack)
        XCTAssertNil(track.mediaFilename)
        XCTAssertEqual(track.durationFrames, 10)
        var first = CueEditorDraft(track: track, cue: track.cues[0])
        first.note = "Updated note"
        first.timecode = "23:59:57:00"
        XCTAssertEqual(try first.editedCue(in: track, tags: store.project.availableTags).frame, -50)
        first.timecode = "00:00:02:12"
        var bounded = track
        bounded.mediaFilename = "synthetic.wav"
        XCTAssertThrowsError(try first.editedCue(in: bounded, tags: store.project.availableTags))
        store.updateCue(try first.editedCue(in: track, tags: store.project.availableTags))
        var second = CueEditorDraft(track: track, cue: track.cues[1])
        second.note = "Second edit"
        store.updateCue(try second.editedCue(in: track, tags: store.project.availableTags))
        XCTAssertNil(store.errorMessage)

        let reopened = AppStore(projectDirectory: library)
        let saved = try XCTUnwrap(reopened.selectedTrack)
        XCTAssertEqual(saved.durationFrames, 87)
        XCTAssertEqual(saved.cues[0].frame, 87)
        XCTAssertEqual(saved.cues[0].note, "Updated note")
        XCTAssertEqual(saved.cues[0].number, "")
        XCTAssertEqual(saved.cues[0].label, "")
        XCTAssertEqual(saved.cues[1].number, "  LX 09A ")
        XCTAssertEqual(saved.cues[1].label, "  House lights  ")
        let exported = try CuePointsCSV.parse(Data(contentsOf: reopened.exportCuePointsCSV(trackID: saved.id)))
        let roundTrip = try exported.makeProject(named: "Review", timings: [0: timing])
        XCTAssertEqual(roundTrip.tracks[0].cues.map(\.number), saved.cues.map(\.number))
        XCTAssertEqual(roundTrip.tracks[0].cues.map(\.label), saved.cues.map(\.label))
        XCTAssertEqual(roundTrip.tracks[0].cues.map(\.note), saved.cues.map(\.note))
        XCTAssertEqual(roundTrip.tracks[0].cues.map(\.frame), saved.cues.map(\.frame))

        var native = CueEditorDraft(track: track, cue: Cue(label: "", frame: 0))
        XCTAssertThrowsError(try native.editedCue(in: track, tags: reopened.project.availableTags))
        native.label = "  Native label  "
        native.number = "  10  "
        let edited = try native.editedCue(in: track, tags: reopened.project.availableTags)
        XCTAssertEqual(edited.number, "10")
        XCTAssertEqual(edited.label, "Native label")
    }

}
