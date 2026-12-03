import Foundation

public enum CueKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case lighting
    case video
    case audio
    case stage
    case note

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .lighting: return "Lighting"
        case .video: return "Video"
        case .audio: return "Audio"
        case .stage: return "Stage"
        case .note: return "Note"
        }
    }

    public var symbolName: String {
        switch self {
        case .lighting: return "lightbulb.fill"
        case .video: return "play.rectangle.fill"
        case .audio: return "waveform"
        case .stage: return "person.fill"
        case .note: return "note.text"
        }
    }
}

public enum CueTagColor: String, CaseIterable, Codable, Identifiable, Sendable {
    case amber, blue, green, purple, gray, teal, red, pink, orange
    public var id: String { rawValue }
    public var displayName: String { rawValue.capitalized }
}

public enum CueTagIcon: String, CaseIterable, Codable, Identifiable, Sendable {
    case light = "lightbulb.fill"
    case video = "play.rectangle.fill"
    case audio = "waveform"
    case stage = "person.fill"
    case note = "note.text"
    case tag = "tag.fill"
    case flag = "flag.fill"
    case star = "star.fill"
    case camera = "camera.fill"
    case music = "music.note"
    case mic = "mic.fill"
    case bolt = "bolt.fill"
    case clock = "clock.fill"
    case headphones = "headphones"
    case sparkle = "sparkles"

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .light: return "Light bulb"
        case .video: return "Video screen"
        case .audio: return "Waveform"
        case .stage: return "Person"
        case .note: return "Note"
        case .tag: return "Tag"
        case .flag: return "Flag"
        case .star: return "Star"
        case .camera: return "Camera"
        case .music: return "Music note"
        case .mic: return "Microphone"
        case .bolt: return "Lightning bolt"
        case .clock: return "Clock"
        case .headphones: return "Headphones"
        case .sparkle: return "Sparkles"
        }
    }
}

/// Cues keep the original department identifier or custom UUID through every
/// appearance change. Older saved tags contain just an ID and display name.
public struct CueTag: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let displayName: String
    private let iconOverride: CueTagIcon?
    private let colorOverride: CueTagColor?
    public var builtIn: CueKind? { CueKind(rawValue: id) }
    public var icon: CueTagIcon { iconOverride ?? Self.defaultIcon(builtIn) }
    public var paletteColor: CueTagColor { colorOverride ?? Self.defaultColor(builtIn) }
    public var symbolName: String { icon.rawValue }

    public init(kind: CueKind) {
        self.init(id: kind.rawValue, name: kind.displayName)
    }

    init(id: String, name: String, icon: CueTagIcon? = nil, color: CueTagColor? = nil) {
        self.id = id
        displayName = name
        let kind = CueKind(rawValue: id)
        iconOverride = icon == Self.defaultIcon(kind) ? nil : icon
        colorOverride = color == Self.defaultColor(kind) ? nil : color
    }

    private static func defaultIcon(_ kind: CueKind?) -> CueTagIcon {
        kind.flatMap { CueTagIcon(rawValue: $0.symbolName) } ?? .tag
    }

    private static func defaultColor(_ kind: CueKind?) -> CueTagColor {
        switch kind {
        case .lighting: return .amber
        case .video: return .blue
        case .audio: return .green
        case .stage: return .purple
        case .note: return .gray
        case nil: return .teal
        }
    }
}

public struct Cue: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var number: String
    public var label: String
    public var kind: CueKind {
        didSet { customTagID = nil }
    }
    public private(set) var customTagID: String?
    public var tagID: String { customTagID ?? kind.rawValue }

    public mutating func assign(tag: CueTag) {
        kind = tag.builtIn ?? .note
        if tag.builtIn == nil { customTagID = tag.id }
    }
    /// Elapsed frame position relative to the beginning of this track.
    public var frame: Int64
    public var note: String
    // Keep source-only columns attached to the cue UUID through edits and handoff.
    var cuePointsCSV: CuePointsCueMetadata?

    public init(
        id: UUID = UUID(), number: String = "1", label: String = "New cue",
        kind: CueKind = .lighting, frame: Int64 = 0, note: String = ""
    ) {
        self.id = id
        self.number = number
        self.label = label
        self.kind = kind
        self.frame = frame
        self.note = note
    }
}

