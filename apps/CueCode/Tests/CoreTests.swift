import Foundation
import XCTest
@testable import CueCodeCore

final class CoreTests: XCTestCase {
    func testFrameRolloverAndRateConversion() throws {
        for rate in FrameRate.allCases {
            let fps = Int64(rate.nominalFPS)
            XCTAssertEqual(Timecode.format(fps - 1, rate: rate), "00:00:00:\(rate.nominalFPS - 1)")
            XCTAssertEqual(Timecode.format(fps, rate: rate), "00:00:01:00")
            XCTAssertEqual(Timecode.format(fps * 60, rate: rate), "00:01:00:00")
            XCTAssertEqual(Timecode.format(fps * 3_600, rate: rate), "01:00:00:00")
            XCTAssertEqual(Timecode.format(rate.framesPerDay, rate: rate), "00:00:00:00")
            XCTAssertEqual(rate.frames(forSeconds: 1.0 / rate.framesPerSecond), 1)
            XCTAssertEqual(rate.frames(forSeconds: 1.5), Int64(floor(1.5 * rate.framesPerSecond)))
            XCTAssertEqual(rate.seconds(forFrames: fps * 12), 12)
            let frames = fps * 3_661 + 7
            XCTAssertEqual(try Timecode.parse(Timecode.format(frames, rate: rate), rate: rate), frames)
        }
        XCTAssertEqual(FrameRate.fps30.frames(forSeconds: -1), 0)
        XCTAssertEqual(FrameRate.fps30.frames(forSeconds: .nan), 0)
        XCTAssertEqual(FrameRate.fps30.frames(forSeconds: .infinity), 0)
        XCTAssertEqual(FrameRate.fps30.frames(forSeconds: .greatestFiniteMagnitude), Int64.max)
        XCTAssertEqual(Timecode.format(-30, rate: .fps30), "23:59:59:00")
        XCTAssertEqual(Timecode.formatPosition(-90, rate: .fps30), "-00:00:03:00")
        XCTAssertEqual(Timecode.formatPosition(2_592_000, rate: .fps30), "24:00:00:00")
    }

    func testStrictTimecodeParsing() throws {
        XCTAssertEqual(try Timecode.parse("23:59:59:29", rate: .fps30), FrameRate.fps30.framesPerDay - 1)
        let invalid = [
            "24:00:00:00", "00:60:00:00", "00:00:60:00", "00:00:00:30",
            "0:00:00:00", "00:00:00", "00:00:00;00", "00:00:00:00 ",
            " 00:00:00:00", "00:00:00:-1", "aa:00:00:00", "００:00:00:00"
        ]
        for value in invalid {
            XCTAssertThrowsError(try Timecode.parse(value, rate: .fps30), value)
        }
        XCTAssertThrowsError(try Timecode.parse("00:00:00:24", rate: .fps24))
        XCTAssertThrowsError(try Timecode.parse("00:00:00:25", rate: .fps25))
    }

