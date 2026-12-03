import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct MainView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var diagnostics = DebugReportSettings()
    @State private var showsImporter = false
    @State private var importSettings: ShowTrack?
    @State private var showsRename = false
    @State private var showsAbout = false
    @State private var showsSettings = false
    @State private var showName = ""
    @State private var exportItem: ExportItem?
    @State private var showsTracks = false
    @State private var trackToDelete: ShowTrack?

    var body: some View {
        ZStack {
            CueTheme.backdrop.ignoresSafeArea()
            if let track = store.selectedTrack {
                TrackWorkspace(track: track, browseTracks: { showsTracks = true },
                               importMedia: { showsImporter = true }, exportCues: exportCSV,
                               openSettings: { showsSettings = true })
                    .accessibilityHidden(showsTracks)
                    .allowsHitTesting(!showsTracks)
            }
            if showsTracks || store.selectedTrack == nil {
                NavigationStack {
                    sidebar
                        .navigationTitle("CueCode")
                        .toolbar {
                            if store.selectedTrack != nil {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("Done") { showsTracks = false }
                                }
                            }
                            ToolbarItem(placement: .topBarTrailing) {
                                Menu {
                                    Button("Import audio or video", systemImage: "plus") {
                                        showsImporter = true
                                    }
                                    Button("Rename project", systemImage: "pencil") {
                                        showName = store.project.name
                                        showsRename = true
                                    }
                                    Button("Export cue sheet", systemImage: "square.and.arrow.up") {
                                        exportCSV()
                                    }
                                    Button("Settings", systemImage: "gearshape") { showsSettings = true }
                                    Button("About CueCode", systemImage: "info.circle") {
                                        showsAbout = true
                                    }
                                } label: {
                                    Image(systemName: "ellipsis.circle")
                                }
                                .accessibilityLabel("Project actions")
                            }
                            ToolbarItem(placement: .bottomBar) { EditButton() }
                        }
                }
            }
        }
        .onAppear { diagnostics.attach(store: store, playback: playback) }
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
            guard let new else { playback.pause(); return }
            // SwiftUI supplies equal old/new values for the initial invocation.
            // Load that initial selection as well as later transport changes.
            if old == new || old?.id != new.id || old?.rate != new.rate ||
                old?.mediaFilename != new.mediaFilename ||
                old?.durationFrames != new.durationFrames ||
                old?.timecodeStartFrames != new.timecodeStartFrames ||
                old?.audioRouting != new.audioRouting ||
                old?.preRollEnabled != new.preRollEnabled ||
                old?.preRollFrames != new.preRollFrames {
                loadSelection()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                playback.pause()
                UIApplication.shared.isIdleTimerDisabled = false
            }
            if phase == .background {
                Task {
                    do { try await DebugLog.shared.flush() }
                    catch { diagnostics.reportFailure(error) }
                }
            }
        }
        .onChange(of: playback.isPlaying) { _, playing in
            UIApplication.shared.isIdleTimerDisabled = playing && scenePhase == .active
        }
        .fileImporter(
            isPresented: $showsImporter,
            allowedContentTypes: [.audio, .movie],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    Task {
                        let previous = store.selectedTrackID
                        await store.importMedia(url: url)
                        if store.selectedTrackID != previous {
                            showsTracks = false
                            importSettings = store.selectedTrack
                        }
                    }
                }
            case .failure(let error):
                DebugLog.shared.record("import", "picker_failed", details: diagnosticErrorFields(error))
                store.errorMessage = error.localizedDescription
            }
        } onCancellation: {
            DebugLog.shared.record("import", "picker_cancelled")
        }
        .sheet(item: $exportItem) { item in ShareSheet(url: item.url) }
        .sheet(isPresented: $showsAbout) { AboutView() }
        .sheet(isPresented: $showsSettings) { DiagnosticsSettingsView().environmentObject(diagnostics) }
        .sheet(item: $importSettings) { track in
            TrackSettingsSheet(track: track) { store.updateTrack($0) }
        }
        .alert("Project name", isPresented: $showsRename) {
            TextField("Project name", text: $showName)
            Button("Save") { store.renameProject(showName) }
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
        .alert("CueCode", isPresented: Binding(
            get: { store.errorMessage != nil || playback.errorMessage != nil },
            set: { if !$0 { store.errorMessage = nil; playback.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {
                store.errorMessage = nil
                playback.errorMessage = nil
            }
        } message: {
            Text(store.errorMessage ?? playback.errorMessage ?? "")
        }
    }

    private var sidebar: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 5) {
                    Text(store.project.name).font(.title3.weight(.semibold))
                    Text("\(store.project.tracks.count) tracks · saved on this device")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
                .listRowBackground(Color.clear)
            }
            if store.needsRecovery {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Project needs recovery", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                        Text("The original file is preserved. Create a fresh practice project after copying the unreadable file to recovery storage.")
                            .font(.caption)
                        Button("Preserve file & start practice") {
                            store.recoverWithPracticeShow()
                        }
                        .disabled(store.isImporting)
                    }
                }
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
                        Button("Remove track", systemImage: "trash", role: .destructive) {
                            trackToDelete = track
                        }
                    }
                }
                .onMove { source, destination in
                    store.moveTrack(fromOffsets: source, toOffset: destination)
                }
                Button {
                    showsImporter = true
                } label: {
                    Label(store.isImporting ? "Importing…" : "Import media", systemImage: "plus.circle.fill")
                }
                .disabled(store.isImporting || store.needsRecovery)
            }
            Section {
                Label("Offline programming workspace", systemImage: "internaldrive")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .listStyle(.sidebar)
        .disabled(store.isImporting)
    }

    private func loadSelection() {
        if let track = store.selectedTrack {
            playback.load(track: track, url: store.mediaURL(for: track))
        } else {
            playback.pause()
        }
    }

    private func exportCSV() {
        do { exportItem = ExportItem(url: try store.exportCSV()) }
        catch { store.errorMessage = error.localizedDescription }
    }
}

struct AboutView: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("CueCode", systemImage: "waveform.path")
                        .font(.largeTitle.bold()).foregroundStyle(CueTheme.accent)
                    Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.2")")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("This first version") {
                    Text("Import media, mark and edit cues, configure audio outputs, and program against generated or recorded LTC. Export a CSV cue sheet. Edits save on this device.")
                    Text("The included practice track is an original 120 BPM click track for learning the controls.")
                }
                Section("Timing") {
                    Text("Supports 24, 25, and 30 fps non-drop timecode, an editable start offset, and 0–3 seconds of generated pre-roll. Cue positions are integer frames. Recorded LTC is declared manually.")
                    Text("Playback pauses when CueCode leaves the foreground.")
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
