import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import XCTest
@testable import CueCodeCore

final class GrandMA3ExportTests: XCTestCase {
    // Parse the file as XML. These assertions cover the writer's data, not acceptance by onPC.
    private final class Parsed: NSObject, XMLParserDelegate {
        struct Element {
            let tag: String
            let attributes: [String: String]
            let ancestorTags: [String]
            let ancestorNames: [String]
        }
        var elements: [Element] = []
        private var path: [(tag: String, name: String?)] = []

        init(project: ShowProject) throws {
            super.init()
            let xml = try GrandMA3Export.xml(for: project)
            let parser = XMLParser(data: Data(xml.utf8))
            parser.delegate = self
            parser.shouldResolveExternalEntities = false
            let success = parser.parse()
            XCTAssertTrue(success, parser.parserError?.localizedDescription ?? "Malformed XML")
            XCTAssertFalse(elements.isEmpty)
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String]) {
            elements.append(Element(tag: elementName, attributes: attributeDict,
                                    ancestorTags: path.map(\.tag), ancestorNames: path.compactMap(\.name)))
            path.append((elementName, attributeDict["Name"]))
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            path.removeLast()
        }

        func named(_ name: String) -> [Element] {
            elements.filter { $0.attributes["Name"] == name }
        }
    }

    func testProjectTrackAndCueTextRoundTripWithoutCreatingExecutableElements() throws {
        let projectTitle = "A & B <show>"
        let trackTitle = "Track \"1\" 🎬"
        let cueTitle = "<Macro Cmd=\"Go+\"> & 'cue'"
        let note = "First\r\nSecond\t<Cmd /> and 🪩"
        var project = ShowProject(name: projectTitle)
        let tag = try project.addCustomTag(named: "FX & video")
        var cue = Cue(number: "001.50", label: cueTitle, frame: 7, note: note)
        cue.assign(tag: tag)
        let sibling = Cue(number: "7b", label: "Other cue", frame: 7)
        project.tracks = [
            ShowTrack(name: trackTitle, durationFrames: 20, cues: [cue, sibling]),
            ShowTrack(name: "No media or cues")
        ]

        let file = try Parsed(project: project)
        for name in [projectTitle, trackTitle, "No media or cues", cueTitle, sibling.label] {
            XCTAssertEqual(file.named(name).count, 1, name)
        }
        let marker = try XCTUnwrap(file.named(cueTitle).first)
        XCTAssertTrue(marker.ancestorNames.contains(projectTitle))
        XCTAssertTrue(marker.ancestorNames.contains(trackTitle))
        XCTAssertEqual(marker.attributes["Note"], "Cue 001.50 · FX & video\n" + note)
        XCTAssertEqual(file.named(projectTitle).first?.attributes["AutoStart"], "No")
        for track in project.tracks {
            let directChildren = file.elements.filter {
                $0.ancestorTags == ["GMA3", "Timecode", "TrackGroup"] && $0.ancestorNames.last == track.name
            }
            XCTAssertEqual(directChildren.map(\.tag).sorted(), ["MarkerTrack", "Track"])
            let ranges = file.elements.filter { $0.tag == "TimeRange" && $0.ancestorNames.contains(track.name) }
            XCTAssertEqual(ranges.compactMap { $0.attributes["Name"] }, track.sortedCues.map(\.label))
        }
        let passiveElements = Set(["GMA3", "Timecode", "TrackGroup", "MarkerTrack", "Track", "TimeRange"])
        let executable = Set(["macro", "macroline", "cmd", "command", "commandtrack", "cmdtrack", "go", "go+", "executor", "sequence", "triggerevent"])
        for element in file.elements {
            XCTAssertTrue(passiveElements.contains(element.tag), element.tag)
            XCTAssertFalse(element.ancestorTags.contains("MarkerTrack"), "The reserved marker track must remain empty.")
            if element.tag == "TimeRange" {
                XCTAssertEqual(element.ancestorTags, ["GMA3", "Timecode", "TrackGroup", "Track"])
            }
            XCTAssertTrue(executable.isDisjoint(with: element.attributes.keys.map { $0.lowercased() }))
        }
    }

    func testFrameTimesUsePerTrackRatesAcrossPrerollAndMidnight() throws {
        func marker(_ name: String, _ frame: Int64) -> Cue { Cue(label: name, frame: frame) }
        let film = ShowTrack(name: "Film", rate: .fps24, durationFrames: 24, timecodeStartFrames: 24 * 36_000,
                             cues: [marker("film 1", 1), marker("film 2", 2), marker("film 23", 23)])
        let midnight = ShowTrack(name: "Midnight", rate: .fps25, durationFrames: 25,
                                 cues: [marker("start of pre-roll", -75), marker("end of pre-roll", -1), marker("music", 0)],
                                 preRollEnabled: true, preRollFrames: 75)
        let rollover = ShowTrack(name: "Rollover", rate: .fps30, durationFrames: 30, timecodeStartFrames: 30 * 86_400 - 1,
                                 cues: [marker("last frame", 0), marker("next day", 1), marker("next frame", 2)])
        let file = try Parsed(project: ShowProject(tracks: [film, midnight, rollover]))
        // Expected wall-clock literals are independent of the production rounding code.
        let expected = [
            ("film 1", "10h00m00.042", "0.041"), ("film 2", "10h00m00.083", "0.042"), ("film 23", "10h00m00.958", "0.042"),
            ("start of pre-roll", "23h59m57.000", "0.040"), ("end of pre-roll", "23h59m59.960", "0.040"), ("music", "0.000", "0.040"),
            ("last frame", "23h59m59.967", "0.033"), ("next day", "0.000", "0.033"), ("next frame", "0.033", "0.034")
        ]
        for (name, start, duration) in expected {
            let element = try XCTUnwrap(file.named(name).first)
            XCTAssertEqual(element.attributes["Start"], start, name)
            XCTAssertEqual(element.attributes["Duration"], duration, name)
        }
        XCTAssertEqual(file.named("Untitled project").first?.attributes["Duration"], "1d00h00m00.000")
    }

    func testRejectsEmptyProjectAndUnrepresentableXMLCharacters() throws {
        XCTAssertThrowsError(try GrandMA3Export.xml(for: ShowProject()))
        let valid = ShowProject(tracks: [ShowTrack(durationFrames: 3, cues: [Cue()])])
        for character in ["\u{0000}", "\u{0001}", "\u{000B}", "\u{001F}", "\u{FFFE}"] {
            var project = valid
            project.name += character
            XCTAssertThrowsError(try GrandMA3Export.xml(for: project))
            project = valid
            project.tracks[0].name += character
            XCTAssertThrowsError(try GrandMA3Export.xml(for: project))
            project = valid
            project.tracks[0].cues[0].note += character
            XCTAssertThrowsError(try GrandMA3Export.xml(for: project))
        }
    }
}
