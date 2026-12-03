import XCTest
@testable import CueCodeCore

final class CuePointsCSVTests: XCTestCase {
    private let generic = "\"Track\",\"Type\",\"Position\",\"Cue No\",\"Label\",\"Fade\",\"Notes\""
    private let fixture = [
        "\"Interop A\",\"Lighting\",\"01:00:01:02\",\"1\",\"\",\"0\",\"\"",
        "\"Interop B\",\"Audio\",\"02:00:00:00\",\"2\",\"\",\"0\",\"\""
    ]
    private let full = "Track Number,Track Name,Track FPS,Marker Type,Marker Type HEX Color,Cue Point Position,Cue Point Label,Cue Point Fade Time,Cue Point OutFade Time,Cue Point Split Fade Time,Cue Point Lighting Cuelist ID,Cue Point Lighting Cuelist Name,Cue Point Lighting Cue Number,Export UID,Cue Point Notes,Vendor Add-on"

    private func parse(_ lines: [String]) throws -> CuePointsDocument {
        try CuePointsCSV.parse(Data(lines.joined(separator: "\r\n").utf8))
    }

    private func timing(_ rate: FrameRate = .fps25, _ start: String = "00:00:00:00", _ roll: Int = 0) -> CuePointsTrackTiming {
        CuePointsTrackTiming(rate: rate, musicStart: start, preRollSeconds: roll)
    }

    func testGenuineGenericPreviewRequiresExplicitTimingAndExportsOriginalRows() throws {
        let document = try parse([generic] + fixture)
        XCTAssertEqual(document.tracks.map(\.name), ["Interop A", "Interop B"])
        XCTAssertEqual(document.markerTypes, ["Lighting", "Audio"])
        XCTAssertEqual(document.cueCount, 2)
        XCTAssertNil(document.tracks[0].rate)
        XCTAssertNil(document.tracks[1].trackNumber)
        XCTAssertEqual(document.tracks[0].firstPosition, "01:00:01:02")
        XCTAssertThrowsError(try document.makeProject(named: "Preview", timings: [0: timing()]))
        let project = try document.makeProject(named: "Preview", timings: [
            0: timing(.fps25, "01:00:00:00"), 1: timing(.fps25, "02:00:00:00")
        ])
        XCTAssertEqual(project.tracks.map(\.durationFrames), [27, 0])
        XCTAssertTrue(project.tracks.allSatisfy { $0.mediaFilename == nil })
        XCTAssertEqual(try CuePointsCSV.export(project: project), ([generic] + fixture).joined(separator: "\r\n") + "\r\n")
        XCTAssertEqual(try CuePointsCSV.export(project: project, trackID: project.tracks[1].id),
                       [generic, fixture[1], ""].joined(separator: "\r\n"))
        XCTAssertThrowsError(try CuePointsCSV.export(project: project, trackID: UUID()))
    }

    func testQuotedFieldsBOMMidnightPreRollStableOrderAndExactText() throws {
        let rows = [
            "\u{feff}" + generic,
            "\"Night\",\"Lighting\",\"23:59:57:00\",\"001.0\",\"Q, \"\"one\"\"\",\"2/5\",\"line 1\r\n🎵 line 2\"",
            "\"Night\",\"Lighting\",\"00:00:00:01\",\"0002\",\"=test\",\"\",\"notes\"",
            "\"Night\",\"Lighting\",\"00:00:00:01\",\"02b\",\"second\",\"\",\"\""
        ]
        let document = try parse(rows)
        let chosen = [0: timing(.fps25, "00:00:00:00", 3)]
        let project = try document.makeProject(named: "Night", timings: chosen)
        let cues = project.tracks[0].cues
        XCTAssertEqual(cues.map(\.frame), [-75, 1, 1])
        XCTAssertEqual(cues.map(\.number), ["001.0", "0002", "02b"])
        XCTAssertEqual(cues[0].label, "Q, \"one\"")
        XCTAssertEqual(cues[0].note, "line 1\r\n🎵 line 2")
        let exported = try CuePointsCSV.export(project: project)
        XCTAssertEqual(exported, ([generic] + rows.dropFirst()).joined(separator: "\r\n") + "\r\n")
        let wrapped = try document.makeProject(named: "Night", timings: [0: timing(.fps25, "23:59:56:00")])
        XCTAssertEqual(wrapped.tracks[0].cues.map(\.frame), [25, 101, 101])
    }

