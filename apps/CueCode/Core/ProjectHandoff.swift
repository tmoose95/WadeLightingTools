import Foundation

struct HandoffPosition: Codable, Equatable, Sendable {
    var trackID: UUID?
    var frame: Int64
}

struct HandoffVersion: Codable, Hashable, Comparable, Sendable {
    let deviceID: UUID
    let counter: Int64

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.counter != rhs.counter { return lhs.counter < rhs.counter }
        return lhs.deviceID.uuidString < rhs.deviceID.uuidString
    }
}

struct HandoffAlternative: Codable, Equatable, Sendable {
    let version: HandoffVersion
    /// The typed field's JSON encoding, retained even when another value is displayed.
    let value: Data
}

struct HandoffConflict: Sendable {
    let row: String
    let field: String
    let alternatives: [HandoffAlternative]
}

enum ProjectHandoffError: Error, LocalizedError {
    case invalidManifest, unrelatedProjects, conflictingDeviceRevision
    var errorDescription: String? {
        switch self {
        case .invalidManifest: return "The project handoff format or its contents could not be read."
        case .unrelatedProjects: return "These handoffs belong to different projects."
        case .conflictingDeviceRevision: return "Two different edits claim the same device revision."
        }
    }
}

/// Dotted version vector plus a multi-value register for each independently
/// editable field. Seeing a newer manifest acknowledges only versions it saw:
/// a disconnected editor's changes survive regardless of arrival order.
struct ProjectHandoff: Codable, Equatable, Sendable {
    private typealias Fields = [String: Data]
    private typealias Snapshot = [String: Fields]
    private struct CueTime: Codable {
        let frames: Int64
        let rate: FrameRate

        func at(_ target: FrameRate) throws -> Int64 {
            guard frames >= -3 * Int64(rate.nominalFPS), frames <= rate.framesPerDay else {
                throw ProjectHandoffError.invalidManifest
            }
            return Int64((Double(frames) * target.framesPerSecond / rate.framesPerSecond).rounded())
        }
    }
    private typealias Registers = [String: [HandoffAlternative]]
    private static let presence = "present"
    private static let yes = Data("true".utf8)
    private static let no = Data("false".utf8)

    private let schemaVersion: Int
    let projectID: UUID
    private(set) var updatedAt: Date
    private var clock: [String: Int64]
    private var rows: [String: Registers]

    init(project: ShowProject, position: HandoffPosition, deviceID: UUID) throws {
        _ = try project.validated()
        schemaVersion = 1
        projectID = project.id
        updatedAt = Date()
        clock = [:]
        rows = [:]
        let version = try advance(deviceID)
        for (key, fields) in try Self.snapshot(project, position) {
            rows[key] = fields.mapValues { [HandoffAlternative(version: version, value: $0)] }
        }
    }

    var conflicts: [HandoffConflict] {
        rows.keys.sorted().flatMap { key in
            (rows[key] ?? [:]).keys.sorted().compactMap { field in
                let values = rows[key]?[field] ?? []
                guard Set(values.map(\.value)).count > 1 else { return nil }
                return HandoffConflict(row: key, field: field, alternatives: values)
            }
        }
    }

    var conflictCount: Int { conflicts.count }

    /// Include alternate and tombstoned media. A later merge may restore a track.
    var mediaFilenames: [String] {
        let names = rows.values.flatMap { fields in
            (fields["track"] ?? []).compactMap { alternative in
                try? JSONDecoder().decode(ShowTrack.self, from: alternative.value).mediaFilename
            }
        }
        return Set(names).sorted()
    }

