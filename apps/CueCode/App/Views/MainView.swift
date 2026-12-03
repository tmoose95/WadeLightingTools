import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct MainView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.layoutDirection) private var direction
    @StateObject private var diagnostics = DebugReportSettings()
    @StateObject private var handoff = ProjectHandoffSync()
    @State private var showsImporter = false
    @State private var fileAction = WorkspaceFileAction.addMedia(nil)
    @State private var fileProgress: String?
    @State private var fileNotice: String?
    @State private var importNotices: String?
    @State private var cuePointsReview: CuePointsImportRequest?
    @State private var importSettings: ImportedTrack?
    @State private var showsRename = false
    @State private var showsAbout = false
    @State private var showsSettings = false
    @State private var showName = ""
    @State private var exportItem: ExportItem?
    @State private var showsTracks = false
    @State private var showsProjects = false
    @State private var projectFolderPath: [UUID] = []
    @State private var hidesTrackSidebar = false
    @State private var trackToDelete: ShowTrack?

    var body: some View {
        GeometryReader { proxy in
            let regularWidth = horizontalSizeClass == .regular && !typeSize.isAccessibilitySize
            let sidebarWidth = WorkspaceLayout.trackSidebarWidth(window: proxy.size, isPad: UIDevice.current.userInterfaceIdiom == .pad,
                                                                 regularWidth: regularWidth)
            let pinned = sidebarWidth != nil && !hidesTrackSidebar && store.selectedTrack != nil
            let presentsTracks = store.selectedTrack == nil || (showsTracks && !pinned)
            ZStack {
                CueTheme.backdrop.ignoresSafeArea()
                if showsProjects || !store.hasActiveProject || store.needsRecovery {
                    ProjectLibraryView(path: $projectFolderPath, openWorkspace: {
                        showsTracks = false
                        showsProjects = false
                    }, openSettings: { showsSettings = true }, importCuePoints: { chooseFile(.cuePointsCSV($0)) })
                } else {
                    ZStack {
                        HStack(spacing: 0) {
                            if pinned, let width = sidebarWidth {
                                trackNavigation(pinned: true)
                                    .environment(\.layoutDirection, direction)
                                    .frame(width: width)
                                    .accessibilityIdentifier("projectTrackSidebar")
                                Divider()
                            }
                            if let track = store.selectedTrack {
                                TrackWorkspace(track: track,
                                               windowInsets: UIEdgeInsets(workspaceInsets: proxy.safeAreaInsets, layoutDirection: direction),
                                               browseProjects: browseProjectLibrary, browseTracks: {
                                    if sidebarWidth != nil {
                                        hidesTrackSidebar.toggle()
                                        showsTracks = false
                                    } else {
                                        showsTracks = true
                                    }
                                }, importMedia: { chooseFile(.addMedia(store.activeProjectID)) },
                                linkMedia: { chooseFile(.linkMedia(store.project.id, track.id)) },
                                exportGrandMA3: exportGrandMA3, exportCuePoints: exportCuePointsCSV,
                                exportFolder: { chooseFile(.exportFolder(store.project.id)) }, openSettings: { showsSettings = true })
                                    .environment(\.layoutDirection, direction)
                            }
                        }
                        .environment(\.layoutDirection, .leftToRight)
                        .accessibilityHidden(presentsTracks)
                        .allowsHitTesting(!presentsTracks)
                        if presentsTracks {
                            trackNavigation(pinned: false)
                        }
                    }
                }
            }
            .onChange(of: pinned) { _, visible in
                if visible { showsTracks = false }
            }
        }
        .environmentObject(handoff)
        .overlay(alignment: .top) {
            if let progress = fileProgress ?? (store.isImporting && !showsTracks ? "Checking imported media…" : nil) {
                ProgressView(progress)
                    .padding(10).background(.regularMaterial, in: Capsule())
                    .accessibilityLabel(progress)
                    .allowsHitTesting(false)
            }
        }
        .onAppear {
            diagnostics.attach(store: store, playback: playback)
            handoff.attach(store: store, playback: playback)
        }
        .task(id: scenePhase) { if scenePhase == .active { await handoff.foreground() } }
        .onChange(of: store.project) { _, _ in handoff.projectChanged() }
        .onChange(of: store.activeProjectID) { old, current in
            guard current == nil, let old, store.organization.deletedProjectIDs.contains(old) else { return }
            importSettings = nil
            trackToDelete = nil
            showsRename = false
            showsTracks = false
            showsProjects = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSUbiquityIdentityDidChange)) { _ in
            Task { try? await handoff.synchronize() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .cueCodeDebugLogError)) { notification in
            diagnostics.errorMessage = notification.userInfo?["message"] as? String
        }
        .onChange(of: showsTracks) { _, visible in
            DebugLog.shared.record("navigation", visible ? "track_list.open" : "track_list.close")
        }
        .onChange(of: showsSettings) { _, visible in
            DebugLog.shared.record("navigation", visible ? "settings.open" : "settings.close")
        }
        .onChange(of: store.selectedTrack, initial: true) { old, new in
            guard let new else { handoff.loadSelection(); return }
            // SwiftUI supplies equal old/new values for the initial invocation.
            // Load that initial selection as well as later transport changes.
            if old == new || old?.id != new.id || old?.rate != new.rate ||
                old?.mediaFilename != new.mediaFilename ||
                old?.durationFrames != new.durationFrames ||
                old?.timecodeStartFrames != new.timecodeStartFrames ||
                old?.audioRouting != new.audioRouting ||
                old?.preRollEnabled != new.preRollEnabled ||
                old?.preRollFrames != new.preRollFrames {
                handoff.loadSelection()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                playback.pause()
                UIApplication.shared.isIdleTimerDisabled = false
            }
            if phase == .background {
                handoff.background()
                Task {
                    do { try await DebugLog.shared.flush() }
                    catch { diagnostics.reportFailure(error) }
                }
            }
        }
        .onChange(of: playback.isPlaying) { _, playing in
            UIApplication.shared.isIdleTimerDisabled = playing && scenePhase == .active
        }
        .fileImporter(isPresented: $showsImporter, allowedContentTypes: fileAction.types, allowsMultipleSelection: false) {
            switch $0 {
            case .success(let urls):
                if let url = urls.first { handleFile(url, action: fileAction) }
            case .failure(let error):
                DebugLog.shared.record("import", "picker_failed", details: diagnosticErrorFields(error))
                store.errorMessage = error.localizedDescription
            }
        } onCancellation: {
            DebugLog.shared.record("import", "picker_cancelled")
        }
        .sheet(item: $cuePointsReview, onDismiss: {
            if let importNotices { fileNotice = importNotices; self.importNotices = nil }
        }) { request in
            CuePointsImportView(request: request) { project, folder, mediaFolder in
                let notices = try await handoff.importCuePoints(project, in: folder, mediaFolder: mediaFolder)
                if !notices.isEmpty { importNotices = notices.joined(separator: "\n") }
                cuePointsReview = nil
                showsTracks = false
                showsProjects = false
            }
        }
        .sheet(item: $exportItem) { item in ShareSheet(url: item.url) }
        .sheet(isPresented: $showsAbout) { AboutView() }
        .sheet(isPresented: $showsSettings) {
            DiagnosticsSettingsView().environmentObject(diagnostics).environmentObject(handoff)
        }
        .sheet(item: $importSettings) { imported in
            TrackSettingsSheet(track: imported.track, importNotice: imported.notice) { store.updateTrack($0) }
        }
        .alert("Project name", isPresented: $showsRename) {
            TextField("Project name", text: $showName)
            Button("Save") {
                guard let id = store.activeProjectID else { return }
                let name = showName
                Task {
                    do { try await handoff.renameProject(id, to: name) }
                    catch { store.errorMessage = error.localizedDescription }
                }
            }
            .disabled(showName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
        .alert("Remove track?", isPresented: Binding(
            get: { trackToDelete != nil },
            set: { if !$0 { trackToDelete = nil } }
        )) {
            Button("Remove", role: .destructive) {
                if let trackToDelete { store.deleteTrack(trackToDelete.id) }
                trackToDelete = nil
            }
            Button("Cancel", role: .cancel) { trackToDelete = nil }
        } message: {
            Text("This removes the track and its cue list from this project. Your original imported file stays in Files.")
        }
        .alert("CodeCues", isPresented: Binding(
            get: { store.errorMessage != nil || playback.errorMessage != nil || fileNotice != nil },
            set: { if !$0 { store.errorMessage = nil; playback.errorMessage = nil; fileNotice = nil } }
        )) {
            Button("OK", role: .cancel) {
                store.errorMessage = nil
                playback.errorMessage = nil
                fileNotice = nil
            }
        } message: {
            Text(store.errorMessage ?? playback.errorMessage ?? fileNotice ?? "")
        }
    }

    private func browseProjectLibrary() {
        let currentFolder = store.activeProjectID.flatMap { store.organization.folderID(for: $0) }
        projectFolderPath = currentFolder.map { [$0] } ?? []
        showsProjects = true
    }

    private func trackNavigation(pinned: Bool) -> some View {
        NavigationStack {
            sidebar
                .navigationTitle("Tracks")
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Projects", action: browseProjectLibrary)
                        .accessibilityIdentifier("browseProjectsFromTracks")
                        .disabled(store.isImporting)
                    }
                    if !pinned && store.selectedTrack != nil {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showsTracks = false }
                        }
                    }
                    if !pinned {
                        ToolbarItem(placement: .topBarTrailing) {
                            ProjectExportMenu(selectedTrackID: store.selectedTrack?.id, hasTracks: !store.project.tracks.isEmpty,
                                              exportGrandMA3: exportGrandMA3,
                                              exportCuePointsCSV: exportCuePointsCSV,
                                              exportFolder: { chooseFile(.exportFolder(store.project.id)) })
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button("Import audio or video", systemImage: "plus") { chooseFile(.addMedia(store.activeProjectID)) }
                            Button("Rename project", systemImage: "pencil") {
                                showName = store.project.name
                                showsRename = true
                            }
                            Button("Settings", systemImage: "gearshape") { showsSettings = true }
                            Button("About CodeCues", systemImage: "info.circle") {
                                showsAbout = true
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .accessibilityLabel(pinned ? "Track library actions" : "Project actions")
                    }
                    ToolbarItem(placement: .bottomBar) { EditButton() }
                }
        }
    }

    private var sidebar: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 5) {
                    Text(store.project.name).font(.title3.weight(.semibold))
                    Text(store.project.tracks.count == 1 ? "1 track" : "\(store.project.tracks.count) tracks")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
                .listRowBackground(Color.clear)
            }
            Section("Tracks") {
                ForEach(store.project.tracks) { track in
                    Button {
                        store.selectedTrackID = track.id
                        showsTracks = false
                    } label: {
                        HStack(spacing: 11) {
                            Image(systemName: track.isVideo ? "film" : "waveform")
                                .foregroundStyle(CueTheme.accent)
                                .frame(width: 23)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(track.name).font(.subheadline.weight(.medium))
                                Text("\(track.cues.count) cues · \(Timecode.formatPosition(track.durationFrames, rate: track.rate))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if track.id == store.selectedTrackID {
                                Image(systemName: "checkmark").foregroundStyle(CueTheme.accent)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        if track.cuePointsCSV != nil {
                            Button(track.mediaFilename == nil ? "Link Media…" : "Relink Media…", systemImage: "link") {
                                chooseFile(.linkMedia(store.project.id, track.id))
                            }
                        }
                        Button("Remove track", systemImage: "trash", role: .destructive) {
                            trackToDelete = track
                        }
                    }
                }
                .onMove { source, destination in
                    store.moveTrack(fromOffsets: source, toOffset: destination)
                }
                Button {
                    chooseFile(.addMedia(store.activeProjectID))
                } label: {
                    Label(store.isImporting ? "Importing…" : "Import media", systemImage: "plus.circle.fill")
                }
                .disabled(store.isImporting || store.needsRecovery)
            }
        }
        .listStyle(.sidebar)
        .disabled(store.isImporting)
    }

    private func chooseFile(_ action: WorkspaceFileAction) {
        guard !showsImporter, fileProgress == nil, !store.isImporting else { return }
        fileAction = action
        showsImporter = true
    }

    private func handleFile(_ url: URL, action: WorkspaceFileAction) {
        Task {
            defer { fileProgress = nil }
            do {
                switch action {
                case .cuePointsCSV(let folder):
                    fileProgress = "Reading CuePoints CSV…"
                    let document = try await store.readCuePointsFile(url)
                    cuePointsReview = CuePointsImportRequest(document: document,
                        suggestedName: url.deletingPathExtension().lastPathComponent, folderID: folder)
                case .addMedia(let project):
                    guard project == store.activeProjectID else { throw LocalLibraryError.noSelection }
                    if let imported = await store.importMedia(url: url) {
                        showsTracks = false
                        importSettings = imported
                    }
                case .linkMedia(let project, let track):
                    guard project == store.activeProjectID else { throw LocalLibraryError.noSelection }
                    fileProgress = "Linking media…"
                    let linked = try await store.linkCuePointsMedia(url: url, to: track)
                    fileNotice = linked.notice ?? "Media linked to “" + linked.track.name + "”."
                case .exportFolder(let project):
                    guard project == store.activeProjectID else { throw LocalLibraryError.noSelection }
                    fileProgress = "Exporting CuePoints folder…"
                    let saved = try await store.exportCuePointsFolder(to: url)
                    fileNotice = "Saved “" + saved.lastPathComponent + "” in “" + url.lastPathComponent + "”."
                }
            } catch { store.errorMessage = error.localizedDescription }
        }
    }

    private func exportCuePointsCSV(_ trackID: UUID?) {
        do { exportItem = ExportItem(url: try store.exportCuePointsCSV(trackID: trackID)) }
        catch { store.errorMessage = error.localizedDescription }
    }

    private func exportGrandMA3() {
        do { exportItem = ExportItem(url: try store.exportGrandMA3()) }
        catch { store.errorMessage = error.localizedDescription }
    }
}

