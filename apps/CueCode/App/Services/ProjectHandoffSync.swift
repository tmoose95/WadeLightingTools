import Combine
import Foundation

struct HandoffProjectChoice: Identifiable, Equatable {
    let id: UUID
    let name: String
    let updatedAt: Date
}

private struct LocalHandoff: Codable {
    var revision: UUID
    var manifest: ProjectHandoff
}

@MainActor
final class ProjectHandoffSync: ObservableObject {
    @Published private(set) var enabled: Bool
    @Published private(set) var status = "Stored on this device."
    @Published private(set) var isSyncing = false
    @Published private(set) var projects: [HandoffProjectChoice] = []
    @Published private(set) var conflictCount = 0
    @Published private(set) var conflicts: [HandoffConflict] = []
    @Published private(set) var lastSynced: Date?
    @Published private(set) var accountChanged = false

    private let defaults: UserDefaults
    private let transport: ICloudProjectTransport
    private let device: UUID
    private weak var store: AppStore?
    private weak var playback: PlaybackController?
    private var active: LocalHandoff?
    private var position: HandoffPosition?
    private var applying = false
    private var changeNumber = 0
    private var epoch = 0
    private var scheduled: Task<Void, Never>?
    private var running: (id: UUID, task: Task<Void, Error>)?
    private var pendingOpen: UUID?

    init(defaults: UserDefaults = .standard, transport: ICloudProjectTransport = ICloudProjectTransport()) {
        self.defaults = defaults
        self.transport = transport
        enabled = defaults.bool(forKey: "handoff.enabled")
        device = defaults.string(forKey: "handoff.device").flatMap(UUID.init(uuidString:)) ?? UUID()
        defaults.set(device.uuidString, forKey: "handoff.device")
    }

    func attach(store: AppStore, playback: PlaybackController) {
        guard self.store !== store || self.playback !== playback else { return }
        self.store = store
        self.playback = playback
        playback.onHandoffPosition = { [weak self] value in self?.remember(value) }
        do {
            try recoverInstalledCheckpoint(for: store.project)
            if let previous = try load(id: store.project.id) {
                active = previous
                conflicts = previous.manifest.conflicts
                conflictCount = conflicts.count
                let restored = try previous.manifest.position
                if let id = restored.trackID { store.selectTrack(id) }
                restorePlayback(restored)
            }
            if enabled { try store.prepareHandoffStorage(); schedule() }
        } catch { status = error.localizedDescription }
    }