    mutating func update(project: ShowProject, position: HandoffPosition, deviceID: UUID) throws {
        guard project.id == projectID else { throw ProjectHandoffError.unrelatedProjects }
        _ = try project.validated()
        let current = try self.project
        let currentPosition = try Self.clamped(read("resume", "position"), in: current)
        let nextPosition = Self.clamped(position, in: project)
        guard current != project || currentPosition != nextPosition else { return }
        var next = self
        let version = try next.advance(deviceID)
        if current == project {
            next.rows["resume"]?["position"] = [HandoffAlternative(version: version, value: try Self.encoded(nextPosition))]
            next.updatedAt = Date()
            self = next
            return
        }
        let before = try Self.snapshot(current, currentPosition)
        let after = try Self.snapshot(project, nextPosition)
        let liveValue = [HandoffAlternative(version: version, value: Self.yes)]
        for key in Set(before.keys).union(after.keys) {
            guard before[key] != after[key] else { continue }
            guard let fields = after[key] else {
                next.rows[key, default: [:]][Self.presence] = [HandoffAlternative(version: version, value: Self.no)]
                continue
            }
            next.rows[key, default: [:]][Self.presence] = liveValue
            for (field, value) in fields where before[key]?[field] != value {
                next.rows[key, default: [:]][field] = [HandoffAlternative(version: version, value: value)]
            }
            // Editing a child is also an edit to its parent's existence. A
            // concurrent track/tag deletion cannot orphan the surviving cue.
            if key.hasPrefix("cue/"), let id = UUID(uuidString: String(key.dropFirst(4))),
               let parentData = fields["parent"] {
                let parentID = try JSONDecoder().decode(UUID.self, from: parentData)
                next.rows["track/" + parentID.uuidString, default: [:]][Self.presence] = liveValue
                if let cue = project.tracks.first(where: { $0.id == parentID })?.cues.first(where: { $0.id == id }),
                   let tagID = cue.customTagID {
                    next.rows["tag/" + tagID, default: [:]][Self.presence] = liveValue
                }
            }
        }
        next.updatedAt = Date()
        self = next
    }

    func merging(_ other: Self) throws -> Self {
        guard projectID == other.projectID else { throw ProjectHandoffError.unrelatedProjects }
        try checkFormat()
        try other.checkFormat()
        var merged = self
        merged.clock.merge(other.clock, uniquingKeysWith: max)
        merged.updatedAt = max(updatedAt, other.updatedAt)
        for key in Set(rows.keys).union(other.rows.keys) {
            let a = rows[key] ?? [:], b = other.rows[key] ?? [:]
            var registers = Registers()
            for field in Set(a.keys).union(b.keys) {
                let local = a[field] ?? [], remote = b[field] ?? []
                var surviving = [HandoffVersion: Data]()
                for item in local where remote.contains(where: { $0.version == item.version })
                    || !other.hasSeen(item.version) {
                    surviving[item.version] = item.value
                }
                for item in remote where local.contains(where: { $0.version == item.version })
                    || !hasSeen(item.version) {
                    if let value = surviving[item.version], value != item.value {
                        throw ProjectHandoffError.conflictingDeviceRevision
                    }
                    surviving[item.version] = item.value
                }
                if !surviving.isEmpty {
                    registers[field] = surviving.map { HandoffAlternative(version: $0.key, value: $0.value) }
                        .sorted { $0.version < $1.version }
                }
            }
            merged.rows[key] = registers
        }
        _ = try merged.project
        return merged
    }

    /// Explicit conflict resolution supersedes all observed alternatives for
    /// that field. A concurrent edit from another offline device can still merge.
    mutating func resolve(row: String, field: String, choosing version: HandoffVersion, deviceID: UUID) throws {
        guard let choice = rows[row]?[field]?.first(where: { $0.version == version }) else {
            throw ProjectHandoffError.invalidManifest
        }
        var next = self
        let stamp = try next.advance(deviceID)
        next.rows[row]?[field] = [HandoffAlternative(version: stamp, value: choice.value)]
        next.updatedAt = Date()
        _ = try next.project
        self = next
    }

    private func checkFormat() throws {
        guard schemaVersion == 1, !clock.isEmpty,
              clock.allSatisfy({ UUID(uuidString: $0.key) != nil && $0.value > 0 }),
              rows["project"] != nil else { throw ProjectHandoffError.invalidManifest }
        for fields in rows.values {
            for alternatives in fields.values {
                guard !alternatives.isEmpty, alternatives.allSatisfy({ $0.version.counter > 0 && hasSeen($0.version) }),
                      Set(alternatives.map(\.version)).count == alternatives.count else {
                    throw ProjectHandoffError.invalidManifest
                }
            }
        }
    }

    private mutating func advance(_ device: UUID) throws -> HandoffVersion {
        let last = clock.values.max() ?? 0
        guard last < Int64.max else { throw ProjectHandoffError.invalidManifest }
        clock[device.uuidString] = last + 1
        return HandoffVersion(deviceID: device, counter: last + 1)
    }