    func testFullExportPreservesFieldsThroughCloudMergeAndEdits() throws {
        let lines = [
            full,
            "01,Same,25 fps,Effects,#12ab34,10:00:01:02,Fog,1,3,1/3,02,FX,001.20,0006,notes,opaque",
            "02,Same,30,Lighting,#ffaa00,12:00:00:00,Go,0,0,0,01,LX,2,0010,other,more"
        ]
        let document = try parse(lines)
        XCTAssertEqual(document.tracks.map(\.trackNumber), ["01", "02"])
        XCTAssertEqual(document.tracks.map(\.rate), [.fps25, .fps30])
        let clocks = [0: timing(.fps25, "10:00:00:00"), 1: timing(.fps30, "12:00:00:00")]
        let project = try document.makeProject(named: "Full", timings: clocks)
        XCTAssertEqual(project.customTags.map(\.displayName), ["Effects"])
        let device = UUID(), remote = UUID()
        let resume = HandoffPosition(trackID: project.tracks[0].id, frame: 0)
        let base = try ProjectHandoff(project: project, position: resume, deviceID: device)
        var left = base, right = base, localProject = project, remoteProject = project
        localProject.tracks[0].cues[0].label = "Changed"
        remoteProject.tracks[0].cues[0].note = "New note"
        _ = try remoteProject.updateTag(id: project.customTags[0].id, name: "FX Edited", icon: .bolt, color: .red)
        try left.update(project: localProject, position: resume, deviceID: device)
        try right.update(project: remoteProject, position: resume, deviceID: remote)
        let cloud = try JSONDecoder().decode(ProjectHandoff.self, from: JSONEncoder().encode(left.merging(right)))
        let materialized = try cloud.project
        let local = try JSONDecoder().decode(ShowProject.self, from: JSONEncoder().encode(materialized))
        XCTAssertEqual(local, materialized)
        let text = try CuePointsCSV.export(project: local)
        XCTAssertTrue(text.contains("\"01\",\"Same\",\"25 fps\",\"FX Edited\",\"#12ab34\",\"10:00:01:02\",\"Changed\",\"1\",\"3\",\"1/3\",\"02\",\"FX\",\"001.20\",\"0006\",\"New note\",\"opaque\""))
        let reread = try CuePointsCSV.parse(Data(text.utf8)).makeProject(named: "Reimport", timings: clocks)
        XCTAssertEqual(reread.tracks.map(\.name), ["Same", "Same"])
        XCTAssertEqual(reread.tracks[0].cues[0].frame, 27)
        XCTAssertEqual(reread.tracks[1].rate, .fps30)
    }

    func testRejectsMalformedCSVUnknownRatesAndConflictingTrackIdentity() throws {
        let short = "Track,Type,Position,Cue No,Label,Track FPS,Track Number"
        let valid = "One,Lighting,01:00:00:10,1,Test,25,1"
        for rate in ["23.976", "29.97", "30 DF", "24/25", "60", "25x"] {
            XCTAssertThrowsError(try parse([short, "One,Lighting,01:00:00:10,1,Test,\(rate),1"]), rate)
        }
        for rows in [
            [short, valid, "One,Lighting,01:00:00:10,2,Other,24,1"],
            [short, valid, "Other,Lighting,01:00:00:10,2,Other,25,1"],
            [short, valid, "One,Lighting,01:00:00:10,2,Other,25,"],
            [short, "One,Lighting,01:00:00:28,1,X,,1", valid],
            [generic, "One,Lighting,00:01:00;02,1,X,0,N"],
            [generic, "One,Lighting,00:00:00:30,1,X,0,N"],
            [generic + ",Track Name", fixture[0] + ",One"],
            [generic, "One,Lighting,01:00:00:01,1,missing"],
            [generic, "One,Lighting,01:00:00:01,1,\"unclosed,0,N"],
            [generic, "One,Lighting,01:00:00:01,1,\"quoted\"extra,0,N"]
        ] { XCTAssertThrowsError(try parse(rows), rows.description) }
        XCTAssertThrowsError(try CuePointsCSV.parse(Data([0xff, 0x01])))
        let lateFrame = try parse([generic, "One,Lighting,00:00:00:25,1,X,0,N"])
        XCTAssertThrowsError(try lateFrame.makeProject(named: "Fail", timings: [0: timing(.fps25)]))
        let fullRate = try parse([short, valid])
        XCTAssertThrowsError(try fullRate.makeProject(named: "Fail", timings: [0: timing(.fps24)]))
        XCTAssertThrowsError(try fullRate.makeProject(named: "Fail", timings: [0: timing(.fps25, "01:60:00:00")]))
    }