public struct ShowTrack: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var rate: FrameRate
    public var durationFrames: Int64
    /// Clock label at the first media sample; generated pre-roll precedes this value.
    public var timecodeStartFrames: Int64
    /// A single filename within the app's Media directory; never an arbitrary path.
    public var mediaFilename: String?
    public var isVideo: Bool
    public var cues: [Cue]
    public var audioRouting: AudioRouting
    public var preRollEnabled: Bool
    public var preRollFrames: Int64
    var cuePointsCSV: CuePointsTrackMetadata?

    /// Annotations retain their addresses when generated pre-roll is temporarily inactive.
    public var configuredPreRollFrames: Int64 {
        preRollEnabled ? min(max(0, preRollFrames), Int64(rate.nominalFPS) * 3) : 0
    }
    public var effectivePreRollFrames: Int64 {
        audioRouting.generatorEnabled ? configuredPreRollFrames : 0
    }
    public var firstPlayableFrame: Int64 { -effectivePreRollFrames }

    public init(
        id: UUID = UUID(), name: String = "Untitled track", rate: FrameRate = .fps30,
        durationFrames: Int64 = 0, timecodeStartFrames: Int64 = 0,
        mediaFilename: String? = nil, isVideo: Bool = false, cues: [Cue] = [],
        audioRouting: AudioRouting = .stereo, preRollEnabled: Bool = false, preRollFrames: Int64 = 0
    ) {
        self.id = id
        self.name = name
        self.rate = rate
        self.durationFrames = durationFrames
        self.timecodeStartFrames = timecodeStartFrames
        self.mediaFilename = mediaFilename
        self.isVideo = isVideo
        self.cues = cues
        self.audioRouting = audioRouting
        self.preRollEnabled = preRollEnabled
        self.preRollFrames = preRollFrames
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, rate, durationFrames, timecodeStartFrames, mediaFilename, isVideo, cues
        case audioRouting, preRollEnabled, preRollFrames, cuePointsCSV
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        rate = try values.decode(FrameRate.self, forKey: .rate)
        durationFrames = try values.decode(Int64.self, forKey: .durationFrames)
        timecodeStartFrames = try values.decode(Int64.self, forKey: .timecodeStartFrames)
        mediaFilename = try values.decodeIfPresent(String.self, forKey: .mediaFilename)
        isVideo = try values.decode(Bool.self, forKey: .isVideo)
        cues = try values.decode([Cue].self, forKey: .cues)
        audioRouting = try values.decodeIfPresent(AudioRouting.self, forKey: .audioRouting) ?? .stereo
        preRollEnabled = try values.decodeIfPresent(Bool.self, forKey: .preRollEnabled) ?? false
        preRollFrames = try values.decodeIfPresent(Int64.self, forKey: .preRollFrames) ?? 0
        cuePointsCSV = try values.decodeIfPresent(CuePointsTrackMetadata.self, forKey: .cuePointsCSV)
    }

    /// Equal-time cues preserve their insertion order.
    public var sortedCues: [Cue] {
        cues.enumerated().sorted { lhs, rhs in
            lhs.element.frame == rhs.element.frame
                ? lhs.offset < rhs.offset
                : lhs.element.frame < rhs.element.frame
        }.map { $0.element }
    }
}

public enum ProjectValidationError: Error, LocalizedError, Equatable {
    case unsupportedSchema(Int)
    case duplicateIdentifier
    case invalidDuration(String)
    case invalidStart(String)
    case invalidCuePosition(String)
    case invalidMediaFilename
    case invalidPreRoll(String)
    case invalidTagName
    case invalidTagReference

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchema(let version):
            return "Project format version \(version) is not supported by this version of CodeCues."
        case .duplicateIdentifier:
            return "The project contains duplicate identifiers."
        case .invalidDuration(let track):
            return "Track “\(track)” has a duration outside the supported range of zero to 24 hours."
        case .invalidStart(let track):
            return "Track “\(track)” has a start timecode outside the 24-hour clock."
        case .invalidCuePosition(let cue):
            return "Cue “\(cue)” is outside the track and its configured pre-roll. Move the cue before shortening its pre-roll."
        case .invalidMediaFilename:
            return "A media reference is not a valid local filename."
        case .invalidPreRoll(let track):
            return "Track “\(track)” must use zero, one, two, or three seconds of pre-roll, with a combined duration no longer than 24 hours."
        case .invalidTagName:
            return "Enter a unique tag name on a single line."
        case .invalidTagReference:
            return "A cue refers to a tag that is missing from this project."
        }
    }
}

