import Foundation

enum GrandMA3ExportError: LocalizedError {
    case emptyProject
    case invalidText

    var errorDescription: String? {
        switch self {
        case .emptyProject: return "Add a track before exporting to grandMA3."
        case .invalidText: return "A name or note contains a control character that XML cannot represent."
        }
    }
}

enum GrandMA3Export {
    static func xml(for project: ShowProject) throws -> String {
        _ = try project.validated()
        guard !project.tracks.isEmpty else { throw GrandMA3ExportError.emptyProject }
        var groups: [String] = []
        var endMilliseconds: Int64 = 1
        for track in project.tracks {
            let fps = Int64(track.rate.nominalFPS)
            let start = track.timecodeStartFrames
            let day = track.rate.framesPerDay
            let last = start + track.durationFrames
            let crossesMidnight = last >= day || start < track.configuredPreRollFrames
            let end = crossesMidnight ? day : last
            endMilliseconds = max(endMilliseconds, milliseconds(frames: end, fps: fps))
            groups.append("    <TrackGroup Name=\"\(try attribute(track.name))\" Play=\"\" Rec=\"\">")
            groups.append("      <MarkerTrack Name=\"Marker\"/>")
            groups.append("      <Track Name=\"Cue points\" Guid=\"\(guid(track.id))\" Play=\"\" Rec=\"\">")
            for cue in track.sortedCues {
                let frame = ((start + cue.frame) % day + day) % day
                let instant = milliseconds(frames: frame, fps: fps)
                let next = milliseconds(frames: frame + 1, fps: fps)
                let note = "Cue " + cue.number + " · " + project.tag(for: cue).displayName
                    + (cue.note.isEmpty ? "" : "\n" + cue.note)
                groups.append("        <TimeRange Name=\"\(try attribute(cue.label))\" Guid=\"\(guid(cue.id))\" Note=\"\(try attribute(note))\" Start=\"\(time(instant))\" Duration=\"\(time(next - instant))\" Play=\"\" Rec=\"\"/>")
                endMilliseconds = max(endMilliseconds, next)
            }
            groups.append("      </Track>")
            groups.append("    </TrackGroup>")
        }
        let rates = Set(project.tracks.map(\.rate))
        let readout = rates.count == 1 ? "\(project.tracks[0].rate.nominalFPS) fps" : "Seconds"
        let start = [
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
            "<GMA3 DataVersion=\"2.5.1.0\">",
            "  <Timecode Name=\"\(try attribute(project.name))\" Guid=\"\(guid(project.id))\" Duration=\"\(time(endMilliseconds))\" FrameReadout=\"\(readout)\" AutoStart=\"No\">"
        ]
        return (start + groups + ["  </Timecode>", "</GMA3>", ""]).joined(separator: "\n")
    }

    // MA displays time to milliseconds in its native XML. Round each absolute
    // frame independently so 24 and 30 fps never accumulate rounding error.
    private static func milliseconds(frames: Int64, fps: Int64) -> Int64 {
        (frames * 1_000 + fps / 2) / fps
    }

    private static func time(_ milliseconds: Int64) -> String {
        let seconds = milliseconds / 1_000
        let days = seconds / 86_400
        let hours = seconds / 3_600 % 24
        let minutes = seconds / 60 % 60
        func padded(_ value: Int64, to width: Int) -> String {
            let digits = String(value)
            return String(repeating: "0", count: max(0, width - digits.count)) + digits
        }
        var text = days > 0 ? "\(days)d" : ""
        if seconds >= 3_600 { text += (days > 0 ? padded(hours, to: 2) : String(hours)) + "h" }
        if seconds >= 60 { text += (seconds >= 3_600 ? padded(minutes, to: 2) : String(minutes)) + "m" }
        return text + padded(seconds % 60, to: seconds >= 60 ? 2 : 1) + "." + padded(milliseconds % 1_000, to: 3)
    }

    private static func guid(_ id: UUID) -> String {
        withUnsafeBytes(of: id.uuid) { bytes in bytes.map { String(format: "%02X", $0) }.joined(separator: " ") }
    }

    private static func attribute(_ string: String) throws -> String {
        var result = ""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&apos;"
            case "\t": result += "&#9;"
            case "\n": result += "&#10;"
            case "\r": result += "&#13;"
            default:
                switch scalar.value {
                case 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF:
                    result.unicodeScalars.append(scalar)
                default: throw GrandMA3ExportError.invalidText
                }
            }
        }
        return result
    }
}
