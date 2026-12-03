import Foundation
import UniformTypeIdentifiers

struct CuePointsMediaMatches: Sendable {
    var matched: [Int: URL] = [:]
    var ambiguous: Set<Int> = []
}

enum CuePointsMediaFolder {
    /// The caller holds the picked folder's security scope for enumeration and subsequent copying.
    static func inspect(in directory: URL, trackNames: [String]) throws -> CuePointsMediaMatches {
        let files = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        let children = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: .skipsHiddenFiles)
        let assets: [URL]
        if let bundle = children.first(where: { $0.lastPathComponent == "CP_Media_Bundle" }),
           try bundle.resourceValues(forKeys: Set(keys)).isDirectory == true,
           try bundle.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true {
            assets = try files.contentsOfDirectory(at: bundle, includingPropertiesForKeys: keys, options: .skipsHiddenFiles)
        } else {
            assets = children
        }

        let knownExtensions: Set<String> = ["wav", "wave", "aif", "aiff", "aifc", "caf", "mp3", "aac", "m4a", "flac", "mp4", "m4v", "mov"]
        let media = try assets.filter { url in
            let values = try url.resourceValues(forKeys: Set(keys))
            guard values.isRegularFile == true, values.isSymbolicLink != true else { return false }
            let ext = url.pathExtension.lowercased()
            if knownExtensions.contains(ext) { return true }
            guard let type = UTType(filenameExtension: ext) else { return false }
            return type.conforms(to: .audio) || type.conforms(to: .movie)
        }
        let byFilename = Dictionary(grouping: media) { normalized($0.lastPathComponent) }
        let byStem = Dictionary(grouping: media) { normalized($0.deletingPathExtension().lastPathComponent) }
        var result = CuePointsMediaMatches()
        var claims: [URL: [Int]] = [:]
        for (index, name) in trackNames.enumerated() {
            let key = normalized(name)
            let candidates = byFilename[key] ?? byStem[key] ?? []
            if candidates.count > 1 { result.ambiguous.insert(index) }
            if candidates.count == 1 { claims[candidates[0], default: []].append(index) }
        }
        for (file, indices) in claims {
            if indices.count == 1 { result.matched[indices[0]] = file }
            else { result.ambiguous.formUnion(indices) }
        }
        return result
    }

    static func matches(in directory: URL, trackNames: [String]) throws -> [Int: URL] {
        try inspect(in: directory, trackNames: trackNames).matched
    }

    fileprivate static func normalized(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased(with: Locale(identifier: "en_US_POSIX"))
    }
}

enum CuePointsFolderError: LocalizedError {
    case mediaUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .mediaUnavailable(let track):
            return "The media for “\(track)” is unavailable on this device. Download or relink it, or export the cue sheets as CSV."
        }
    }
}

enum CuePointsFolderExport {
    /// Writes under an unused directory name and publishes it only after every asset and sheet succeeds.
    static func write(project: ShowProject, media: [UUID: URL], to directory: URL) throws -> URL {
        let access = directory.startAccessingSecurityScopedResource()
        defer { if access { directory.stopAccessingSecurityScopedResource() } }
        var result: Result<URL, Error>?
        var error: NSError?
        NSFileCoordinator().coordinate(writingItemAt: directory, options: .forMerging, error: &error) { parent in
            result = Result { try writeContents(project: project, media: media, under: parent) }
        }
        if let error { throw error }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        return try result.get()
    }

