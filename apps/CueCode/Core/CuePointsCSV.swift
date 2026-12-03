import Foundation

struct CuePointsTrackMetadata: Codable, Equatable, Sendable {
    let headers: [String]
    let trackNumber: String?
}

struct CuePointsCueMetadata: Codable, Equatable, Sendable {
    // Keys are source headers, including both the in/out fades and vendor additions.
    let extras: [String: String]
    let originalType: String
    let importedTag: CueTag
}

public struct CuePointsTrackTiming: Sendable {
    public let rate: FrameRate
    public let musicStart: String
    public let preRollSeconds: Int

    public init(rate: FrameRate, musicStart: String, preRollSeconds: Int = 0) {
        self.rate = rate
        self.musicStart = musicStart
        self.preRollSeconds = preRollSeconds
    }
}

public struct CuePointsPreviewTrack: Identifiable, Sendable {
    public let id: Int
    public let name: String
    public let trackNumber: String?
    public fileprivate(set) var rate: FrameRate?
    public var cueCount: Int { markers.count }
    public var firstPosition: String? { markers.first?.position }
    fileprivate var markers: [CuePointsMarker] = []
}

private struct CuePointsMarker: Sendable {
    let record: Int
    let type: String
    let position: String
    let number: String
    let label: String
    let note: String
    let extras: [String: String]
}

private struct CuePointsCSVError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

public struct CuePointsDocument: Sendable {
    public fileprivate(set) var tracks: [CuePointsPreviewTrack]
    public let markerTypes: [String]
    public var cueCount: Int { tracks.reduce(0) { $0 + $1.cueCount } }
    fileprivate let headers: [String]

    public func makeProject(named name: String, timings: [Int: CuePointsTrackTiming]) throws -> ShowProject {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CuePointsCSVError("Enter a name for the imported project.")
        }
        var project = ShowProject(name: name)
        var importedTags = [String: CueTag]()
        for preview in tracks {
            guard let timing = timings[preview.id] else {
                throw CuePointsCSVError("Confirm the frame rate and music start for track “\(preview.name)”.")
            }
            guard preview.rate == nil || preview.rate == timing.rate else {
                throw CuePointsCSVError("The selected rate conflicts with the CSV frame rate for track “\(preview.name)”.")
            }
            guard (0...3).contains(timing.preRollSeconds) else {
                throw CuePointsCSVError("Pre-roll for track “\(preview.name)” must be 0, 1, 2 or 3 seconds.")
            }
            let rate = timing.rate
            guard let start = try? Timecode.parse(timing.musicStart, rate: rate) else {
                throw CuePointsCSVError("Enter a valid HH:MM:SS:FF music start for track “\(preview.name)” at \(rate.nominalFPS) fps.")
            }
            let preRoll = Int64(timing.preRollSeconds * rate.nominalFPS)
            var track = ShowTrack(name: preview.name, rate: rate, timecodeStartFrames: start,
                                  preRollEnabled: preRoll > 0, preRollFrames: preRoll)
            track.cuePointsCSV = CuePointsTrackMetadata(headers: headers, trackNumber: preview.trackNumber)
            for marker in preview.markers {
                let clock = try CuePointsCSV.position(marker.position, rate: rate, record: marker.record)
                // Resolve a 24h clock into the confirmed track window, including optional pre-roll.
                let forward = (clock - start + rate.framesPerDay) % rate.framesPerDay
                let frame = forward >= rate.framesPerDay - preRoll ? forward - rate.framesPerDay : forward
                let tag: CueTag
                if let known = importedTags[marker.type] {
                    tag = known
                } else {
                    tag = marker.type.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? CueTag(kind: .note) : try project.addCustomTag(named: marker.type)
                    importedTags[marker.type] = tag
                }
                var cue = Cue(number: marker.number, label: marker.label, frame: frame, note: marker.note)
                cue.assign(tag: tag)
                cue.cuePointsCSV = CuePointsCueMetadata(extras: marker.extras, originalType: marker.type, importedTag: tag)
                track.cues.append(cue)
                track.durationFrames = max(track.durationFrames, frame)
            }
            project.tracks.append(track)
        }
        return try project.validated()
    }
}

