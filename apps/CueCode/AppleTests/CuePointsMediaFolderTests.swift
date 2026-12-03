import XCTest
@testable import CueCode

final class CuePointsMediaFolderTests: XCTestCase {
    private let files = FileManager.default

    private func directory() throws -> URL {
        let url = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testBundleMatchingUsesUniqueMediaNamesAndSkipsLinksAndUnrelatedFiles() throws {
        let root = try directory()
        let media = root.appendingPathComponent("CP_Media_Bundle", isDirectory: true)
        try files.createDirectory(at: media, withIntermediateDirectories: false)
        for name in ["Act I.wav", "Same.wav", "Same.mov", "Repeated.wav", "No.csv", "Café.wav"] {
            try Data([1]).write(to: media.appendingPathComponent(name))
        }
        try Data().write(to: root.appendingPathComponent("Outside.wav"))
        try files.createSymbolicLink(at: media.appendingPathComponent("Link.wav"), withDestinationURL: root.appendingPathComponent("Outside.wav"))
        let names = ["act i", "Same", "Repeated", "REPEATED", "No", "Cafe\u{301}", "Link", "Outside"]
        for picked in [root, media] {
            let result = try CuePointsMediaFolder.inspect(in: picked, trackNames: names)
            XCTAssertEqual(result.matched.mapValues(\.lastPathComponent), [0: "Act I.wav", 5: "Café.wav"])
            XCTAssertEqual(result.ambiguous, [1, 2, 3])
            XCTAssertEqual(try CuePointsMediaFolder.matches(in: picked, trackNames: ["Same.mov"])[0]?.lastPathComponent, "Same.mov")
        }
    }

    func testFolderExportPreservesAssetsTimingAndEmptyTracksAndDoesNotOverwrite() throws {
        let root = try directory()
        let sample = root.appendingPathComponent("synthetic.wav")
        let bytes = Data([18, 33, 54])
        try bytes.write(to: sample)
        let track = ShowTrack(name: "Main", rate: .fps25, durationFrames: 10, timecodeStartFrames: 90_000,
                              mediaFilename: "synthetic.wav", cues: [Cue(number: "001.5", label: "Stage", frame: 9)])
        let empty = ShowTrack(name: "../dark", rate: .fps24)
        let project = ShowProject(name: "Example", tracks: [track, empty])
        let folder = try CuePointsFolderExport.write(project: project, media: [track.id: sample], to: root)
        let second = try CuePointsFolderExport.write(project: project, media: [track.id: sample], to: root)
        XCTAssertNotEqual(folder, second)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("CP_Media_Bundle/Main.wav")), bytes)
        let listing = try String(contentsOf: folder.appendingPathComponent("Track List.csv"), encoding: .utf8)
        XCTAssertTrue(listing.contains("\"Main\",\"25\",\"01:00:00:00\""))
        XCTAssertTrue(listing.contains("\"../dark\""))
        let sheets = try files.contentsOfDirectory(at: folder.appendingPathComponent("Cue Sheets"), includingPropertiesForKeys: nil)
        XCTAssertEqual(sheets.count, 2)
        let cueSheet = try XCTUnwrap(sheets.first { $0.lastPathComponent.hasPrefix("001") })
        XCTAssertTrue(try String(contentsOf: cueSheet, encoding: .utf8).contains("01:00:00:09"))
    }

    func testUnavailableLinkedMediaLeavesDestinationUntouched() throws {
        let root = try directory()
        let track = ShowTrack(name: "Missing", mediaFilename: "waiting.wav")
        let project = ShowProject(name: "Unfinished", tracks: [track])
        XCTAssertThrowsError(try CuePointsFolderExport.write(project: project, media: [:], to: root))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: root.path), [])
    }
}
