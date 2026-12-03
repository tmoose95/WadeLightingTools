import SwiftUI
import UniformTypeIdentifiers

struct CuePointsImportRequest: Identifiable {
    let id = UUID()
    let document: CuePointsDocument
    let suggestedName: String
    let folderID: UUID?
}

private struct TrackImportTiming: Identifiable {
    let track: CuePointsPreviewTrack
    let sourceIndex: Int
    var rate: FrameRate?
    var start = ""
    var preRoll = 0
    var id: Int { track.id }
}

struct CuePointsImportView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: AppStore
    let request: CuePointsImportRequest
    let commit: (ShowProject, UUID?, URL?) async throws -> Void

    @State private var name: String
    @State private var folder: UUID?
    @State private var timings: [TrackImportTiming]
    @State private var choosesMedia = false
    @State private var mediaFolder: URL?
    @State private var matches: CuePointsMediaMatches?
    @State private var checkingMedia = false
    @State private var scanTask: Task<Void, Never>?
    @State private var saving = false
    @State private var errorText: String?

    init(request: CuePointsImportRequest, commit: @escaping (ShowProject, UUID?, URL?) async throws -> Void) {
        self.request = request
        self.commit = commit
        _name = State(initialValue: request.suggestedName)
        _folder = State(initialValue: request.folderID)
        _timings = State(initialValue: request.document.tracks.enumerated().map { index, track in
            TrackImportTiming(track: track, sourceIndex: index, rate: track.rate)
        })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Project") {
                    TextField("Project name", text: $name)
                        .accessibilityIdentifier("cuePointsProjectName")
                    Picker("Folder", selection: $folder) {
                        Text("Projects").tag(nil as UUID?)
                        ForEach(store.organization.folders) { item in Text(item.name).tag(Optional(item.id)) }
                    }
                    LabeledContent("Tracks", value: String(timings.count))
                    LabeledContent("Cues", value: String(request.document.cueCount))
                    LabeledContent("Marker types", value: String(request.document.markerTypes.count))
                    let incomplete = timings.filter { $0.rate == nil || $0.start.isEmpty }.count
                    if incomplete > 0 {
                        Text(incomplete == 1 ? "1 track needs timing before import." : "\(incomplete) tracks need timing before import.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                mediaSection
                Section {
                    if timings.count > 1, timings.contains(where: { $0.track.rate == nil }) {
                        Menu("Set all missing frame rates") {
                            ForEach(FrameRate.allCases) { rate in
                                Button(rate.displayName) {
                                    for i in timings.indices where timings[i].track.rate == nil && timings[i].rate == nil {
                                        timings[i].rate = rate
                                    }
                                }
                            }
                        }
                        .disabled(!timings.contains { $0.rate == nil })
                    }
                    Button(timings.count == 1 ? "Set music start to 00:00:00:00" : "Set blank music starts to 00:00:00:00") {
                        for i in timings.indices where timings[i].start.isEmpty { timings[i].start = "00:00:00:00" }
                    }
                    .disabled(!timings.contains { $0.start.isEmpty })
                } header: {
                    Text("Track timing")
                } footer: {
                    Text("Enter the timecode of the first media sample for each track. The first cue can occur later.")
                }
                ForEach($timings) { $timing in timingSection($timing) }
            }
            .disabled(saving)
            .navigationTitle("Import CuePoints CSV")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Importing…" : "Import", action: save)
                        .disabled(!canSave)
                        .accessibilityIdentifier("confirmCuePointsImport")
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .onDisappear { scanTask?.cancel() }
        .alert("CuePoints Import", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("OK", role: .cancel) { errorText = nil }
        } message: { Text(errorText ?? "") }
        .fileImporter(isPresented: $choosesMedia, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls): if let url = urls.first { scan(url) }
            case .failure(let error): errorText = error.localizedDescription
            }
        } onCancellation: {}
        .onChange(of: store.organization.folders.map(\.id)) { _, ids in
            if let selected = folder, !ids.contains(selected) {
                folder = nil
                errorText = "The chosen project folder was deleted. Select a new folder or keep Projects."
            }
        }
    }

    private var mediaSection: some View {
        Section {
            Button(mediaFolder == nil ? "Choose Media Folder…" : "Change Media Folder…", systemImage: "folder") {
                choosesMedia = true
            }
            .disabled(checkingMedia)
            .accessibilityIdentifier("chooseCuePointsMediaFolder")
            if checkingMedia { ProgressView("Checking media filenames…") }
            if let mediaFolder, let matches {
                LabeledContent("Folder", value: mediaFolder.lastPathComponent)
                LabeledContent("Matched", value: String(matches.matched.count))
                LabeledContent("Ambiguous", value: String(matches.ambiguous.count))
                LabeledContent("Unmatched", value: String(timings.count - matches.matched.count - matches.ambiguous.count))
                Button("Import without media") {
                    self.mediaFolder = nil
                    self.matches = nil
                }
                .disabled(checkingMedia)
            }
        } header: {
            Text("Media (optional)")
        } footer: {
            Text("Choose the CuePoints bundle folder or CP_Media_Bundle to match recordings to tracks. You can link missing or ambiguous recordings from each track later.")
        }
    }

    private func timingSection(_ timing: Binding<TrackImportTiming>) -> some View {
        let draft = timing.wrappedValue
        return Section {
            LabeledContent("Cues", value: String(draft.track.cueCount))
            if let first = draft.track.firstPosition { LabeledContent("First cue in CSV", value: first) }
            if let rate = draft.track.rate {
                LabeledContent("Frame rate from CSV", value: rate.displayName)
            } else {
                Picker("Frame rate (missing in CSV)", selection: timing.rate) {
                    Text("Choose…").tag(nil as FrameRate?)
                    ForEach(FrameRate.allCases) { rate in Text(rate.displayName).tag(Optional(rate)) }
                }
                .accessibilityIdentifier("cuePointsRate.\(draft.id)")
            }
            LabeledContent("Music start") {
                TextField("HH:MM:SS:FF", text: timing.start)
                    .multilineTextAlignment(.trailing).monospacedDigit()
                    .keyboardType(.numbersAndPunctuation).autocorrectionDisabled()
                    .accessibilityLabel("Music start for " + draft.track.name)
                    .accessibilityIdentifier("cuePointsStart.\(draft.id)")
            }
            Picker("Pre-roll", selection: timing.preRoll) {
                ForEach(0...3, id: \.self) { seconds in Text("\(seconds) s").tag(seconds) }
            }
            if let matches {
                if let file = matches.matched[draft.sourceIndex] { LabeledContent("Media", value: file.lastPathComponent) }
                else { LabeledContent("Media", value: matches.ambiguous.contains(draft.sourceIndex) ? "Multiple matches" : "No match") }
            }
        } header: {
            if let number = draft.track.trackNumber { Text("Track \(number) · \(draft.track.name)") }
            else { Text(draft.track.name) }
        }
    }

    private var canSave: Bool {
        !saving && !checkingMedia && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        timings.allSatisfy { $0.rate != nil && !$0.start.isEmpty }
    }

    private func scan(_ url: URL) {
        scanTask?.cancel()
        checkingMedia = true
        mediaFolder = nil
        matches = nil
        errorText = nil
        let trackNames = request.document.tracks.map(\.name)
        let reader = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return try CuePointsMediaFolder.inspect(in: url, trackNames: trackNames)
        }
        scanTask = Task {
            defer { checkingMedia = false }
            do {
                let result = try await withTaskCancellationHandler {
                    try await reader.value
                } onCancel: { reader.cancel() }
                try Task.checkCancellation()
                mediaFolder = url
                matches = result
            } catch is CancellationError {
                return
            } catch { errorText = error.localizedDescription }
        }
    }

    private func save() {
        guard canSave else { return }
        saving = true
        errorText = nil
        Task {
            defer { saving = false }
            do {
                var chosen = [Int: CuePointsTrackTiming]()
                for draft in timings {
                    if let rate = draft.rate {
                        chosen[draft.id] = CuePointsTrackTiming(rate: rate, musicStart: draft.start, preRollSeconds: draft.preRoll)
                    }
                }
                let document = request.document, title = name.trimmingCharacters(in: .whitespacesAndNewlines)
                let settings = chosen
                let project = try await Task.detached(priority: .userInitiated) {
                    try document.makeProject(named: title, timings: settings)
                }.value
                try await commit(project, folder, mediaFolder)
            } catch { errorText = error.localizedDescription }
        }
    }
}

struct ProjectExportMenu: View {
    let selectedTrackID: UUID?
    let exportCueSheet: () -> Void
    let exportCuePointsCSV: (UUID?) -> Void
    let exportFolder: () -> Void

    var body: some View {
        Menu {
            Section("CodeCues") {
                Button("Project Cue Sheet CSV", action: exportCueSheet)
                    .accessibilityIdentifier("exportCueSheetCSV")
            }
            Section("CuePoints") {
                Button("Current Track CSV") {
                    if let selectedTrackID { exportCuePointsCSV(selectedTrackID) }
                }
                .disabled(selectedTrackID == nil)
                .accessibilityIdentifier("exportCuePointsTrackCSV")
                Button("Whole Project CSV") { exportCuePointsCSV(nil) }
                    .accessibilityIdentifier("exportCuePointsProjectCSV")
                Button("Folder with Media…", systemImage: "folder", action: exportFolder)
                    .accessibilityIdentifier("exportCuePointsMediaFolder")
            }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: "square.and.arrow.up").font(.body)
                Text("Export").font(.caption2.weight(.medium))
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Export")
        .accessibilityIdentifier("projectExportMenu")
    }
}