public enum CuePointsCSV {
    public static let maximumFileBytes = 32 * 1_024 * 1_024
    private static let generic = ["Track", "Type", "Position", "Cue No", "Label", "Fade", "Notes"]

    private enum Field: Hashable {
        case track, trackNumber, fps, type, position, number, label, splitFade, notes
        case extra(String)

        init(_ header: String) {
            let key = header.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch key {
            case "track", "track name": self = .track
            case "track number": self = .trackNumber
            case "track fps": self = .fps
            case "type", "marker type": self = .type
            case "position", "cue point position": self = .position
            case "cue no", "cue point lighting cue number": self = .number
            case "label", "cue point label": self = .label
            case "fade", "cue point split fade time": self = .splitFade
            case "notes", "cue point notes": self = .notes
            default: self = .extra(key)
            }
        }

        var isExtra: Bool {
            switch self {
            case .extra, .splitFade, .fps: return true
            default: return false
            }
        }
    }

    private enum TrackKey: Hashable { case number(String), name(String) }

    public static func parse(_ data: Data) throws -> CuePointsDocument {
        guard data.count <= maximumFileBytes else { throw CuePointsCSVError("Choose a CSV file of 32 MiB or less.") }
        var table = try readRecords(data)
        guard !table.isEmpty else { throw CuePointsCSVError("The CSV is empty.") }
        let headers = table.removeFirst()
        let fields = headers.map(Field.init)
        guard headers.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              Set(fields).count == fields.count else {
            throw CuePointsCSVError("The CSV contains blank or duplicate column headings, or two headings for the same field.")
        }
        let columns = Dictionary(uniqueKeysWithValues: fields.enumerated().map { ($0.element, $0.offset) })
        guard [.track, .position, .number, .label, .type].allSatisfy({ columns[$0] != nil }) else {
            throw CuePointsCSVError("Choose a CuePoints Generic CSV or Full Export containing track, position, cue number, label and marker type.")
        }

        var tracks = [CuePointsPreviewTrack]()
        var indices = [TrackKey: Int]()
        var types = [String]()
        var seenTypes = Set<String>()
        for (offset, row) in table.enumerated() {
            let record = offset + 2
            guard row.count == fields.count else {
                throw CuePointsCSVError("CSV record \(record) has \(row.count) fields. The heading has \(fields.count).")
            }
            func value(_ key: Field) -> String { columns[key].map { row[$0] } ?? "" }
            let name = value(.track), number = value(.trackNumber)
            guard !name.isEmpty || !number.isEmpty else {
                throw CuePointsCSVError("CSV record \(record) has no track name or track number.")
            }
            let key: TrackKey = number.isEmpty ? .name(name) : .number(number)
            let index: Int
            if let existing = indices[key] {
                index = existing
                guard tracks[index].name == name else {
                    throw CuePointsCSVError("Track number “\(number)” has conflicting names at CSV record \(record).")
                }
            } else {
                index = tracks.count
                indices[key] = index
                tracks.append(CuePointsPreviewTrack(id: index, name: name, trackNumber: number.isEmpty ? nil : number))
            }

            let fps = value(.fps).trimmingCharacters(in: .whitespacesAndNewlines)
            if !fps.isEmpty {
                guard let rate = parseRate(fps), tracks[index].rate == nil || tracks[index].rate == rate else {
                    throw CuePointsCSVError("Unsupported or conflicting frame rate “\(fps)” at CSV record \(record). Use one of 24, 25 or 30 fps non-drop-frame per track.")
                }
                tracks[index].rate = rate
            }
            let clock = value(.position)
            if clock.isEmpty && fields.indices.allSatisfy({ j in
                [.track, .trackNumber, .fps].contains(fields[j]) || row[j].isEmpty
            }) { continue }
            _ = try position(clock, rate: tracks[index].rate ?? .fps30, record: record)
            let type = value(.type)
            if !type.isEmpty, seenTypes.insert(type).inserted { types.append(type) }
            let extras = Dictionary(uniqueKeysWithValues: fields.indices.filter { fields[$0].isExtra }.map { (headers[$0], row[$0]) })
            tracks[index].markers.append(CuePointsMarker(record: record, type: type, position: clock, number: value(.number),
                                                        label: value(.label), note: value(.notes), extras: extras))
        }
        guard !tracks.isEmpty else { throw CuePointsCSVError("This CSV contains headings but no tracks or cue records.") }
        for group in Dictionary(grouping: tracks, by: \.name).values where group.count > 1 && group.contains(where: { $0.trackNumber == nil }) {
            throw CuePointsCSVError("Track “\(group[0].name)” appears with and without a track number. Supply consistent numbers to identify its cue records.")
        }
        // A full-export row can omit its rate even if a later row supplies it.
        for track in tracks {
            if let rate = track.rate {
                for marker in track.markers { _ = try position(marker.position, rate: rate, record: marker.record) }
            }
        }
        return CuePointsDocument(tracks: tracks, markerTypes: types, headers: headers)
    }