    func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        epoch += 1
        scheduled?.cancel()
        running?.task.cancel()
        running = nil
        pendingOpen = nil
        isSyncing = false
        if value {
            do { try store?.prepareHandoffStorage() }
            catch { status = error.localizedDescription; return }
        }
        enabled = value
        defaults.set(value, forKey: "handoff.enabled")
        status = value ? "Checking iCloud…" : "Sync is off. Your project stays on this device."
        if value { projectChanged(); schedule() }
    }

    /// Called only after an explicit account-change confirmation in Settings.
    func useCurrentAccount() {
        defaults.removeObject(forKey: "handoff.account")
        defaults.removeObject(forKey: "handoff.lastCloudProject")
        accountChanged = false
        epoch += 1
        schedule()
    }

    func selectionLoaded() {
        guard let playback, let store, !applying else { return }
        let value = playback.handoffPosition
        if value.trackID == store.selectedTrackID { remember(value) }
    }

    func projectChanged() {
        guard !applying, enabled, let store else { return }
        if position?.trackID != store.selectedTrackID {
            position = defaultPosition(in: store)
        }
        do {
            if try checkpoint() {
                status = "Saved on this device. Changes are waiting to sync."
                schedule()
            }
        }
        catch { status = error.localizedDescription }
    }

    private func remember(_ value: HandoffPosition) {
        guard !applying, value.trackID == store?.selectedTrackID, value != position else { return }
        position = value
        projectChanged()
    }

    private func defaultPosition(in store: AppStore) -> HandoffPosition {
        HandoffPosition(trackID: store.selectedTrackID, frame: store.selectedTrack?.firstPlayableFrame ?? 0)
    }

    func foreground() async {
        while !Task.isCancelled {
            if enabled { try? await synchronize() }
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
        }
    }

    func background() {
        if let value = playback?.handoffPosition { remember(value) }
        if enabled { Task { try? await synchronize() } }
    }

    private func schedule() {
        guard enabled, !accountChanged else { return }
        scheduled?.cancel()
        scheduled = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(850)) } catch { return }
            try? await self?.synchronize()
        }
    }

    /// Coalesce foreground polls, explicit requests, and edits. A project switch
    /// waits for an in-flight round, then resolves the requested project itself.
    func synchronize(open requested: UUID? = nil) async throws {
        guard enabled, !accountChanged, store != nil else { return }
        if let requested {
            pendingOpen = requested
            if playback?.isPlaying == true { playback?.pause() }
        }
        if let previous = running {
            do { try await previous.task.value }
            catch { if requested == nil { throw error } }
            if running?.id == previous.id {
                running = nil
                isSyncing = false
            }
            if requested == nil { return }
        }
        let runID = UUID()
        let generation = epoch
        let intended = pendingOpen
        let task = Task { try await self.round(open: intended, generation: generation) }
        running = (runID, task)
        isSyncing = true
        defer { if running?.id == runID { running = nil; isSyncing = false } }
        do { try await task.value }
        catch {
            if enabled, generation == epoch, !(error is CancellationError) {
                status = accountChanged ? "The iCloud account changed. Choose an account before syncing." :
                    "Changes are saved on this device. " + error.localizedDescription
                if let id = pendingOpen, let problem = error as? HandoffTransportError {
                    switch problem {
                    case .unavailable, .discoveryPending, .downloadPending:
                        if try openCached(id) {
                            status = "Opened the saved copy on this device. iCloud will retry."
                            return
                        }
                    default: break
                    }
                }
            }
            throw error
        }
    }

    private func round(open requested: UUID?, generation: Int) async throws {
        guard let store, let playback else { return }
        try store.prepareHandoffStorage()
        _ = try checkpoint()
        guard let start = active else { return }
        let number = changeNumber
        let startProject = store.project
        let account = try await transport.accountIdentifier()
        try check(generation)
        if let linked = defaults.string(forKey: "handoff.account"), linked != account {
            accountChanged = true
            throw HandoffTransportError.accountChanged
        }
        defaults.set(account, forKey: "handoff.account")

        let ids = try await transport.projectIDs(expectedAccountID: account)
        var remote: [UUID: ProjectHandoff] = [:]
        var pendingDiscovery: Error?
        for id in ids {
            do {
                let revisions = try await transport.readRevisions(projectID: id, expectedAccountID: account)
                if let head = try await Self.merge(revisions, for: id) { remote[id] = head }
            } catch {
                try check(generation)
                if id == start.manifest.projectID || id == requested { throw error }
                pendingDiscovery = error
            }
        }
        try check(generation)
        guard number == changeNumber, store.project == startProject else { schedule(); return }
        var choices = try localChoices()
        for (id, manifest) in remote { choices[id] = try choice(manifest) }
        projects = choices.values.sorted { $0.updatedAt > $1.updatedAt }
        // On a fresh second installation, offer the latest project immediately.
        // An existing user's working project keeps its identity and stays selected.
        let firstOpen = defaults.string(forKey: "handoff.lastCloudProject") == nil &&
            remote[start.manifest.projectID] == nil && Self.isUntouchedPractice(store.project)
        if requested == nil, firstOpen, remote.isEmpty, let pendingDiscovery { throw pendingDiscovery }
        let target = requested ?? (firstOpen ? remote.values.max(by: { $0.updatedAt < $1.updatedAt })?.projectID : nil) ?? store.project.id
        let local = target == store.project.id ? start : try load(id: target)
        let cloud = remote[target]
        guard let seed = local?.manifest ?? cloud else { throw ProjectHandoffError.invalidManifest }
        let merged = try cloud.map { try seed.merging($0) } ?? seed
        let incoming = try merged.project
        let directory = store.mediaDirectory(for: target)
        if let local, try cloud.map({ try $0.merging(local.manifest) != $0 }) ?? true {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try await transport.publish(revision: encoder.encode(local.manifest), id: local.revision,
                                        projectID: target, media: local.manifest.mediaFilenames,
                                        localMediaDirectory: directory, deviceID: device, expectedAccountID: account)
        }
        if let cloud {
            let available = Set(cloud.mediaFilenames)
            let liveMedia = Set(incoming.tracks.compactMap(\.mediaFilename)).intersection(available)
            try await transport.prepareMedia(Array(liveMedia), projectID: target,
                                             in: directory, expectedAccountID: account)
        }
        try check(generation)
        if let requested, pendingOpen != requested { return }
        guard number == changeNumber, store.project == startProject else { schedule(); return }
        let resume = try merged.position
        let changed = incoming != store.project || resume != position
        let saved = (local?.manifest == merged ? local : nil) ?? LocalHandoff(revision: UUID(), manifest: merged)
        if changed {
            guard !playback.isPlaying, !store.isImporting, !store.isEditingProject else {
                status = "New iCloud changes are ready when you finish playback or editing."
                return
            }
            try install(saved)
        } else if local?.manifest != merged {
            try persist(saved)
        }
        active = saved
        position = resume
        conflictCount = merged.conflictCount
        conflicts = merged.conflicts
        if pendingOpen == target { pendingOpen = nil }
        lastSynced = Date()
        status = "Changes saved to iCloud Drive on this device."
        defaults.set(target.uuidString, forKey: "handoff.lastCloudProject")
        choices[target] = try choice(merged)
        projects = choices.values.sorted { $0.updatedAt > $1.updatedAt }
        let uploadsPending = try await transport.uploadsPending(projectID: target, media: merged.mediaFilenames, expectedAccountID: account)
        try check(generation)
        if number == changeNumber {
            status = uploadsPending ? "Saved on this device. Waiting for iCloud Drive to upload." : "Up to date."
        }
    }

    private func openCached(_ id: UUID) throws -> Bool {
        guard let store, !store.isEditingProject, !store.isImporting, let saved = try load(id: id) else { return false }
        _ = try checkpoint()
        try install(saved)
        active = saved
        conflicts = saved.manifest.conflicts
        conflictCount = conflicts.count
        pendingOpen = nil
        return true
    }

    func resolve(_ conflict: HandoffConflict, with alternative: HandoffAlternative) async {
        guard let store, playback?.isPlaying == false, !store.isEditingProject, !store.isImporting else {
            status = "Pause playback and finish editing before choosing a version."
            return
        }
        do {
            if let ongoing = running { try? await ongoing.task.value }
            _ = try checkpoint()
            guard var saved = active else { return }
            let initial = active?.revision
            let generation = epoch
            try saved.manifest.resolve(row: conflict.row, field: conflict.field,
                                       choosing: alternative.version, deviceID: device)
            let project = try saved.manifest.project
            let folder = store.mediaDirectory(for: project.id)
            let missing = Set(project.tracks.compactMap(\.mediaFilename)).filter {
                !FileManager.default.isReadableFile(atPath: folder.appendingPathComponent($0).path)
            }
            if !missing.isEmpty {
                guard let account = defaults.string(forKey: "handoff.account") else { throw HandoffTransportError.unavailable }
                try await transport.prepareMedia(Array(missing), projectID: project.id, in: folder, expectedAccountID: account)
            }
            try check(generation)
            guard active?.revision == initial, !store.isImporting, !store.isEditingProject,
                  playback?.isPlaying == false else {
                status = "The project changed. Review the current versions before choosing."
                return
            }
            saved.revision = UUID()
            try install(saved)
            active = saved
            conflicts = saved.manifest.conflicts
            conflictCount = conflicts.count
            changeNumber += 1
            status = "Saved your choice on this device."
            schedule()
        } catch { status = error.localizedDescription }
    }

    private func check(_ generation: Int) throws {
        try Task.checkCancellation()
        guard enabled, epoch == generation else { throw CancellationError() }
    }

    /// Also checkpoint offline edits and the first launch of a previously local project.
    @discardableResult private func checkpoint() throws -> Bool {
        guard let store, !store.needsRecovery else { throw AppStore.HandoffStoreError.recoveryRequired }
        let id = store.project.id
        var saved = active?.manifest.projectID == id ? active : try load(id: id)
        let resume = position?.trackID == store.selectedTrackID ? (position ?? defaultPosition(in: store)) : defaultPosition(in: store)
        position = resume
        if var old = saved {
            let initial = old.manifest
            try old.manifest.update(project: store.project, position: resume, deviceID: device)
            if old.manifest == initial { active = old; return false }
            old.revision = UUID()
            saved = old
        } else {
            saved = try LocalHandoff(revision: UUID(), manifest: ProjectHandoff(project: store.project, position: resume, deviceID: device))
        }
        guard let saved else { return false }
        try persist(saved)
        active = saved
        changeNumber += 1
        return true
    }

    private func restorePlayback(_ bookmark: HandoffPosition) {
        guard let playback, let store else { return }
        let prior = applying
        applying = true
        defer { applying = prior }
        position = bookmark
        playback.pause()
        if let selected = store.selectedTrack {
            playback.load(track: selected, url: store.mediaURL(for: selected))
            playback.seek(to: bookmark.frame)
        }
    }

    private func file(for id: UUID) throws -> URL {
        guard let store else { throw ProjectHandoffError.invalidManifest }
        return store.directoryURL.appendingPathComponent("Handoff/\(id.uuidString)/checkpoint.json")
    }

    private func load(id: UUID) throws -> LocalHandoff? {
        let path = try file(for: id)
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        let saved = try JSONDecoder().decode(LocalHandoff.self, from: Data(contentsOf: path))
        guard saved.manifest.projectID == id else { throw ProjectHandoffError.invalidManifest }
        return saved
    }

    private func persist(_ saved: LocalHandoff) throws {
        let path = try file(for: saved.manifest.projectID)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(saved).write(to: path, options: .atomic)
    }

    /// A crash between writing the project and the merge checkpoint must not
    /// make the next launch treat incoming edits as new changes from this device.
    private func install(_ saved: LocalHandoff) throws {
        guard let store else { throw ProjectHandoffError.invalidManifest }
        let project = try saved.manifest.project
        let mark = try saved.manifest.position
        let folder = try file(for: project.id).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let staged = folder.appendingPathComponent("installing.json")
        try JSONEncoder().encode(saved).write(to: staged, options: .atomic)
        applying = true
        defer { applying = false }
        try store.activateHandoff(project, selection: mark.trackID)
        restorePlayback(mark)
        try persist(saved)
        try FileManager.default.removeItem(at: staged)
    }

    private func recoverInstalledCheckpoint(for project: ShowProject) throws {
        let staged = try file(for: project.id).deletingLastPathComponent().appendingPathComponent("installing.json")
        guard FileManager.default.fileExists(atPath: staged.path) else { return }
        let saved = try JSONDecoder().decode(LocalHandoff.self, from: Data(contentsOf: staged))
        if try saved.manifest.project == project { try persist(saved) }
        try FileManager.default.removeItem(at: staged)
    }

    private func localChoices() throws -> [UUID: HandoffProjectChoice] {
        guard let store else { return [:] }
        let root = store.directoryURL.appendingPathComponent("Handoff")
        var choices: [UUID: HandoffProjectChoice] = [:]
        for dir in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            if let id = UUID(uuidString: dir.lastPathComponent), let cached = try load(id: id) {
                choices[id] = try choice(cached.manifest)
            }
        }
        return choices
    }

    private func choice(_ value: ProjectHandoff) throws -> HandoffProjectChoice {
        try HandoffProjectChoice(id: value.projectID, name: value.project.name, updatedAt: value.updatedAt)
    }

    nonisolated private static func merge(_ data: [Data], for id: UUID) async throws -> ProjectHandoff? {
        var head: ProjectHandoff?
        for bytes in data {
            try Task.checkCancellation()
            let decoded = try JSONDecoder().decode(ProjectHandoff.self, from: bytes)
            guard decoded.projectID == id else { throw ProjectHandoffError.invalidManifest }
            head = try head.map { try $0.merging(decoded) } ?? decoded
        }
        return head
    }

    private static func isUntouchedPractice(_ project: ShowProject) -> Bool {
        let demo = ShowProject.demo()
        guard project.tracks.count == 1, let sample = demo.tracks.first else { return false }
        var normalized = project
        normalized.id = demo.id
        normalized.tracks[0].id = sample.id
        guard normalized.tracks[0].cues.count == sample.cues.count else { return false }
        for index in sample.cues.indices { normalized.tracks[0].cues[index].id = sample.cues[index].id }
        return normalized == demo
    }
}
