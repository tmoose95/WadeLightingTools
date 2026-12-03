import Combine
import Foundation

struct HandoffProjectChoice: Identifiable, Equatable {
    let id: UUID
    let name: String
    let updatedAt: Date
    let isLocal: Bool
    let isInCloud: Bool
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
    @Published private(set) var isRefreshingProjects = false
    @Published private(set) var projects: [HandoffProjectChoice] = []
    @Published private(set) var conflictCount = 0
    @Published private(set) var conflicts: [HandoffConflict] = []
    @Published private(set) var lastSynced: Date?
    @Published private(set) var accountChanged = false

    @Published private(set) var downloadingSelectedMedia = false
    @Published private(set) var selectedMediaStatus: String?

    private let log: DebugLog
    private let defaults: UserDefaults
    private let transport: ICloudProjectTransport
    private let writer: ICloudProjectTransport
    private let worker: ICloudProjectTransport
    private let device: UUID
    private weak var store: AppStore?
    private weak var playback: PlaybackController?
    private var active: LocalHandoff?
    private var position: HandoffPosition?
    private var checkpointProject: ShowProject?
    private var checkpointMark: HandoffPosition?
    private var appliedVersions: [UUID: String] = [:]
    private var applying = false
    private var epoch = 0
    private var foregroundSession: UUID?
    private var observerID: UUID?
    private var scheduled: Task<Void, Never>?
    private var observer: Task<Void, Never>?
    private var running: (id: UUID, project: UUID, task: Task<Void, Error>)?
    private var catalogJob: (id: UUID, task: Task<Void, Never>)?
    private var transfers: (id: UUID, project: UUID?, track: UUID?, task: Task<Void, Error>)?
    private var requestedProject: UUID?
    private var catalogEntries: [UUID: HandoffCatalogEntry] = [:]
    private var remoteHeads: [UUID: (version: String, manifest: ProjectHandoff?)] = [:]
    private var outbox: Set<UUID>
    private var transferAgain = false
    private var catalogAgain = false
    private var headJob: (id: UUID, task: Task<Error?, Error>)?
    private var headAgain = false
    private var publishedHeads: [UUID: UUID] = [:]

    init(defaults: UserDefaults = .standard, transport: ICloudProjectTransport = ICloudProjectTransport(),
         log: DebugLog = .shared) {
        self.log = log
        self.defaults = defaults
        self.transport = transport
        self.worker = transport.transferWorker()
        self.writer = transport.transferWorker()
        enabled = defaults.bool(forKey: "handoff.enabled")
        device = defaults.string(forKey: "handoff.device").flatMap(UUID.init(uuidString:)) ?? UUID()
        defaults.set(device.uuidString, forKey: "handoff.device")
        outbox = Set((defaults.stringArray(forKey: "handoff.outbox") ?? []).compactMap(UUID.init(uuidString:)))
    }

    func attach(store: AppStore, playback: PlaybackController) {
        guard self.store !== store || self.playback !== playback else { return }
        self.store = store
        self.playback = playback
        playback.onHandoffPosition = { [weak self] value in self?.remember(value) }
        do {
            reconcileDeletedProjects()
            if let id = store.activeProjectID {
                try recoverInstalledCheckpoint(for: store.project)
                if let saved = try load(id: id) {
                    adopt(saved)
                    let mark = try localPosition(in: store, checkpoint: saved)
                    if let id = mark.trackID { store.selectTrack(id) }
                    restorePlayback(mark)
                } else { loadSelection() }
            } else { playback.unload() }
            updateChoices()
            if enabled { immediate("launch") }
        } catch { failure(error, phase: "attach") }
    }

