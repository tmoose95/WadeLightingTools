import Foundation

public enum CueCSV {
    /// Returns RFC 4180-style UTF-8 text with CRLF records. All fields are quoted.
    /// User-entered strings are protected from spreadsheet formula interpretation.
    public static func export(project: ShowProject) -> String {
        var rows: [[String]] = [["Project", "Track", "Rate", "Timecode", "Cue", "Department", "Label", "Notes"]]
        for track in project.tracks {
            for cue in track.sortedCues {
                let sum = track.timecodeStartFrames.addingReportingOverflow(cue.frame)
                let absoluteFrame = sum.overflow ? Int64.max : sum.partialValue
                rows.append([
                    protected(project.name),
                    protected(track.name),
                    track.rate.displayName,
                    Timecode.format(absoluteFrame, rate: track.rate),
                    protected(cue.number),
                    protected(project.tag(for: cue).displayName),
                    protected(cue.label),
                    protected(cue.note)
                ])
            }
        }
        return rows.map { $0.map(quoted).joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
    }

    private static func protected(_ value: String) -> String {
        // Formula markers can be hidden behind leading spaces/control characters.
        let meaningful = value.unicodeScalars.drop(while: {
            CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
        })
        let formulaMarkers: Set<Unicode.Scalar> = ["=", "+", "-", "@"]
        let beginsWithControl = value.unicodeScalars.first.map {
            CharacterSet.controlCharacters.contains($0)
        } ?? false
        if beginsWithControl || meaningful.first.map({ formulaMarkers.contains($0) }) == true {
            return "'" + value
        }
        return value
    }

    private static func quoted(_ value: String) -> String {
        // Normalize embedded line breaks as well as record separators.
        let normalized = value.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r\n")
        return "\"" + normalized.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