    private static func writeContents(project: ShowProject, media: [UUID: URL], under parent: URL) throws -> URL {
        try project.validated()
        let files = FileManager.default
        let name = safeName(project.name, fallback: "Project") + " - CuePoints CSV"
        var destination = parent.appendingPathComponent(name, isDirectory: true)
        var suffix = 2
        while files.fileExists(atPath: destination.path) {
            destination = parent.appendingPathComponent("\(name) (\(suffix))", isDirectory: true)
            suffix += 1
        }
        let staging = parent.appendingPathComponent(".codecues-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: staging) }
        let sheets = staging.appendingPathComponent("Cue Sheets", isDirectory: true)
        let assets = staging.appendingPathComponent("CP_Media_Bundle", isDirectory: true)
        try files.createDirectory(at: sheets, withIntermediateDirectories: false)
        try files.createDirectory(at: assets, withIntermediateDirectories: false)
        let trackNumbers = CuePointsCSV.exportTrackNumbers(project.tracks)
        let projectCSV = CuePointsCSV.exportValidated(project: project, tracks: project.tracks, trackNumbers: trackNumbers)
        try Data(projectCSV.utf8).write(to: staging.appendingPathComponent("Project.csv"))
        var trackList = [["Order", "Track Number", "Track Name", "Track FPS", "Music Start", "Cue Sheet", "Media File"]]
        var usedMediaNames = Set<String>()
        for (i, track) in project.tracks.enumerated() {
            try Task.checkCancellation()
            let stem = safeName(track.name, fallback: "Track")
            let numbered = String(format: "%03d", i + 1) + " - " + stem
            let sheet = numbered + ".csv"
            let csv = CuePointsCSV.exportValidated(project: project, tracks: [track], trackNumbers: [trackNumbers[i]])
            try Data(csv.utf8).write(to: sheets.appendingPathComponent(sheet))

            var mediaFile = ""
            if track.mediaFilename != nil {
                guard let url = media[track.id] else { throw CuePointsFolderError.mediaUnavailable(track.name) }
                let ext = url.pathExtension
                let fileSuffix = ext.isEmpty ? "" : "." + ext
                let stemIncludesExtension = !ext.isEmpty && stem.lowercased().hasSuffix(fileSuffix.lowercased())
                let base = stemIncludesExtension ? String(stem.dropLast(fileSuffix.count)) : stem
                mediaFile = base + fileSuffix
                var count = 2
                while !usedMediaNames.insert(CuePointsMediaFolder.normalized(mediaFile)).inserted {
                    mediaFile = "\(base) (\(count))" + fileSuffix
                    count += 1
                }
                try files.copyItem(at: url, to: assets.appendingPathComponent(mediaFile))
            }
            trackList.append([String(i + 1), trackNumbers[i], track.name, String(track.rate.nominalFPS),
                              Timecode.format(track.timecodeStartFrames, rate: track.rate), sheet, mediaFile])
        }
        let listing = trackList.map { row in row.map { CueCSV.quoted(CueCSV.protected($0)) }.joined(separator: ",") }
        try Data((listing.joined(separator: "\r\n") + "\r\n").utf8).write(to: staging.appendingPathComponent("Track List.csv"))
        try Task.checkCancellation()
        try files.moveItem(at: staging, to: destination)
        return destination
    }

    private static func safeName(_ name: String, fallback: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|%").union(.controlCharacters)
        let cleaned = name.components(separatedBy: forbidden).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        var result = ""
        for character in cleaned {
            guard result.utf8.count + String(character).utf8.count <= 120 else { break }
            result.append(character)
        }
        return result.isEmpty ? fallback : result
    }
}

extension AppStore {
    func exportCuePointsFolder(to directory: URL) async throws -> URL {
        guard activeProjectID == project.id else { throw LocalLibraryError.noSelection }
        let snapshot = project
        var media: [UUID: URL] = [:]
        for track in snapshot.tracks { media[track.id] = mediaURL(for: track) }
        do {
            let export = Task.detached(priority: .userInitiated) {
                try CuePointsFolderExport.write(project: snapshot, media: media, to: directory)
            }
            let url = try await withTaskCancellationHandler { try await export.value } onCancel: { export.cancel() }
            DebugLog.shared.record("project", "cuepoints_folder_exported", details: [
                "tracks": String(snapshot.tracks.count), "media": String(media.count)
            ])
            return url
        } catch {
            DebugLog.shared.record("project", "cuepoints_folder_export_failed", details: diagnosticErrorFields(error))
            throw error
        }
    }
}