public struct ShowProject: Identifiable, Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var id: UUID
    public var name: String
    public var tracks: [ShowTrack]
    public private(set) var customTags: [CueTag]
    public private(set) var builtInTagOverrides: [CueTag]
    public var availableTags: [CueTag] {
        CueKind.allCases.map { kind in
            builtInTagOverrides.first(where: { $0.id == kind.rawValue }) ?? CueTag(kind: kind)
        } + customTags
    }

    public init(
        schemaVersion: Int = 2, id: UUID = UUID(), name: String = "Untitled project",
        tracks: [ShowTrack] = [], customTags: [CueTag] = [], builtInTagOverrides: [CueTag] = []
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.name = name
        self.tracks = tracks
        self.customTags = customTags
        self.builtInTagOverrides = Self.sortedOverrides(builtInTagOverrides)
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, name, tracks, customTags, builtInTagOverrides
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let version = try values.decode(Int.self, forKey: .schemaVersion)
        guard version == 1 || version == 2 else { throw ProjectValidationError.unsupportedSchema(version) }
        schemaVersion = 2
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        tracks = try values.decode([ShowTrack].self, forKey: .tracks)
        customTags = version == 1 ? [] : try values.decode([CueTag].self, forKey: .customTags)
        builtInTagOverrides = version == 1 ? [] : Self.sortedOverrides(try values.decodeIfPresent([CueTag].self, forKey: .builtInTagOverrides) ?? [])
    }

    public func tag(for cue: Cue) -> CueTag {
        if let id = cue.customTagID, let custom = customTags.first(where: { $0.id == id }) { return custom }
        return builtInTagOverrides.first(where: { $0.id == cue.kind.rawValue }) ?? CueTag(kind: cue.kind)
    }

    @discardableResult
    public mutating func addCustomTag(named input: String) throws -> CueTag {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidTagName(name) else { throw ProjectValidationError.invalidTagName }
        if let existing = availableTags.first(where: { $0.displayName.caseInsensitiveCompare(name) == .orderedSame }) {
            return existing
        }
        return try createTag(named: name, icon: .tag, color: .teal)
    }

    @discardableResult
    public mutating func createTag(named input: String, icon: CueTagIcon, color: CueTagColor) throws -> CueTag {
        let name = try uniqueTagName(input, excluding: nil)
        let tag = CueTag(id: UUID().uuidString, name: name, icon: icon, color: color)
        customTags.append(tag)
        schemaVersion = 2
        return tag
    }

    @discardableResult
    public mutating func updateTag(id: String, name input: String, icon: CueTagIcon, color: CueTagColor) throws -> CueTag {
        guard availableTags.contains(where: { $0.id == id }) else { throw ProjectValidationError.invalidTagReference }
        let name = try uniqueTagName(input, excluding: id)
        let edited = CueTag(id: id, name: name, icon: icon, color: color)
        if let kind = edited.builtIn {
            builtInTagOverrides.removeAll { $0.id == id }
            if edited != CueTag(kind: kind) { builtInTagOverrides.append(edited) }
            builtInTagOverrides = Self.sortedOverrides(builtInTagOverrides)
        } else if let index = customTags.firstIndex(where: { $0.id == id }) {
            customTags[index] = edited
        }
        schemaVersion = 2
        return edited
    }

    private func uniqueTagName(_ input: String, excluding id: String?) throws -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidTagName(name),
              !availableTags.contains(where: { $0.id != id && $0.displayName.caseInsensitiveCompare(name) == .orderedSame })
        else { throw ProjectValidationError.invalidTagName }
        return name
    }

    private static func sortedOverrides(_ tags: [CueTag]) -> [CueTag] {
        tags.sorted { $0.id < $1.id }
    }

    private static func isValidTagName(_ name: String) -> Bool {
        !name.isEmpty && name.trimmingCharacters(in: .whitespacesAndNewlines) == name
            && name.rangeOfCharacter(from: .controlCharacters) == nil && name.rangeOfCharacter(from: .newlines) == nil
    }

    /// Validates persisted/imported content before it can be used for media access or editing.
    @discardableResult
    public func validated() throws -> ShowProject {
        guard schemaVersion == 2 || (schemaVersion == 1 && customTags.isEmpty && builtInTagOverrides.isEmpty) else {
            throw ProjectValidationError.unsupportedSchema(schemaVersion)
        }
        var identifiers: Set<UUID> = [id]
        let tagIDs = Set(customTags.map(\.id))
        guard builtInTagOverrides.allSatisfy({ $0.builtIn != nil }),
              Set(builtInTagOverrides.map(\.id)).count == builtInTagOverrides.count else {
            throw ProjectValidationError.invalidTagReference
        }
        var tagNames = [String]()
        for tag in customTags {
            guard let uuid = UUID(uuidString: tag.id), identifiers.insert(uuid).inserted else {
                throw ProjectValidationError.duplicateIdentifier
            }
        }
        for tag in availableTags {
            let name = tag.displayName
            guard Self.isValidTagName(name),
                  !tagNames.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw ProjectValidationError.invalidTagName
            }
            tagNames.append(name)
        }
        for track in tracks {
            guard identifiers.insert(track.id).inserted else {
                throw ProjectValidationError.duplicateIdentifier
            }
            guard track.durationFrames >= 0, track.durationFrames <= track.rate.framesPerDay else {
                throw ProjectValidationError.invalidDuration(track.name)
            }
            let allowedPreRoll = [Int64(0), Int64(track.rate.nominalFPS), Int64(track.rate.nominalFPS) * 2, Int64(track.rate.nominalFPS) * 3]
            guard allowedPreRoll.contains(track.preRollFrames),
                  track.effectivePreRollFrames <= track.rate.framesPerDay - track.durationFrames else {
                throw ProjectValidationError.invalidPreRoll(track.name)
            }
            try track.audioRouting.validated(channelCount: track.audioRouting.channels.count)
            guard track.timecodeStartFrames >= 0,
                  track.timecodeStartFrames < track.rate.framesPerDay else {
                throw ProjectValidationError.invalidStart(track.name)
            }
            if let filename = track.mediaFilename {
                guard Self.isSafeMediaFilename(filename) else {
                    throw ProjectValidationError.invalidMediaFilename
                }
            }
            for cue in track.cues {
                if let tagID = cue.customTagID, !tagIDs.contains(tagID) {
                    throw ProjectValidationError.invalidTagReference
                }
                guard identifiers.insert(cue.id).inserted else {
                    throw ProjectValidationError.duplicateIdentifier
                }
                guard cue.frame >= -track.configuredPreRollFrames, cue.frame <= track.durationFrames else {
                    throw ProjectValidationError.invalidCuePosition(cue.label)
                }
            }
        }
        return self
    }

    private static func isSafeMediaFilename(_ filename: String) -> Bool {
        guard !filename.isEmpty,
              filename != ".", filename != "..",
              !filename.hasPrefix("."),
              !filename.contains("/"), !filename.contains("\\"),
              !filename.contains(":"), !filename.contains("%"),
              !filename.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              filename.trimmingCharacters(in: .whitespacesAndNewlines) == filename else {
            return false
        }
        return true
    }

    public static func demo() -> ShowProject {
        let rate = FrameRate.fps30
        func cue(_ number: String, _ seconds: Double, _ label: String, _ kind: CueKind, _ note: String = "") -> Cue {
            Cue(number: number, label: label, kind: kind, frame: rate.frames(forSeconds: seconds), note: note)
        }
        let practice = ShowTrack(
            name: "Practice · 120 BPM", rate: rate,
            durationFrames: rate.frames(forSeconds: 96),
            timecodeStartFrames: rate.frames(forSeconds: 3_600),
            mediaFilename: "Practice.wav", isVideo: false,
            cues: [
                cue("1", 0, "Opening silhouette", .lighting, "Low backlight. Keep the downstage edge clear."),
                cue("2", 12, "Reveal the image", .video, "Fade from black to the opening texture."),
                cue("3", 24, "Verse look", .lighting, "Cool side light; soft movement."),
                cue("4", 36, "Check the transition", .note, "Rehearsal note: confirm the change against the track."),
                cue("5", 48, "Chorus lift", .lighting, "Open to full stage width."),
                cue("6", 60, "Switch to wide content", .video, "Hold the wide composition through the next phrase."),
                cue("7", 72, "Breakdown", .lighting, "Pull front light down; maintain the backlight shape."),
                cue("8", 90, "End look", .lighting, "Hold through the final six seconds; fade manually in rehearsal.")
            ]
        )
        return ShowProject(name: "Practice project", tracks: [practice])
    }
}