    func testEmptyTrackAndMixedRateDuplicateNamesSurviveCombinedSheet() throws {
        let project = ShowProject(name: "Mixed", tracks: [
            ShowTrack(name: "Repeat", rate: .fps24),
            ShowTrack(name: "Repeat", rate: .fps30, durationFrames: 29, cues: [Cue(number: "01", frame: 29)])
        ])
        let text = try CuePointsCSV.export(project: project)
        let doc = try CuePointsCSV.parse(Data(text.utf8))
        XCTAssertEqual(doc.tracks.map(\.name), ["Repeat", "Repeat"])
        XCTAssertEqual(doc.tracks.map(\.trackNumber), ["1", "2"])
        XCTAssertEqual(doc.tracks.map(\.rate), [.fps24, .fps30])
        XCTAssertEqual(doc.tracks.map(\.cueCount), [0, 1])
        let back = try doc.makeProject(named: "Back", timings: [0: timing(.fps24), 1: timing(.fps30)])
        XCTAssertNil(back.tracks[0].mediaFilename)
        XCTAssertEqual(back.tracks[1].cues[0].frame, 29)
    }

    func testLegacyProjectJSONWithoutInterchangeMetadataRemainsUnchanged() throws {
        let project = ShowProject(name: "Previously local", tracks: [ShowTrack(name: "Legacy", cues: [Cue()])])
        let data = try JSONEncoder().encode(project)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("cuePointsCSV"))
        XCTAssertEqual(try JSONDecoder().decode(ShowProject.self, from: data), project)
        let text = try CuePointsCSV.export(project: project)
        XCTAssertTrue(text.hasPrefix(generic + "\r\n"))
    }

    func testNotesAddedAfterFiveColumnImportSurviveExport() throws {
        let document = try parse(["Track,Type,Position,Cue No,Label", "One,Lighting,00:00:00:12,01,Go"])
        let clocks = [0: timing()]
        var project = try document.makeProject(named: "New note", timings: clocks)
        XCTAssertFalse(try CuePointsCSV.export(project: project).contains("\"Notes\""))
        project.tracks[0].cues[0].note = "Newly added, after import\nNext line"
        let text = try CuePointsCSV.export(project: project)
        XCTAssertTrue(text.hasPrefix("\"Track\",\"Type\",\"Position\",\"Cue No\",\"Label\",\"Notes\"\r\n"))
        let copy = try CuePointsCSV.parse(Data(text.utf8)).makeProject(named: "Copy", timings: clocks)
        XCTAssertEqual(copy.tracks[0].cues[0].note, project.tracks[0].cues[0].note)
    }

    func testTrackNumberAssignmentReservesImportedIDsAndAgreesAcrossScopes() throws {
        let document = try parse([
            "Track Number,Track,Type,Position,Cue No,Label",
            "1,Source,Lighting,00:00:00:00,1,First",
            "02B,Second,Audio,00:00:00:00,1,Second"
        ])
        var project = try document.makeProject(named: "Numbers", timings: [0: timing(), 1: timing()])
        var duplicate = project.tracks[0]
        duplicate.id = UUID()
        duplicate.cues = []
        project.tracks.insert(ShowTrack(name: "Native"), at: 0)
        project.tracks.append(duplicate)
        let numbers = CuePointsCSV.exportTrackNumbers(project.tracks)
        XCTAssertEqual(numbers, ["2", "1", "02B", "4"])
        let combined = try CuePointsCSV.parse(Data(CuePointsCSV.export(project: project).utf8))
        XCTAssertEqual(combined.tracks.compactMap(\.trackNumber), numbers)
        let single = try CuePointsCSV.parse(Data(CuePointsCSV.export(project: project, trackID: duplicate.id).utf8))
        XCTAssertEqual(single.tracks[0].trackNumber, "4")
        let folderSheet = CuePointsCSV.exportValidated(project: project, tracks: [duplicate], trackNumbers: [numbers[3]])
        XCTAssertEqual(try CuePointsCSV.parse(Data(folderSheet.utf8)).tracks[0].trackNumber, "4")
    }
}