private enum WorkspaceFileAction {
    case addMedia(UUID?)
    case linkMedia(UUID, UUID)
    case cuePointsCSV(UUID?)
    case exportFolder(UUID)

    var types: [UTType] {
        switch self {
        case .addMedia, .linkMedia: [.audio, .movie]
        case .cuePointsCSV: [.commaSeparatedText]
        case .exportFolder: [.folder]
        }
    }
}

struct AboutView: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("CodeCues", systemImage: "waveform.path")
                        .font(.largeTitle.bold()).foregroundStyle(CueTheme.accent)
                    Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.2")")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Programming") {
                    Text("Mark cues with built-in or custom tags. Tap a cue to jump to its timecode. The menu beside each cue lets you change its tag, edit it, or delete it. Use Export to send the project to grandMA3 or save a CuePoints CSV.")
                    Text("Open Projects to create a show, rename it, or switch to another project. Import audio or video from the project's track list.")
                }
                Section("Timing") {
                    Text("Import detects recorded LTC and patches music and timecode to their source sides. Confirmed 24, 25, and 30 fps non-drop clocks set the timeline start. Track Settings lets you adjust the source, start, rate, and up to three seconds of generated pre-roll.")
                    Text("Playback pauses when CodeCues leaves the foreground.")
                }
                Section("Outputs") {
                    Text("Assign each available channel to track audio left, right, mono, LTC, or mute. Generated LTC and music use one audio timeline. An interface change pauses playback.")
                    Text("This development version has not yet been validated on an iPhone Duo or physical audio interface.")
                }
            }
            .navigationTitle("About")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