    private func hasSeen(_ version: HandoffVersion) -> Bool {
        (clock[version.deviceID.uuidString] ?? 0) >= version.counter
    }

    private func alive(_ key: String) -> Bool {
        rows[key]?[Self.presence]?.contains(where: { $0.value == Self.yes }) == true
    }

    private func read<T: Decodable>(_ key: String, _ field: String, as: T.Type = T.self) throws -> T {
        guard let data = rows[key]?[field]?.max(by: { $0.version < $1.version })?.value else {
            throw ProjectHandoffError.invalidManifest
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static func encoded<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private static func snapshot(_ project: ShowProject, _ position: HandoffPosition) throws -> Snapshot {
        var rows: Snapshot = ["project": [presence: yes, "name": try encoded(project.name),
                                          "order": try encoded(project.tracks.map(\.id)),
                                          "tags": try encoded(project.customTags.map(\.id))],
                              "resume": [presence: yes, "position": try encoded(clamped(position, in: project))]]
        for tag in project.availableTags {
            let key = (tag.builtIn == nil ? "tag/" : "builtin/") + tag.id
            // The original custom-tag register remains the identity and name
            // record. Separate presentation fields merge independently.
            rows[key] = [
                presence: yes, "tag": try encoded(CueTag(id: tag.id, name: tag.displayName)),
                "icon": try encoded(tag.icon), "color": try encoded(tag.paletteColor)
            ]
        }
        for track in project.tracks {
            var base = track
            base.cues = []
            base.name = ""
            base.audioRouting = .stereo
            rows["track/" + track.id.uuidString] = [
                presence: yes, "track": try encoded(base), "name": try encoded(track.name),
                "routing": try encoded(track.audioRouting), "order": try encoded(track.cues.map(\.id))
            ]
            for cue in track.cues {
                var identity = cue
                identity.number = ""
                identity.label = ""
                identity.note = ""
                identity.frame = 0
                rows["cue/" + cue.id.uuidString] = [
                    presence: yes, "cue": try encoded(identity), "parent": try encoded(track.id),
                    "number": try encoded(cue.number), "label": try encoded(cue.label),
                    "note": try encoded(cue.note), "frame": try encoded(CueTime(frames: cue.frame, rate: track.rate))
                ]
            }
        }
        return rows
    }

    private static func ordered<T: Hashable>(_ visible: [T], using preferred: [T], by key: (T) -> String) -> [T] {
        var remaining = Set(visible)
        let preferredVisible = preferred.filter { remaining.remove($0) != nil }
        return preferredVisible + remaining.sorted { key($0) < key($1) }
    }

    var project: ShowProject {
        get throws {
            try checkFormat()
            let name: String = try read("project", "name")
            let tagOrder: [String] = try read("project", "tags")
            let decodedTags = try projectTags(order: tagOrder)
            let tags = decodedTags.filter { $0.builtIn == nil }
            let overrides = decodedTags.filter { tag in
                tag.builtIn.map { tag != CueTag(kind: $0) } ?? false
            }
            var cuesByTrack: [UUID: [UUID: Cue]] = [:]
            var cueTimes: [UUID: CueTime] = [:]
            for key in rows.keys where key.hasPrefix("cue/") && alive(key) {
                var cue: Cue = try read(key, "cue")
                guard key == "cue/" + cue.id.uuidString else { throw ProjectHandoffError.invalidManifest }
                cue.number = try read(key, "number")
                cue.label = try read(key, "label")
                cue.note = try read(key, "note")
                cueTimes[cue.id] = try read(key, "frame")
                let parent: UUID = try read(key, "parent")
                cuesByTrack[parent, default: [:]][cue.id] = cue
            }
            let trackOrder: [UUID] = try read("project", "order")
            let ids = try rows.keys.filter { $0.hasPrefix("track/") && alive($0) }.map { key in
                guard let uuid = UUID(uuidString: String(key.dropFirst(6))) else { throw ProjectHandoffError.invalidManifest }
                return uuid
            }
            var tracks = [ShowTrack]()
            for id in Self.ordered(ids, using: trackOrder, by: \.uuidString) {
                let key = "track/" + id.uuidString
                var track: ShowTrack = try read(key, "track")
                guard track.id == id else { throw ProjectHandoffError.invalidManifest }
                track.name = try read(key, "name")
                track.audioRouting = try read(key, "routing")
                let cues = cuesByTrack[id] ?? [:]
                let order: [UUID] = try read(key, "order")
                track.cues = try Self.ordered(Array(cues.keys), using: order, by: \.uuidString).map { id in
                    guard var cue = cues[id], let time = cueTimes[id] else { throw ProjectHandoffError.invalidManifest }
                    cue.frame = try time.at(track.rate)
                    return cue
                }
                // Keep a cue marked offline when another device shortened the
                // timeline or disabled its pre-roll before seeing that cue.
                if let first = track.cues.map(\.frame).min(), first < -track.configuredPreRollFrames {
                    let fps = Int64(track.rate.nominalFPS)
                    track.preRollEnabled = true
                    track.preRollFrames = ((-first + fps - 1) / fps) * fps
                }
                if let last = track.cues.map(\.frame).max() { track.durationFrames = max(track.durationFrames, last) }
                tracks.append(track)
            }
            return try ShowProject(id: projectID, name: name, tracks: tracks, customTags: tags, builtInTagOverrides: overrides).validated()
        }
    }

    private func projectTags(order: [String]) throws -> [CueTag] {
        let customIDs = rows.keys.filter { $0.hasPrefix("tag/") && alive($0) }.map { String($0.dropFirst(4)) }
        let identifiers = CueKind.allCases.map(\.rawValue) + Self.ordered(customIDs, using: order, by: { $0 })
        let raw = try identifiers.map { id -> CueTag in
            let kind = CueKind(rawValue: id)
            let key = (kind == nil ? "tag/" : "builtin/") + id
            let base: CueTag
            if let kind, rows[key]?["tag"] == nil {
                // Older checkpoints supplied the five departments implicitly.
                base = CueTag(kind: kind)
            } else {
                base = try read(key, "tag")
            }
            guard base.id == id else { throw ProjectHandoffError.invalidManifest }
            let icon: CueTagIcon = rows[key]?["icon"] == nil ? base.icon : try read(key, "icon")
            let color: CueTagColor = rows[key]?["color"] == nil ? base.paletteColor : try read(key, "color")
            return CueTag(id: id, name: base.displayName, icon: icon, color: color)
        }

        // Two devices can independently choose the same label. Keep every ID
        // and cue assignment and suffix only colliding display names. Reserve
        // existing labels up front, including user-chosen names ending in (2).
        let reserved = raw.map(\.displayName)
        var chosen = [String: String]()
        var used = [String]()
        let priority = raw.sorted { a, b in
            func rank(_ tag: CueTag) -> Int {
                guard let kind = tag.builtIn else { return 2 }
                return kind.displayName == tag.displayName ? 0 : 1
            }
            let lhs = rank(a), rhs = rank(b)
            return lhs == rhs ? a.id < b.id : lhs < rhs
        }
        func contains(_ names: [String], _ name: String) -> Bool {
            names.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
        }
        for tag in priority {
            var label = tag.displayName
            if contains(used, label) {
                var number = 2
                repeat {
                    label = "\(tag.displayName) (\(number))"
                    number += 1
                } while contains(reserved, label) || contains(used, label)
            }
            used.append(label)
            chosen[tag.id] = label
        }
        return raw.map { tag in
            CueTag(id: tag.id, name: chosen[tag.id] ?? tag.displayName, icon: tag.icon, color: tag.paletteColor)
        }
    }

    var position: HandoffPosition {
        get throws { try Self.clamped(read("resume", "position"), in: project) }
    }

    private static func clamped(_ position: HandoffPosition, in project: ShowProject) -> HandoffPosition {
        guard let id = position.trackID else { return HandoffPosition(trackID: nil, frame: 0) }
        guard let track = project.tracks.first(where: { $0.id == id }) else {
            return HandoffPosition(trackID: project.tracks.first?.id, frame: project.tracks.first?.firstPlayableFrame ?? 0)
        }
        return HandoffPosition(trackID: id, frame: min(track.durationFrames, max(track.firstPlayableFrame, position.frame)))
    }
}