    func testProjectJSONRoundTripAndDemo() throws {
        let original = ShowProject.demo()
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ShowProject.self, from: data)
        XCTAssertEqual(try decoded.validated(), original)
        XCTAssertEqual(original.tracks[0].mediaFilename, "Practice.wav")
        XCTAssertEqual(original.tracks[0].durationFrames, 96 * 30)
        XCTAssertEqual(original.tracks[0].cues.count, 8)
    }

    func testRejectsUnsupportedSchemaAndMediaTraversal() {
        var project = ShowProject.demo()
        project.schemaVersion = 3
        XCTAssertThrowsError(try project.validated())
        project.schemaVersion = 1
        for filename in ["../song.wav", "/tmp/song.wav", "folder/song.wav", "..\\song.wav", "file:///song.wav", "%2e%2e%2fsong.wav", "", ".", "..", "song\u{0000}.wav"] {
            project.tracks[0].mediaFilename = filename
            XCTAssertThrowsError(try project.validated(), filename)
        }
        project.tracks[0].mediaFilename = "My rehearsal.wav"
        XCTAssertNoThrow(try project.validated())
    }

    func testRejectsDuplicateIDsAndInvalidFrames() {
        var project = ShowProject.demo()
        project.tracks[0].cues[1].id = project.tracks[0].cues[0].id
        XCTAssertThrowsError(try project.validated())
        project = .demo()
        project.tracks[0].id = project.id
        XCTAssertThrowsError(try project.validated())
        project = .demo()
        project.tracks[0].cues[0].frame = -1
        XCTAssertThrowsError(try project.validated())
        project.tracks[0].cues[0].frame = project.tracks[0].durationFrames + 1
        XCTAssertThrowsError(try project.validated())
        project = .demo()
        project.tracks[0].durationFrames = -1
        XCTAssertThrowsError(try project.validated())
        project = .demo()
        project.tracks[0].timecodeStartFrames = FrameRate.fps30.framesPerDay
        XCTAssertThrowsError(try project.validated())
    }

    func testEqualTimeCuesKeepInsertionOrder() {
        let a = Cue(number: "12", frame: 10)
        let b = Cue(number: "2", frame: 10)
        let c = Cue(number: "1", frame: 0)
        let track = ShowTrack(durationFrames: 30, cues: [a, b, c])
        XCTAssertEqual(track.sortedCues.map(\.id), [c.id, a.id, b.id])
    }

    func testCSVEscapingTimecodeAndFormulaProtection() {
        let cue = Cue(number: "+12", label: "Wide, \"blue\" look", frame: 30, note: "First line\nSecond line")
        let track = ShowTrack(name: "  @unsafe", rate: .fps30, durationFrames: 60,
                              timecodeStartFrames: 108_000, cues: [cue])
        let project = ShowProject(name: "=SUM(1,2)", tracks: [track])
        let csv = CueCSV.export(project: project)
        XCTAssertTrue(csv.hasPrefix("\"Project\",\"Track\",\"Rate\",\"Timecode\",\"Cue\",\"Department\",\"Label\",\"Notes\"\r\n"))
        XCTAssertTrue(csv.contains("\"'=SUM(1,2)\""))
        XCTAssertTrue(csv.contains("\"'  @unsafe\""))
        XCTAssertTrue(csv.contains("\"'+12\""))
        XCTAssertTrue(csv.contains("\"01:00:01:00\""))
        XCTAssertTrue(csv.contains("\"Wide, \"\"blue\"\" look\""))
        XCTAssertTrue(csv.contains("\"First line\r\nSecond line\""))
        XCTAssertTrue(csv.hasSuffix("\r\n"))
    }

    func testFourAssignableRoutesAndPreservationOfOriginalSavedMix() throws {
        let routing = try JSONDecoder().decode(AudioRouting.self, from: Data(#"{"channels":["audioMono","ltc"]}"#.utf8))
        XCTAssertEqual(OutputSignal.assignable, [.audioLeft, .audioRight, .ltc, .mute])
        XCTAssertEqual(routing.channels, [.audioMono, .ltc])
        XCTAssertEqual(try JSONDecoder().decode(AudioRouting.self, from: JSONEncoder().encode(routing)), routing)
        XCTAssertEqual(AudioRouting.tcLeft.channels, [.ltc, .audioRight])
        XCTAssertEqual(AudioRouting.tcRight.channels, [.audioLeft, .ltc])
    }

    func testUSBOutputExpansionKeepsSavedPatchThroughDisconnectAndReconnect() {
        var routing = AudioRouting.tcRight
        routing.includeConnectedOutputs(6)
        XCTAssertEqual(routing.channels, [.audioLeft, .ltc, .mute, .mute, .mute, .mute])
        routing.channels = [.mute, .audioLeft, .audioRight, .mute, .ltc, .mute]
        let saved = routing
        for count in [0, 2, 6] {
            routing.includeConnectedOutputs(count)
            XCTAssertEqual(routing, saved)
        }
        routing.includeConnectedOutputs(128)
        XCTAssertEqual(routing.channels.count, 64)
        XCTAssertEqual(Array(routing.channels.prefix(6)), saved.channels)
        XCTAssertTrue(routing.channels.dropFirst(6).allSatisfy { $0 == .mute })
    }

    func testRoutingGeneratorAndStripeSelectionSemantics() throws {
        var routing = AudioRouting.tcRight
        XCTAssertTrue(routing.generatorEnabled)
        XCTAssertTrue(routing.usesGeneratedLTC)
        XCTAssertNil(routing.sourceLTCChannel)
        routing.selectSourceStripe(.left)
        XCTAssertFalse(routing.generatorEnabled)
        XCTAssertEqual(routing.sourceLTCChannel, 0)
        routing.generatorEnabled = true
        XCTAssertTrue(routing.usesGeneratedLTC)
        XCTAssertEqual(routing.sourceStripe, .left)
        XCTAssertNil(routing.sourceLTCChannel)
        routing.generatorEnabled = false
        routing.selectSourceStripe(.none)
        XCTAssertFalse(routing.generatorEnabled)
        XCTAssertNil(routing.sourceLTCChannel)
        XCTAssertNoThrow(try routing.validated(channelCount: 2))
        XCTAssertThrowsError(try routing.validated(channelCount: 1))
        routing.musicGain = .nan
        XCTAssertThrowsError(try routing.validated(channelCount: 2))
    }

    func testPreRollOnlyAllowsWholeZeroToThreeSecondsAndGeneratorDependency() throws {
        for rate in FrameRate.allCases {
            var track = ShowTrack(rate: rate, durationFrames: Int64(rate.nominalFPS) * 10,
                                  preRollEnabled: true, preRollFrames: 0)
            for seconds in 0...3 {
                track.preRollFrames = Int64(seconds * rate.nominalFPS)
                XCTAssertNoThrow(try ShowProject(tracks: [track]).validated())
                XCTAssertEqual(track.effectivePreRollFrames, track.preRollFrames)
                XCTAssertEqual(track.firstPlayableFrame, -track.preRollFrames)
            }
            track.preRollFrames = Int64(rate.nominalFPS) * 4
            XCTAssertThrowsError(try ShowProject(tracks: [track]).validated())
            track.preRollFrames = Int64(rate.nominalFPS) + 1
            XCTAssertThrowsError(try ShowProject(tracks: [track]).validated())
            track.preRollFrames = Int64(rate.nominalFPS) * 3
            track.cues = [Cue(frame: -track.preRollFrames)]
            XCTAssertNoThrow(try ShowProject(tracks: [track]).validated())
            track.audioRouting.generatorEnabled = false
            XCTAssertEqual(track.effectivePreRollFrames, 0)
            XCTAssertNoThrow(try ShowProject(tracks: [track]).validated())
            XCTAssertEqual(track.firstPlayableFrame, 0)
            XCTAssertEqual(track.cues.first?.frame, -track.preRollFrames)
            track.cues = []
            XCTAssertNoThrow(try ShowProject(tracks: [track]).validated())
        }
    }

    func testLegacyProjectDefaultsRoutingAndPreRoll() throws {
        let project = ShowProject.demo()
        let data = try JSONEncoder().encode(project)
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        document["schemaVersion"] = 1
        document.removeValue(forKey: "customTags")
        var tracks = try XCTUnwrap(document["tracks"] as? [[String: Any]])
        tracks[0].removeValue(forKey: "audioRouting")
        tracks[0].removeValue(forKey: "preRollEnabled")
        tracks[0].removeValue(forKey: "preRollFrames")
        document["tracks"] = tracks
        let legacy = try JSONSerialization.data(withJSONObject: document)
        let decoded = try JSONDecoder().decode(ShowProject.self, from: legacy)
        XCTAssertEqual(decoded.schemaVersion, 2)
        XCTAssertEqual(decoded.availableTags.map(\.id), CueKind.allCases.map(\.rawValue))
        XCTAssertEqual(decoded.tag(for: decoded.tracks[0].cues[0]), CueTag(kind: .lighting))
        XCTAssertEqual(decoded.tracks[0].audioRouting, .stereo)
        XCTAssertFalse(decoded.tracks[0].preRollEnabled)
        XCTAssertEqual(decoded.tracks[0].preRollFrames, 0)
        XCTAssertNoThrow(try decoded.validated())
    }

    func testCustomTagsKeepTheirIdentityInProjectFilesAndExportTheirNames() throws {
        var project = ShowProject.demo()
        let tag = try project.addCustomTag(named: "  =FX, \"left\"  ")
        let second = try project.addCustomTag(named: "Pyro")
        XCTAssertEqual(try project.addCustomTag(named: tag.displayName.lowercased()), tag)
        XCTAssertEqual(try project.addCustomTag(named: " lighting "), CueTag(kind: .lighting))
        XCTAssertEqual(project.customTags, [tag, second])
        XCTAssertThrowsError(try project.addCustomTag(named: "  "))
        XCTAssertThrowsError(try project.addCustomTag(named: "A\nB"))
        project.tracks[0].cues[0].assign(tag: tag)
        let restored = try JSONDecoder().decode(ShowProject.self, from: JSONEncoder().encode(project)).validated()
        let cue = restored.tracks[0].cues[0]
        XCTAssertEqual(cue.tagID, tag.id)
        XCTAssertEqual(restored.tag(for: cue), tag)
        XCTAssertEqual(restored.tracks[0].sortedCues.filter { $0.tagID == tag.id }.map(\.id), [cue.id])
        XCTAssertTrue(CueCSV.export(project: restored).contains("\"'=FX, \"\"left\"\"\""))
        var reassigned = cue
        reassigned.assign(tag: second)
        XCTAssertEqual(restored.tag(for: reassigned), second)
        reassigned.assign(tag: CueTag(kind: .stage))
        XCTAssertNil(reassigned.customTagID)
        XCTAssertEqual(restored.tag(for: reassigned), CueTag(kind: .stage))
        XCTAssertThrowsError(try ShowProject(tracks: restored.tracks).validated()) {
            XCTAssertEqual($0 as? ProjectValidationError, .invalidTagReference)
        }
    }
}
