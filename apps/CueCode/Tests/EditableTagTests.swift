import XCTest
@testable import CueCodeCore

final class EditableTagTests: XCTestCase {
    func testExistingCuesFollowBuiltInAndCustomTagEditsAcrossPersistenceAndCSV() throws {
        var project = ShowProject(tracks: [ShowTrack(durationFrames: 300)])
        let custom = try project.createTag(named: "Band", icon: .music, color: .teal)
        var cue = Cue(number: "2", label: "Keep the cue label", frame: 40)
        cue.assign(tag: custom)
        project.tracks[0].cues = [Cue(kind: .lighting, frame: 0), cue]
        let ids = project.tracks[0].cues.map(\.id)
        let before = project
        let light = try project.updateTag(id: "lighting", name: "Spots", icon: .star, color: .pink)
        let band = try project.updateTag(id: custom.id, name: "Playback", icon: .headphones, color: .red)
        XCTAssertEqual(before.availableTags.first?.displayName, "Lighting")
        let reopened = try JSONDecoder().decode(ShowProject.self, from: JSONEncoder().encode(project)).validated()
        XCTAssertEqual(reopened.tracks[0].cues.map(\.id), ids)
        XCTAssertEqual(reopened.tracks[0].cues.map(\.tagID), ["lighting", custom.id])
        XCTAssertEqual(reopened.tag(for: reopened.tracks[0].cues[0]), light)
        XCTAssertEqual(reopened.tag(for: reopened.tracks[0].cues[1]), band)
        XCTAssertEqual(band.symbolName, "headphones")
        XCTAssertEqual(band.paletteColor.displayName, "Red")
        XCTAssertEqual(band.icon.displayName, "Headphones")
        let csv = CueCSV.export(project: reopened)
        XCTAssertTrue(csv.contains("\"Spots\""))
        XCTAssertTrue(csv.contains("\"Playback\",\"Keep the cue label\""))
    }

    func testDefaultsValidationAndResetKeepTheExistingIdentifiers() throws {
        var project = ShowProject()
        let expected: [CueTagColor] = [.amber, .blue, .green, .purple, .gray]
        XCTAssertEqual(project.availableTags.map(\.paletteColor), expected)
        XCTAssertEqual(project.availableTags.map(\.symbolName), CueKind.allCases.map(\.symbolName))
        XCTAssertEqual(Set(CueTagIcon.allCases.map(\.displayName)).count, CueTagIcon.allCases.count)
        for kind in CueKind.allCases {
            let customLabel = "Edited " + kind.displayName
            let item = try project.updateTag(id: kind.rawValue, name: customLabel, icon: .flag, color: .orange)
            XCTAssertEqual(item.id, kind.rawValue)
            XCTAssertEqual(project.tag(for: Cue(kind: kind)), item)
            _ = try project.updateTag(id: kind.rawValue, name: kind.displayName,
                                      icon: CueTag(kind: kind).icon, color: CueTag(kind: kind).paletteColor)
        }
        XCTAssertTrue(project.builtInTagOverrides.isEmpty)
        XCTAssertThrowsError(try project.createTag(named: " AUDIO ", icon: .mic, color: .red))
        XCTAssertThrowsError(try project.updateTag(id: "lighting", name: "stage", icon: .star, color: .pink))
        XCTAssertThrowsError(try project.updateTag(id: UUID().uuidString, name: "New", icon: .star, color: .pink))
        XCTAssertThrowsError(try project.createTag(named: "one\ntwo", icon: .star, color: .pink))
    }

    func testIndependentOfflineNameIconAndColorEditsConvergeOnBothKindsOfTag() throws {
        var project = ShowProject()
        let custom = try project.addCustomTag(named: "Stage left")
        let pos = HandoffPosition(trackID: nil, frame: 0)
        let original = try ProjectHandoff(project: project, position: pos, deviceID: UUID())
        var labels = project, icons = project, colors = project
        for tag in [CueTag(kind: .audio), custom] {
            try labels.updateTag(id: tag.id, name: "New " + tag.displayName, icon: tag.icon, color: tag.paletteColor)
            try icons.updateTag(id: tag.id, name: tag.displayName, icon: .headphones, color: tag.paletteColor)
            try colors.updateTag(id: tag.id, name: tag.displayName, icon: tag.icon, color: .red)
        }
        var a = original, b = original, c = original
        try a.update(project: labels, position: pos, deviceID: UUID())
        try b.update(project: icons, position: pos, deviceID: UUID())
        try c.update(project: colors, position: pos, deviceID: UUID())
        let merged = try a.merging(b).merging(c)
        XCTAssertEqual(merged, try c.merging(a).merging(b))
        XCTAssertEqual(merged.conflictCount, 0)
        let restored = try merged.project
        for tag in [CueTag(kind: .audio), custom] {
            let result = try XCTUnwrap(restored.availableTags.first(where: { $0.id == tag.id }))
            XCTAssertEqual(result.displayName, "New " + tag.displayName)
            XCTAssertEqual(result.icon, .headphones)
            XCTAssertEqual(result.paletteColor, .red)
        }
    }

    func testLegacyLocalTagAndCloudManifestAcceptIncrementalStyleEdits() throws {
        var project = ShowProject()
        let custom = try project.addCustomTag(named: "Legacy tag")
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        var local = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(project)) as? [String: Any])
        local.removeValue(forKey: "builtInTagOverrides")
        local["customTags"] = [["id": custom.id, "displayName": custom.displayName]]
        let legacy = try decoder.decode(ShowProject.self, from: JSONSerialization.data(withJSONObject: local)).validated()
        XCTAssertEqual(legacy, project)
        let pos = HandoffPosition(trackID: nil, frame: 0)
        let head = try ProjectHandoff(project: legacy, position: pos, deviceID: UUID())
        var cloud = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(head)) as? [String: Any])
        var rows = try XCTUnwrap(cloud["rows"] as? [String: [String: Any]])
        for key in Array(rows.keys) {
            if key.hasPrefix("builtin/") { rows.removeValue(forKey: key) }
            if key.hasPrefix("tag/") {
                rows[key]?.removeValue(forKey: "icon")
                rows[key]?.removeValue(forKey: "color")
            }
        }
        cloud["rows"] = rows
        var oldHead = try decoder.decode(ProjectHandoff.self, from: JSONSerialization.data(withJSONObject: cloud))
        XCTAssertEqual(try oldHead.project, legacy)
        try project.updateTag(id: "audio", name: "Audio", icon: .mic, color: .orange)
        try project.updateTag(id: custom.id, name: "Legacy tag", icon: .bolt, color: .blue)
        try oldHead.update(project: project, position: pos, deviceID: UUID())
        XCTAssertEqual(try oldHead.project, project)
        XCTAssertEqual(try decoder.decode(ProjectHandoff.self, from: encoder.encode(oldHead)).project, project)
    }
}