    func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        invalidateTasks()
        enabled = value
        defaults.set(value, forKey: "handoff.enabled")
        if value {
            for entry in store?.projects ?? [] { outbox.insert(entry.id) }
            persistOutbox()
            status = "Checking iCloud…"
            immediate("enable")
        } else {
            catalogEntries.removeAll()
            remoteHeads.removeAll()
            appliedVersions.removeAll()
            downloadingSelectedMedia = false
            selectedMediaStatus = nil
            status = "Sync is off. Projects stay on this device."
            updateChoices()
        }
    }

    func useCurrentAccount() {
        invalidateTasks()
        defaults.removeObject(forKey: "handoff.account")
        accountChanged = false
        remoteHeads.removeAll()
        appliedVersions.removeAll()
        catalogEntries.removeAll()
        for entry in store?.projects ?? [] { outbox.insert(entry.id) }
        persistOutbox()
        updateChoices()
        immediate("account_confirmed")
    }

    private func invalidateTasks() {
        epoch += 1
        scheduled?.cancel()
        observer?.cancel()
        observer = nil
        observerID = nil
        catalogJob?.task.cancel()
        catalogJob = nil
        catalogAgain = false
        headJob?.task.cancel()
        headJob = nil
        headAgain = false
        publishedHeads.removeAll()
        isRefreshingProjects = false
        running?.task.cancel()
        running = nil
        transfers?.task.cancel()
        transfers = nil
        requestedProject = nil
        isSyncing = false
    }

    private func account(_ generation: Int) async throws -> String {
        let current = try await transport.accountIdentifier()
        try check(generation)
        if let previous = defaults.string(forKey: "handoff.account"), previous != current {
            accountChanged = true
            catalogEntries.removeAll()
            remoteHeads.removeAll()
            appliedVersions.removeAll()
            publishedHeads.removeAll()
            updateChoices()
            status = "The iCloud account changed. Confirm the account in Settings."
            throw HandoffTransportError.accountChanged
        }
        defaults.set(current, forKey: "handoff.account")
        return current
    }

    func loadSelection() {
        guard let store, let playback, !applying else { return }
        guard store.hasActiveProject, let track = store.selectedTrack else {
            playback.unload()
            selectedMediaStatus = nil
            downloadingSelectedMedia = false
            return
        }
        let url = store.mediaURL(for: track)
        let waiting = needsDownload(track, in: store)
        playback.load(track: track, url: url, awaitingDownload: waiting)
        selectionLoaded()
        if waiting {
            selectedMediaStatus = "Downloading selected track from iCloud…"
            retrySelectedMedia()
        } else {
            downloadingSelectedMedia = false
            selectedMediaStatus = nil
        }
    }

    private func needsDownload(_ track: ShowTrack, in store: AppStore) -> Bool {
        guard track.mediaFilename != nil && store.mediaURL(for: track) == nil else { return false }
        return enabled && (remoteHeads[store.project.id]?.manifest != nil || catalogEntries[store.project.id] != nil ||
                           defaults.string(forKey: "handoff.lastCloudProject") == store.project.id.uuidString)
    }

    func selectionLoaded() {
        guard let playback, let store, !applying else { return }
        let value = playback.handoffPosition
        if value.trackID == store.selectedTrackID { remember(value) }
    }

    func projectChanged() {
        guard !applying, let store else { return }
        updateChoices()
        guard store.hasActiveProject else { return }
        if position?.trackID != store.selectedTrackID { position = defaultPosition(in: store) }
        do {
            if try checkpoint(), enabled {
                status = "Saved on this device. Changes are waiting to sync."
                schedule()
            }
        } catch { failure(error, phase: "checkpoint") }
    }

    private func remember(_ value: HandoffPosition) {
        guard !applying, value.trackID == store?.selectedTrackID, value != position else { return }
        position = value
        projectChanged()
    }

    private func localPosition(in store: AppStore, checkpoint: LocalHandoff?) throws -> HandoffPosition {
        let previous = try checkpoint?.manifest.position
        if let stored = store.savedTrackID(for: store.project.id),
           let local = store.project.tracks.first(where: { $0.id == stored }), previous?.trackID != stored {
            return HandoffPosition(trackID: stored, frame: local.firstPlayableFrame)
        }
        return previous ?? defaultPosition(in: store)
    }

    private func defaultPosition(in store: AppStore) -> HandoffPosition {
        HandoffPosition(trackID: store.selectedTrackID, frame: store.selectedTrack?.firstPlayableFrame ?? 0)
    }

    func foreground() async {
        let session = UUID()
        foregroundSession = session
        if enabled { immediate("foreground") }
        defer {
            if foregroundSession == session {
                foregroundSession = nil
                observer?.cancel()
                observer = nil
                observerID = nil
            }
        }
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            if enabled { immediate("retry") }
        }
    }

    func background() {
        foregroundSession = nil
        observerID = nil
        observer?.cancel()
        observer = nil
        if let value = playback?.handoffPosition { remember(value) }
        if enabled { immediate("background", includeCatalog: false) }
    }

    private func immediate(_ trigger: String, includeCatalog: Bool = true) {
        guard enabled, !accountChanged else { return }
        startObserver()
        Task {
            do {
                try await fetchSelected(trigger: trigger)
                startTransfers()
            } catch { failure(error, phase: trigger) }
        }
        if includeCatalog { startCatalog() }
    }

    private func schedule() {
        guard enabled, !accountChanged else { return }
        scheduled?.cancel()
        scheduled = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            self?.immediate("edit", includeCatalog: false)
        }
    }

    private func startObserver() {
        guard foregroundSession != nil, observer == nil else { return }
        let generation = epoch, id = UUID()
        observerID = id
        observer = Task { [weak self] in
            guard let self else { return }
            defer { if observerID == id { observer = nil; observerID = nil } }
            do {
                let identity = try await account(generation)
                let stream = try await transport.changes(expectedAccountID: identity)
                log.record("sync", "observer_ready", details: ["trigger": "foreground"])
                for await ids in stream {
                    try check(generation)
                    startCatalog(recheck: true)
                    if ids.isEmpty || (requestedProject ?? store?.activeProjectID).map(ids.contains) == true {
                        do {
                            try await fetchSelected(trigger: "cloud_change")
                            startTransfers()
                        } catch {
                            try check(generation)
                            if accountChanged { throw error }
                            failure(error, phase: "cloud_change")
                        }
                    }
                }
            } catch { if !(error is CancellationError) { failure(error, phase: "changes") } }
        }
    }

    func refreshProjects() async {
        updateChoices()
        guard enabled, !accountChanged else { return }
        startCatalog(recheck: true)
        while let current = catalogJob { await current.task.value }
    }

    private func startCatalog(recheck: Bool = false) {
        guard enabled, !accountChanged else { return }
        if catalogJob != nil { catalogAgain = catalogAgain || recheck; return }
        let generation = epoch, id = UUID()
        isRefreshingProjects = true
        let task = Task {
            let start = Date()
            defer {
                if catalogJob?.id == id {
                    catalogJob = nil
                    isRefreshingProjects = false
                    if catalogAgain { catalogAgain = false; startCatalog() }
                }
            }
            do {
                let identity = try await account(generation)
                try await syncOrganization(identity: identity, generation: generation)
                let entries = try await transport.catalog(expectedAccountID: identity)
                try check(generation)
                catalogEntries = Dictionary(uniqueKeysWithValues: entries.map { ($0.projectID, $0) })
                updateChoices()
                metric("catalog", trigger: "discovery", start: start, count: entries.count)
            } catch {
                if !(error is CancellationError) { failure(error, phase: "catalog", changeStatus: store?.activeProjectID == nil) }
            }
        }
        catalogJob = (id, task)
    }

    func createProject(named name: String, in folderID: UUID? = nil) async throws {
        guard let store else { throw ProjectHandoffError.invalidManifest }
        try leaveCurrentProject()
        _ = try store.createProject(named: name, in: folderID)
        active = nil
        conflicts = []
        conflictCount = 0
        position = defaultPosition(in: store)
        restorePlayback(defaultPosition(in: store))
        _ = try checkpoint()
        updateChoices()
        if enabled { immediate("create") }
        log.record("sync", "project_created", details: ["trigger": "user"])
    }

    @discardableResult
    func importCuePoints(_ candidate: ShowProject, in folderID: UUID? = nil, mediaFolder: URL? = nil) async throws -> [String] {
        guard let store else { throw ProjectHandoffError.invalidManifest }
        try leaveCurrentProject()
        let notices = try await store.importCuePoints(candidate, in: folderID, mediaFolder: mediaFolder)
        active = nil
        checkpointProject = nil
        checkpointMark = nil
        conflicts = []
        conflictCount = 0
        position = defaultPosition(in: store)
        restorePlayback(defaultPosition(in: store))
        markDirty(store.project.id)
        // Import is already committed. A transient checkpoint failure belongs
        // to sync and must not invite a second import of the same show.
        do { _ = try checkpoint() } catch { failure(error, phase: "import_checkpoint") }
        updateChoices()
        if enabled { immediate("cuepoints_import") }
        return notices
    }

    @discardableResult func createFolder(named name: String) async throws -> UUID {
        guard let store else { throw LocalLibraryError.noSelection }
        let id = try store.createFolder(named: name)
        startCatalog(recheck: true)
        return id
    }

    func renameFolder(_ id: UUID, to name: String) async throws {
        guard let store else { throw LocalLibraryError.noSelection }
        try store.renameFolder(id, to: name)
        startCatalog(recheck: true)
    }

    func deleteFolder(_ id: UUID) async throws {
        guard let store else { throw LocalLibraryError.noSelection }
        try store.deleteFolder(id)
        startCatalog(recheck: true)
    }

    func moveProject(_ id: UUID, to folderID: UUID?) async throws {
        guard let store else { throw LocalLibraryError.noSelection }
        try store.moveProject(id, to: folderID)
        startCatalog(recheck: true)
    }

    func deleteProject(_ id: UUID) async throws {
        guard let store else { throw LocalLibraryError.noSelection }
        let wasSelected = store.activeProjectID == id
        try store.deleteProject(id)
        reconcileDeletedProjects(selectionRemoved: wasSelected)
        updateChoices()
        startCatalog(recheck: true)
    }

    private func syncOrganization(identity: String, generation: Int) async throws {
        guard let store else { return }
        do {
            let incoming = try await transport.syncOrganization(store.organization, expectedAccountID: identity)
            try check(generation)
            try applyOrganization(incoming)
        } catch HandoffTransportError.downloadPending(let filename) {
            // Permanent zero-byte markers are authoritative even when a different
            // device's folder/assignment snapshot still needs to download.
            try check(generation)
            let deleted = try await transport.observedDeletedProjectIDs(expectedAccountID: identity)
            try check(generation)
            try applyDeletions(deleted)
            throw HandoffTransportError.downloadPending(filename)
        }
    }

    private func applyOrganization(_ incoming: ProjectOrganization) throws {
        guard let store, incoming != store.organization else { return }
        let selected = store.activeProjectID
        // Include local edits that happened while the account or metadata was loading.
        try store.applyOrganization(incoming)
        reconcileDeletedProjects(selectionRemoved: selected != nil && store.activeProjectID == nil)
        updateChoices()
    }

    private func applyDeletions(_ ids: Set<UUID>) throws {
        guard !ids.isEmpty, let store, !ids.isSubset(of: store.organization.deletedProjectIDs) else { return }
        var changes = ProjectOrganization()
        for id in ids { changes.deleteProject(id) }
        try applyOrganization(changes)
    }

    private func reconcileDeletedProjects(selectionRemoved: Bool = false) {
        guard let deleted = store?.organization.deletedProjectIDs, !deleted.isEmpty else { return }
        if !outbox.isDisjoint(with: deleted) { outbox.subtract(deleted); persistOutbox() }
        for id in deleted {
            remoteHeads[id] = nil
            catalogEntries[id] = nil
            publishedHeads[id] = nil
            appliedVersions[id] = nil
        }
        if let id = requestedProject, deleted.contains(id) { requestedProject = nil }
        if let work = running, deleted.contains(work.project) {
            work.task.cancel()
            running = nil
            isSyncing = false
        }
        if let work = transfers, let id = work.project, deleted.contains(id) {
            work.task.cancel()
            transfers = nil
            transferAgain = false
        }
        if let resume = defaults.string(forKey: "handoff.lastCloudProject"),
           let id = UUID(uuidString: resume), deleted.contains(id) { defaults.removeObject(forKey: "handoff.lastCloudProject") }
        if selectionRemoved || active.map({ deleted.contains($0.manifest.projectID) }) == true {
            applying = true
            playback?.unload()
            active = nil
            position = nil
            checkpointProject = nil
            checkpointMark = nil
            conflicts = []
            conflictCount = 0
            selectedMediaStatus = nil
            downloadingSelectedMedia = false
            applying = false
        }
    }

    func openProject(_ id: UUID) async throws {
        guard let store else { throw ProjectHandoffError.invalidManifest }
        guard !store.organization.deletedProjectIDs.contains(id) else { throw ProjectOrganizationError.deletedProject }
        if id != store.activeProjectID { try leaveCurrentProject() }
        else if playback?.isPlaying == true { playback?.pause() }
        if !enabled || accountChanged {
            try openLocal(id)
            return
        }
        requestedProject = id
        do {
            try await fetchSelected(trigger: "project_open")
            startTransfers()
        } catch ProjectOrganizationError.deletedProject {
            try applyDeletions([id])
            throw ProjectOrganizationError.deletedProject
        } catch {
            if !(error is CancellationError), requestedProject == id, store.projects.contains(where: { $0.id == id }) {
                try openLocal(id)
                failure(error, phase: "project_open")
                return
            }
            throw error
        }
    }

    func renameProject(_ id: UUID, to name: String) async throws {
        guard let store else { throw ProjectHandoffError.invalidManifest }
        guard !store.organization.deletedProjectIDs.contains(id) else { throw ProjectOrganizationError.deletedProject }
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let choice = projects.first(where: { $0.id == id }), choice.name == value { return }
        if !store.projects.contains(where: { $0.id == id }) {
            let generation = epoch
            let identity = try await account(generation)
            let latest = try await transport.readLatest(projectID: id, since: nil, expectedAccountID: identity)
            guard let cloud = try await Self.merge(latest.revisions ?? [], for: id) else {
                throw HandoffTransportError.discoveryPending
            }
            try check(generation)
            try store.cacheProject(cloud.project)
            try persist(LocalHandoff(revision: UUID(), manifest: cloud))
            remoteHeads[id] = (latest.version, cloud)
        }
        try store.renameProject(id, to: name)
        if id == store.activeProjectID { projectChanged() }
        else { _ = try snapshot(for: id); markDirty(id); updateChoices() }
        if enabled { immediate("rename") }
    }

    private func leaveCurrentProject() throws {
        guard let store, !store.isImporting, !store.isEditingProject else { throw AppStore.HandoffStoreError.recoveryRequired }
        playback?.pause()
        if store.hasActiveProject { _ = try checkpoint() }
        running?.task.cancel()
        running = nil
        transfers?.task.cancel()
        transfers = nil
        requestedProject = nil
        downloadingSelectedMedia = false
        selectedMediaStatus = nil
        isSyncing = false
    }

    private func openLocal(_ id: UUID) throws {
        guard let store else { throw ProjectHandoffError.invalidManifest }
        try store.openProject(id)
        active = try load(id: id)
        requestedProject = nil
        let mark = try localPosition(in: store, checkpoint: active)
        if let track = mark.trackID { store.selectTrack(track) }
        restorePlayback(mark)
        conflicts = active?.manifest.conflicts ?? []
        conflictCount = conflicts.count
        updateChoices()
    }

    /// Explicit Sync Now also waits for outstanding transfers. Project opening
    /// and foreground refresh apply the manifest before starting those transfers.
    func synchronize(open requested: UUID? = nil) async throws {
        guard enabled, !accountChanged else { return }
        let generation = epoch
        let identity = try await account(generation)
        try await syncOrganization(identity: identity, generation: generation)
        if let requested { try await openProject(requested) }
        else { try await fetchSelected(trigger: "manual") }
        try await waitForTransfers()
        await refreshProjects()
    }

    private func fetchSelected(trigger: String) async throws {
        guard enabled, !accountChanged, let store, let target = requestedProject ?? store.activeProjectID else { return }
        if let old = running, old.project == target {
            try await old.task.value
            if trigger != "cloud_change" && trigger != "project_open" { return }
        }
        try Task.checkCancellation()
        guard target == (requestedProject ?? store.activeProjectID) else { throw CancellationError() }
        let id = UUID(), generation = epoch
        let task = Task {
            do { try await self.applyNewest(target, generation: generation, trigger: trigger) }
            catch ProjectOrganizationError.deletedProject {
                try self.check(generation)
                try self.applyDeletions([target])
                if trigger == "project_open" { throw ProjectOrganizationError.deletedProject }
            }
        }
        running = (id, target, task)
        isSyncing = true
        defer { if running?.id == id { running = nil; isSyncing = false } }
        try await task.value
    }

    private func applyNewest(_ target: UUID, generation: Int, trigger: String) async throws {
        guard let store, let playback else { return }
        let start = Date()
        log.record("sync", "check_started", details: ["trigger": trigger])
        if store.hasActiveProject { _ = try checkpoint() }
        let identity = try await account(generation)
        let known = remoteHeads[target]
        let latest = try await transport.readLatest(projectID: target, since: known?.version, expectedAccountID: identity)
        try check(generation)
        let cloud: ProjectHandoff?
        if let data = latest.revisions {
            cloud = try await Self.merge(data, for: target)
        } else { cloud = known?.manifest }
        try check(generation)
        guard target == (requestedProject ?? store.activeProjectID) else { throw CancellationError() }
        guard !store.organization.deletedProjectIDs.contains(target) else { throw ProjectOrganizationError.deletedProject }
        remoteHeads[target] = (latest.version, cloud)
        if latest.revisions == nil, appliedVersions[target] == latest.version,
           target == store.activeProjectID, !outbox.contains(target),
           checkpointProject == store.project, checkpointMark == position {
            if requestedProject == target { requestedProject = nil }
            metric("manifest_current", trigger: trigger, start: start, count: 0)
            return
        }
        // Read again after the cloud await so edits made while fetching are included.
        let local = try snapshot(for: target)
        guard let seed = local?.manifest ?? cloud else { throw HandoffTransportError.discoveryPending }
        let merged: ProjectHandoff
        if let cloud, cloud != seed { merged = try seed.merging(cloud) }
        else { merged = seed }
        let project = try merged.project, mark = try merged.position
        let changed = store.activeProjectID != target || project != store.project || mark != position
        if changed && (playback.isPlaying || store.isEditingProject || store.isImporting) {
            status = "New iCloud changes are ready when playback or editing finishes."
            return
        }
        let saved = (local?.manifest == merged ? local : nil) ?? LocalHandoff(revision: UUID(), manifest: merged)
        if changed { try install(saved) }
        else if local?.manifest != merged { try persist(saved) }
        adopt(saved)
        position = mark
        if requestedProject == target { requestedProject = nil }
        let needsUpload = merged != cloud
        if needsUpload { markDirty(target) }
        appliedVersions[target] = latest.version
        checkpointProject = project
        checkpointMark = mark
        updateChoices()
        lastSynced = Date()
        status = needsUpload ? "Local changes are waiting to upload." : "Latest available project changes loaded."
        if cloud != nil { defaults.set(target.uuidString, forKey: "handoff.lastCloudProject") }
        metric("manifest_applied", trigger: trigger, start: start, count: latest.revisions?.count ?? 0)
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
            markDirty(saved.manifest.projectID)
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
        guard let store, store.hasActiveProject, !store.needsRecovery else { throw AppStore.HandoffStoreError.recoveryRequired }
        let id = store.project.id
        var saved = active?.manifest.projectID == id ? active : try load(id: id)
        let resume = position?.trackID == store.selectedTrackID ? (position ?? defaultPosition(in: store)) : defaultPosition(in: store)
        position = resume
        if let saved, saved.manifest.projectID == id, checkpointProject == store.project, checkpointMark == resume {
            active = saved
            return false
        }
        if var old = saved {
            let initial = old.manifest
            try old.manifest.update(project: store.project, position: resume, deviceID: device)
            if old.manifest == initial {
                active = old
                checkpointProject = store.project
                checkpointMark = resume
                return false
            }
            old.revision = UUID()
            saved = old
        } else {
            saved = try LocalHandoff(revision: UUID(), manifest: ProjectHandoff(project: store.project, position: resume, deviceID: device))
        }
        guard let saved else { return false }
        try persist(saved)
        active = saved
        checkpointProject = store.project
        checkpointMark = resume
        markDirty(id)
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
            let waiting = needsDownload(selected, in: store)
            playback.load(track: selected, url: store.mediaURL(for: selected), awaitingDownload: waiting)
            playback.seek(to: bookmark.frame)
            selectedMediaStatus = waiting ? "Waiting for selected track media from iCloud…" : nil
            downloadingSelectedMedia = false
        } else {
            playback.unload()
            selectedMediaStatus = nil
            downloadingSelectedMedia = false
        }
    }

    private func file(for id: UUID) throws -> URL {
        guard let store else { throw ProjectHandoffError.invalidManifest }
        guard !store.organization.deletedProjectIDs.contains(id) else { throw ProjectOrganizationError.deletedProject }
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
        try store.activateHandoff(project, selection: mark.trackID, allowPendingMedia: true)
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

    private func snapshot(for id: UUID) throws -> LocalHandoff? {
        guard let store, !store.organization.deletedProjectIDs.contains(id) else { return nil }
        if id == store.activeProjectID { _ = try checkpoint(); return active }
        guard store.projects.contains(where: { $0.id == id }) else { return try load(id: id) }
        let project = try store.localProject(id)
        var result: LocalHandoff
        if var saved = try load(id: id) {
            let baseline = saved.manifest
            try saved.manifest.update(project: project, position: saved.manifest.position, deviceID: device)
            if baseline == saved.manifest { return saved }
            saved.revision = UUID()
            result = saved
        } else {
            let first = project.tracks.first
            let mark = HandoffPosition(trackID: first?.id, frame: first?.firstPlayableFrame ?? 0)
            result = try LocalHandoff(revision: UUID(), manifest: ProjectHandoff(project: project, position: mark, deviceID: device))
        }
        try persist(result)
        markDirty(id)
        return result
    }

    private func adopt(_ saved: LocalHandoff) {
        active = saved
        conflicts = saved.manifest.conflicts
        conflictCount = conflicts.count
    }

    private func updateChoices() {
        guard let store else { return }
        var choices: [UUID: HandoffProjectChoice] = [:]
        for entry in store.projects {
            let cloud = enabled && !accountChanged ? catalogEntries[entry.id] : nil
            var name = entry.name
            if !outbox.contains(entry.id), let title = cloud?.name,
               !(title.hasSuffix("…") && entry.name.hasPrefix(String(title.dropLast()))) {
                name = title
            }
            choices[entry.id] = HandoffProjectChoice(id: entry.id, name: name,
                updatedAt: max(entry.updatedAt, cloud?.modifiedAt ?? .distantPast), isLocal: true,
                isInCloud: cloud != nil || (enabled && remoteHeads[entry.id]?.manifest != nil))
        }
        if enabled, !accountChanged {
            for entry in catalogEntries.values where choices[entry.projectID] == nil && !store.organization.deletedProjectIDs.contains(entry.projectID) {
                choices[entry.projectID] = HandoffProjectChoice(id: entry.projectID,
                    name: entry.name ?? "iCloud project · " + String(entry.projectID.uuidString.prefix(6)),
                    updatedAt: entry.modifiedAt, isLocal: false, isInCloud: true)
            }
        }
        let result = choices.values.sorted {
            $0.updatedAt == $1.updatedAt ? $0.id.uuidString < $1.id.uuidString : $0.updatedAt > $1.updatedAt
        }
        if projects != result { projects = result }
    }

    private func markDirty(_ id: UUID) {
        guard store?.organization.deletedProjectIDs.contains(id) == false else { return }
        if outbox.insert(id).inserted { persistOutbox() }
    }

    private func persistOutbox() {
        defaults.set(outbox.map(\.uuidString).sorted(), forKey: "handoff.outbox")
    }

    func retrySelectedMedia() { startTransfers() }

    private func startTransfers() {
        guard enabled, !accountChanged, let store else { return }
        let focus = store.activeProjectID, track = store.selectedTrackID
        _ = startHeadWrites()
        if let old = transfers {
            if old.project == focus && old.track == track { transferAgain = true; return }
            old.task.cancel()
        }
        transferAgain = false
        let id = UUID(), generation = epoch
        let task = Task {
            defer {
                if transfers?.id == id {
                    transfers = nil
                    if transferAgain { transferAgain = false; startTransfers() }
                }
            }
            do { try await transferRound(focus: focus, generation: generation) }
            catch {
                if !(error is CancellationError), epoch == generation { failure(error, phase: "transfer") }
                throw error
            }
        }
        transfers = (id, focus, track, task)
    }

    private func waitForTransfers() async throws {
        startTransfers()
        while let work = transfers {
            do { try await work.task.value }
            catch is CancellationError { if transfers == nil { throw CancellationError() } }
        }
    }

    /// Publish small revisions on a different actor from long-running media copies.
    /// A cue edited during an upload can reach the other device before that upload finishes.
    @discardableResult private func startHeadWrites() -> Task<Error?, Error>? {
        guard enabled, !accountChanged, !outbox.isEmpty, let store else { return nil }
        if let current = headJob { headAgain = true; return current.task }
        let generation = epoch, taskID = UUID()
        let task = Task<Error?, Error> {
            defer {
                if headJob?.id == taskID {
                    headJob = nil
                    if headAgain { headAgain = false; _ = startHeadWrites() }
                }
            }
            let identity = try await account(generation)
            let focus = store.activeProjectID
            let order = outbox.sorted { lhs, rhs in
                if lhs == focus { return rhs != focus }
                if rhs == focus { return false }
                return lhs.uuidString < rhs.uuidString
            }
            var firstError: Error?
            for id in order {
                try check(generation)
                do {
                    guard let saved = try snapshot(for: id), publishedHeads[id] != saved.revision else { continue }
                    let latest = try await writer.readLatest(projectID: id, since: nil, expectedAccountID: identity)
                    let remote = try await Self.merge(latest.revisions ?? [], for: id)
                    let needsWrite: Bool
                    if let remote {
                        needsWrite = try remote != saved.manifest && remote.merging(saved.manifest) != remote
                    } else { needsWrite = true }
                    if needsWrite {
                        let encoder = JSONEncoder()
                        encoder.outputFormatting = [.sortedKeys]
                        try await writer.publishMetadata(revision: encoder.encode(saved.manifest), id: saved.revision,
                                                         projectID: id, media: saved.manifest.mediaFilenames,
                                                         localMediaDirectory: store.mediaDirectory(for: id),
                                                         deviceID: device, expectedAccountID: identity)
                    }
                    try check(generation)
                    if !store.organization.deletedProjectIDs.contains(id) { publishedHeads[id] = saved.revision }
                } catch ProjectOrganizationError.deletedProject {
                    try check(generation)
                    try applyDeletions([id])
                } catch {
                    try check(generation)
                    firstError = firstError ?? error
                }
            }
            return firstError
        }
        headJob = (taskID, task)
        return task
    }

    private func transferRound(focus: UUID?, generation: Int) async throws {
        guard let store else { return }
        let identity = try await account(generation)
        let start = Date()
        var firstError = try await (headJob?.task ?? startHeadWrites())?.value
        var transferred = 0
        if let focus, let track = store.selectedTrack, let name = track.mediaFilename,
           needsDownload(track, in: store) {
            downloadingSelectedMedia = true
            selectedMediaStatus = "Downloading selected track from iCloud…"
            do {
                try await worker.prepareMedia([name], projectID: focus, in: store.mediaDirectory(for: focus), expectedAccountID: identity)
                try check(generation)
                if store.activeProjectID == focus, store.selectedTrackID == track.id {
                    let mark = playback?.handoffPosition ?? defaultPosition(in: store)
                    restorePlayback(mark)
                }
                transferred += 1
            } catch {
                try check(generation)
                if store.activeProjectID == focus, store.selectedTrackID == track.id {
                    downloadingSelectedMedia = false
                    selectedMediaStatus = "Selected track media is pending. Retry when iCloud is available."
                }
                firstError = error
            }
        }

        var ready = outbox.compactMap { id in publishedHeads[id].map { (id, $0) } }
        ready.sort { $0.0 == focus && $1.0 != focus }
        if let focus, !outbox.contains(focus), let saved = active, saved.manifest.projectID == focus,
           try await worker.hasPendingUploads(projectID: focus, expectedAccountID: identity) {
            markDirty(focus)
            ready.append((focus, saved.revision))
        }
        for (id, revision) in ready {
            try check(generation)
            do {
                let priority = id == focus ? store.selectedTrack?.mediaFilename.map { [$0] } ?? [] : []
                try await worker.resumePendingUploads(projectID: id, localMediaDirectory: store.mediaDirectory(for: id),
                                                      prioritizing: priority, expectedAccountID: identity)
                try check(generation)
                let pending = try await worker.hasPendingUploads(projectID: id, expectedAccountID: identity)
                if !pending, try load(id: id)?.revision == revision {
                    outbox.remove(id)
                    publishedHeads.removeValue(forKey: id)
                    persistOutbox()
                }
            } catch {
                try check(generation)
                firstError = firstError ?? error
            }
        }
        if let focus, focus == store.activeProjectID, let remote = remoteHeads[focus]?.manifest {
            let remoteFiles = Set(remote.mediaFilenames)
            let remaining = Set(store.project.tracks.compactMap { track -> String? in
                guard track.id != store.selectedTrackID, let name = track.mediaFilename,
                      remoteFiles.contains(name), store.mediaURL(for: track) == nil else { return nil }
                return name
            }).sorted()
            for filename in remaining {
                try check(generation)
                do {
                    try await worker.prepareMedia([filename], projectID: focus,
                                                  in: store.mediaDirectory(for: focus), expectedAccountID: identity)
                    transferred += 1
                } catch {
                    try check(generation)
                    firstError = firstError ?? error
                }
            }
        }
        try check(generation)
        metric("media_transfer", trigger: "background_worker", start: start, count: transferred)
        if let firstError { throw firstError }
        if let focus, let active, active.manifest.projectID == focus {
            let pending = try await worker.uploadsPending(projectID: focus, media: active.manifest.mediaFilenames,
                                                         expectedAccountID: identity)
            try check(generation)
            if store.activeProjectID == focus && outbox.isEmpty {
                status = pending ? "Saved on this device. Waiting for iCloud Drive to upload." : "Up to date."
            }
        }
    }

    private func metric(_ action: String, trigger: String, start: Date, count: Int) {
        log.record("sync", action, details: ["trigger": trigger, "count": String(count),
            "elapsedMilliseconds": String(max(0, Int(Date().timeIntervalSince(start) * 1000)))])
    }

    private func failure(_ error: Error, phase: String, changeStatus: Bool = true) {
        guard !(error is CancellationError) else { return }
        log.record("sync", "phase_failed", details: ["trigger": phase, "errorCode": String((error as NSError).code)])
        if changeStatus && enabled {
            status = accountChanged ? "The iCloud account changed. Confirm the account in Settings." :
                "Changes are saved on this device. " + error.localizedDescription
        }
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

}