    fileprivate static func position(_ text: String, rate: FrameRate, record: Int) throws -> Int64 {
        guard let frame = try? Timecode.parse(text, rate: rate) else {
            throw CuePointsCSVError("Invalid position “\(text)” at CSV record \(record). Use HH:MM:SS:FF at a supported non-drop-frame rate.")
        }
        return frame
    }

    private static func parseRate(_ value: String) -> FrameRate? {
        // Accept common representations of an exact integer rate. Match the entire
        // token: fractional rates and drop-frame labels must never become 24 or 30.
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for suffix in ["non-drop-frame", "non-drop frame", "ndf", "fps"] {
            if text.hasSuffix(suffix) { text = String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces) }
        }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 1 || (parts.count == 2 && !parts[1].isEmpty && parts[1].allSatisfy({ $0 == "0" })) else { return nil }
        return FrameRate.allCases.first { String($0.nominalFPS) == parts.first.map(String.init) }
    }

    public static func export(project: ShowProject, trackID: UUID? = nil) throws -> String {
        _ = try project.validated()
        guard let trackID else { return exportValidated(project: project, tracks: project.tracks) }
        guard let index = project.tracks.firstIndex(where: { $0.id == trackID }) else {
            throw CuePointsCSVError("The selected track is no longer in the project.")
        }
        let number = exportTrackNumbers(project.tracks)[index]
        return exportValidated(project: project, tracks: [project.tracks[index]], trackNumbers: [number])
    }

    /// Retain imported identifiers verbatim. Assign unused numbers for native or duplicated tracks.
    static func exportTrackNumbers(_ tracks: [ShowTrack]) -> [String] {
        var used = Set<String>()
        let reserved = Set(tracks.compactMap { $0.cuePointsCSV?.trackNumber })
        var next = 1
        return tracks.enumerated().map { offset, track in
            if let original = track.cuePointsCSV?.trackNumber, !original.isEmpty, used.insert(original).inserted {
                return original
            }
            next = max(next, offset + 1)
            while used.contains(String(next)) || reserved.contains(String(next)) { next += 1 }
            let assigned = String(next)
            used.insert(assigned)
            return assigned
        }
    }

    /// The caller validates the project once before writing its combined and per-track sheets.
    static func exportValidated(project: ShowProject, tracks: [ShowTrack], trackNumbers: [String]? = nil) -> String {
        let schemas = tracks.map { $0.cuePointsCSV?.headers ?? generic }
        // Start with a Full schema when combining both vendor formats: its split
        // fade and the Generic Fade are the same vendor field, unlike in/out fades.
        var headers = [String]()
        var seen = Set<Field>()
        for column in (schemas.first(where: { $0.contains(where: { Field($0) == .fps }) }) ?? schemas.first ?? generic)
            + schemas.flatMap({ $0 }) {
            if seen.insert(Field(column)).inserted { headers.append(column) }
        }
        let needsNumbers = tracks.contains(where: { $0.name.isEmpty }) || Set(tracks.map(\.name)).count < tracks.count
        if needsNumbers, seen.insert(.trackNumber).inserted { headers.insert("Track Number", at: 0) }
        if Set(tracks.map(\.rate)).count > 1, seen.insert(.fps).inserted { headers.append("Track FPS") }
        if !seen.contains(.notes), tracks.contains(where: { $0.cues.contains(where: { !$0.note.isEmpty }) }) {
            headers.append("Notes")
        }
        let fields = headers.map(Field.init)
        var rows = [headers]
        let numbers = trackNumbers.flatMap { $0.count == tracks.count ? $0 : nil } ?? exportTrackNumbers(tracks)
        for (track, trackNumber) in zip(tracks, numbers) {
            func row(for cue: Cue?) -> [String] {
                let extras = cue?.cuePointsCSV?.extras ?? [:]
                let saved = Dictionary(extras.map { (Field($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
                return fields.map { field in
                    switch field {
                    case .track: return track.name
                    case .trackNumber: return trackNumber
                    case .fps:
                        if let raw = saved[field], raw.isEmpty || parseRate(raw) == track.rate { return raw }
                        return String(track.rate.nominalFPS)
                    case .type:
                        guard let cue else { return "" }
                        let tag = project.tag(for: cue)
                        if let previous = cue.cuePointsCSV, previous.importedTag.id == tag.id,
                           previous.importedTag.displayName == tag.displayName { return previous.originalType }
                        return tag.displayName
                    case .position: return cue.map { Timecode.format(track.timecodeStartFrames + $0.frame, rate: track.rate) } ?? ""
                    case .number: return cue?.number ?? ""
                    case .label: return cue?.label ?? ""
                    case .notes: return cue?.note ?? ""
                    case .splitFade: return saved[field] ?? (cue == nil ? "" : "0")
                    case .extra: return saved[field] ?? ""
                    }
                }
            }
            if track.cues.isEmpty {
                rows.append(row(for: nil))
            } else {
                rows.append(contentsOf: track.cues.map { row(for: $0) })
            }
        }
        return rows.map { row in
            row.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ",")
        }.joined(separator: "\r\n") + "\r\n"
    }

    private static func readRecords(_ data: Data) throws -> [[String]] {
        // Parse UTF-8 octets so CR/LF inside quoted content remains byte-for-byte intact.
        guard String(data: data, encoding: .utf8) != nil else { throw CuePointsCSVError("The CSV must be UTF-8 text.") }
        let bytes = Array(data)
        var i = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        var rows = [[String]](), row = [String](), cell = [UInt8]()
        var quoted = false, closed = false
        func finishCell() {
            row.append(String(decoding: cell, as: UTF8.self))
            cell.removeAll(keepingCapacity: true)
            closed = false
        }
        func finishRow() {
            finishCell()
            if row.count > 1 || !row[0].isEmpty { rows.append(row) }
            row.removeAll(keepingCapacity: true)
        }
        while i < bytes.count {
            let byte = bytes[i]
            i += 1
            if quoted {
                if byte != 34 { cell.append(byte) }
                else if i < bytes.count && bytes[i] == 34 { cell.append(34); i += 1 }
                else { quoted = false; closed = true }
            } else {
                switch byte {
                case 44: finishCell()
                case 13, 10:
                    if byte == 13, i < bytes.count, bytes[i] == 10 { i += 1 }
                    finishRow()
                case 34 where cell.isEmpty && !closed: quoted = true
                case 34: throw CuePointsCSVError("Unexpected quote at CSV record \(rows.count + 1).")
                default:
                    guard !closed else { throw CuePointsCSVError("Unexpected text after a closing quote at CSV record \(rows.count + 1).") }
                    cell.append(byte)
                }
            }
        }
        guard !quoted else { throw CuePointsCSVError("A quoted field is unfinished at CSV record \(rows.count + 1).") }
        if !cell.isEmpty || !row.isEmpty || closed { finishRow() }
        return rows
    }
}
