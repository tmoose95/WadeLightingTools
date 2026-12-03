import Combine
import Foundation

/// The bookmark is device-local. The linked file contains only the diagnostic report.
private struct DebugReportLink: Codable, Sendable {
    var bookmark: Data
    var folderName: String
    let filename: String
    var automaticallyUpdates: Bool
}

private enum DebugFolderError: LocalizedError {
    case accessDenied
    case invalidFilename

    var errorDescription: String? {
        switch self {
        case .accessDenied: return "CueCode needs permission to write to the debug folder. Choose the folder again."
        case .invalidFilename: return "The saved report link is invalid. Choose the debug folder again."
        }
    }
}

/// iCloud coordination can wait on a provider. Serialize its writes away from the UI.
private actor DebugReportFileAccess {
    func write(_ report: DebugReport, existing: DebugReportLink?, pickedFolder: URL?) throws -> DebugReportLink {
        var stale = false
        let folder: URL
        if let pickedFolder {
            folder = pickedFolder
        } else if let existing {
            folder = try URL(resolvingBookmarkData: existing.bookmark, options: .withoutUI,
                             relativeTo: nil, bookmarkDataIsStale: &stale)
        } else {
            throw DebugFolderError.accessDenied
        }
        guard folder.startAccessingSecurityScopedResource() else { throw DebugFolderError.accessDenied }
        defer { folder.stopAccessingSecurityScopedResource() }

        let bookmark: Data
        if let existing, pickedFolder == nil, !stale {
            bookmark = existing.bookmark
        } else {
            // iOS embeds the picker grant in this folder bookmark.
            bookmark = try folder.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        }

        let filename: String
        if let existing, pickedFolder == nil {
            let name = existing.filename
            guard name.hasPrefix("CueCode-Debug-"), name.hasSuffix(".json"),
                  !name.contains("/"), !name.contains("\\") else { throw DebugFolderError.invalidFilename }
            try report.replace(at: folder.appendingPathComponent(name))
            filename = name
        } else {
            filename = try report.write(to: folder).lastPathComponent
        }
        return DebugReportLink(bookmark: bookmark, folderName: folder.lastPathComponent,
                               filename: filename, automaticallyUpdates: existing?.automaticallyUpdates ?? true)
    }
}

@MainActor
final class DebugReportSettings: ObservableObject {
    @Published private var link: DebugReportLink?
    @Published private(set) var isSaving = false
    @Published private(set) var lastSaved: Date?
    @Published var errorMessage: String?

    private let defaults: UserDefaults
    private let key = "CueCode.debugReportLink"
    private let files = DebugReportFileAccess()
    private weak var store: AppStore?
    private weak var playback: PlaybackController?
    // A late automatic write must not restore a link the programmer just changed.
    private var revision = 0

    var hasFolder: Bool { link != nil }
    var folderName: String? { link?.folderName }
    var filename: String? { link?.filename }
    var automaticallyUpdates: Bool { link?.automaticallyUpdates ?? false }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key) {
            do { link = try JSONDecoder().decode(DebugReportLink.self, from: data) }
            catch { errorMessage = "Choose the debug folder again to reconnect your report." }
        }
    }

    func attach(store: AppStore, playback: PlaybackController) {
        guard self.store !== store || self.playback !== playback else { return }
        self.store = store
        self.playback = playback
        installAutomaticExport()
    }

    func setAutomaticUpdates(_ enabled: Bool) {
        guard var updated = link else { return }
        do {
            updated.automaticallyUpdates = enabled
            try persist(updated)
            revision += 1
            errorMessage = nil
            installAutomaticExport()
        } catch { errorMessage = error.localizedDescription }
    }

    func save(pickedFolder: URL? = nil) async {
        guard !isSaving else { return }
        isSaving = true
        revision += 1
        DebugLog.shared.record("diagnostics", "save_requested", details: ["choseFolder": String(pickedFolder != nil)])
        defer { isSaving = false }
        do {
            try await write(pickedFolder: pickedFolder)
            // Includes events arriving while the manual snapshot was being saved.
            installAutomaticExport()
        } catch {
            DebugLog.shared.record("diagnostics", "manual_save_failed", details: diagnosticErrorFields(error))
            reportFailure(error)
        }
    }

    private func installAutomaticExport() {
        guard automaticallyUpdates else {
            DebugLog.shared.setAutomaticExport(nil)
            return
        }
        DebugLog.shared.setAutomaticExport { @MainActor [weak self] in
            guard let self, self.automaticallyUpdates, !self.isSaving else { return }
            try await self.write(pickedFolder: nil)
        }
    }

    private func write(pickedFolder: URL?) async throws {
        guard let store, let playback else { return }
        let started = revision
        let history = try await DebugLog.shared.events()
        guard revision == started else { return }
        let snapshot = DebugReport.capture(store: store, playback: playback, events: history)
        let updated = try await files.write(snapshot, existing: link, pickedFolder: pickedFolder)
        guard revision == started else { return }
        if link?.bookmark != updated.bookmark || link?.filename != updated.filename || link?.folderName != updated.folderName {
            try persist(updated)
        }
        lastSaved = Date()
        errorMessage = nil
    }

    private func persist(_ updated: DebugReportLink) throws {
        let data = try JSONEncoder().encode(updated)
        defaults.set(data, forKey: key)
        link = updated
    }

    func reportFailure(_ error: Error) {
        errorMessage = "Couldn’t save the debug report. " + error.localizedDescription
    }
}
