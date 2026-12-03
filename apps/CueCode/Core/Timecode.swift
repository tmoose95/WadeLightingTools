import Foundation

/// Integer, non-drop-frame rates supported by this first version.
/// 29.97, drop-frame, and external clock synchronization are intentionally not inferred.
public enum FrameRate: String, Codable, CaseIterable, Identifiable, Sendable {
    case fps24
    case fps25
    case fps30

    public var id: String { rawValue }

    public var nominalFPS: Int {
        switch self {
        case .fps24: return 24
        case .fps25: return 25
        case .fps30: return 30
        }
    }

    public var framesPerSecond: Double { Double(nominalFPS) }
    public var displayName: String { "\(nominalFPS) fps · NDF" }
    public var framesPerDay: Int64 { Int64(nominalFPS) * 86_400 }

    /// Converts elapsed media seconds to a frame index, never a negative or nonfinite value.
    public func frames(forSeconds seconds: Double) -> Int64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let scaled = seconds * framesPerSecond
        guard scaled.isFinite, scaled < Double(Int64.max) else { return Int64.max }
        // The epsilon only corrects floating-point error at an exact frame boundary.
        return Int64(floor(scaled + 0.0000001))
    }

    public func seconds(forFrames frames: Int64) -> Double {
        Double(max(0, frames)) / framesPerSecond
    }
}

public enum TimecodeError: Error, LocalizedError, Equatable {
    case invalidFormat
    case outOfRange

    public var errorDescription: String? {
        switch self {
        case .invalidFormat:
            return "Enter timecode as HH:MM:SS:FF, using two digits in every field."
        case .outOfRange:
            return "Timecode must use hours 00–23, minutes and seconds 00–59, and a valid frame for the selected rate."
        }
    }
}

public enum Timecode {
    /// Formats a 24-hour, non-drop-frame clock, including pre-roll across midnight.
    public static func format(_ frames: Int64, rate: FrameRate) -> String {
        let remainder = frames % rate.framesPerDay
        let wrapped = remainder < 0 ? remainder + rate.framesPerDay : remainder
        let fps = Int64(rate.nominalFPS)
        let ff = wrapped % fps
        let totalSeconds = wrapped / fps
        let ss = totalSeconds % 60
        let mm = (totalSeconds / 60) % 60
        let hh = totalSeconds / 3_600
        func padded(_ value: Int64) -> String {
            value < 10 ? "0\(value)" : String(value)
        }
        return [hh, mm, ss, ff].map(padded).joined(separator: ":")
    }

    /// Formats a signed elapsed position or duration without a 24-hour wrap.
    public static func formatPosition(_ frames: Int64, rate: FrameRate) -> String {
        let magnitude = frames.magnitude
        let fps = UInt64(rate.nominalFPS)
        let seconds = magnitude / fps
        func padded(_ value: UInt64) -> String { value < 10 ? "0\(value)" : String(value) }
        let fields = [seconds / 3_600, (seconds / 60) % 60, seconds % 60, magnitude % fps]
        return (frames < 0 ? "-" : "") + fields.map(padded).joined(separator: ":")
    }

    /// Accepts exactly HH:MM:SS:FF. Semicolons and unsupported rates are not guessed.
    public static func parse(_ string: String, rate: FrameRate) throws -> Int64 {
        let bytes = Array(string.utf8)
        guard bytes.count == 11,
              bytes[2] == 58, bytes[5] == 58, bytes[8] == 58 else {
            throw TimecodeError.invalidFormat
        }
        let positions = [0, 1, 3, 4, 6, 7, 9, 10]
        guard positions.allSatisfy({ bytes[$0] >= 48 && bytes[$0] <= 57 }) else {
            throw TimecodeError.invalidFormat
        }
        func field(_ offset: Int) -> Int64 {
            Int64(bytes[offset] - 48) * 10 + Int64(bytes[offset + 1] - 48)
        }
        let hh = field(0), mm = field(3), ss = field(6), ff = field(9)
        guard hh < 24, mm < 60, ss < 60, ff < Int64(rate.nominalFPS) else {
            throw TimecodeError.outOfRange
        }
        return ((hh * 60 + mm) * 60 + ss) * Int64(rate.nominalFPS) + ff
    }
}
