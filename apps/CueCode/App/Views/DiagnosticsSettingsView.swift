import SwiftUI
import UniformTypeIdentifiers

struct DiagnosticsSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var diagnostics: DebugReportSettings
    @EnvironmentObject private var handoff: ProjectHandoffSync
    @EnvironmentObject private var store: AppStore
    @State private var chooseFolder = false
    @State private var confirmAccountChange = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Sync projects with iCloud", isOn: Binding(
                        get: { handoff.enabled }, set: handoff.setEnabled
                    ))
                    if handoff.enabled {
                        if handoff.isSyncing { ProgressView("Syncing…") }
                        Text(handoff.status).font(.footnote)
                        if handoff.accountChanged {
                            Button("Use Current iCloud Account") { confirmAccountChange = true }
                        } else {
                            Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") {
                                Task { try? await handoff.synchronize() }
                            }
                            .disabled(handoff.isSyncing)
                        }
                        if handoff.conflictCount > 0 {
                            NavigationLink("Review Concurrent Edits (\(handoff.conflictCount))") {
                                HandoffConflictReview(handoff: handoff, project: store.project)
                            }
                        }
                    }
                } header: { Text("iCloud handoff") } footer: {
                    Text("Sync projects, imported audio and video, and your last track and position through your iCloud account. Projects open paused on the receiving device.")
                }
                if handoff.enabled && !handoff.projects.isEmpty {
                    Section("Projects") {
                        ForEach(handoff.projects) { item in
                            Button {
                                Task { try? await handoff.synchronize(open: item.id) }
                            } label: {
                                HStack {
                                    Text(item.name)
                                    Spacer()
                                    if item.id == store.project.id { Image(systemName: "checkmark") }
                                }
                            }
                            .disabled(item.id == store.project.id || handoff.isSyncing)
                        }
                    }
                }
                Section {
                    Button {
                        if diagnostics.hasFolder {
                            Task { await diagnostics.save() }
                        } else {
                            chooseFolder = true
                        }
                    } label: {
                        Label("Save Debug Report", systemImage: "doc.badge.arrow.up")
                    }
                    .accessibilityIdentifier("saveDebugReport")
                    .disabled(diagnostics.isSaving)
                    if diagnostics.hasFolder {
                        Toggle("Automatically update report", isOn: Binding(
                            get: { diagnostics.automaticallyUpdates },
                            set: { diagnostics.setAutomaticUpdates($0) }
                        ))
                        .disabled(diagnostics.isSaving)
                    }
                } header: { Text("Diagnostics") } footer: {
                    Text("The JSON report includes recent app events, playback and timecode settings, and audio routing.")
                }
                Section {
                    if let folderName = diagnostics.folderName {
                        LabeledContent("Folder", value: folderName)
                        Button("Change Folder", systemImage: "folder") { chooseFolder = true }
                            .disabled(diagnostics.isSaving)
                    } else {
                        Text("Choose the CueCode folder when saving your first report.")
                    }
                } header: { Text("Report destination") } footer: {
                    Text("iCloud Drive → Documents → ChatGPT → CueCode")
                }
                if let file = diagnostics.filename {
                    Section("Linked report") {
                        Text(file).font(.footnote.monospaced()).textSelection(.enabled)
                        if let lastSaved = diagnostics.lastSaved {
                            LabeledContent("Last saved") { Text(lastSaved, format: .dateTime.hour().minute().second()) }
                        }
                    }
                }
                if diagnostics.isSaving { ProgressView("Saving report…") }
                if let error = diagnostics.errorMessage {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .alert("Use this iCloud account?", isPresented: $confirmAccountChange) {
                Button("Sync to This Account") { handoff.useCurrentAccount() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("CueCode will sync this project and its media to the account now signed in on this device.")
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .fileImporter(isPresented: $chooseFolder, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
                switch result {
                case .success(let folders):
                    if let folder = folders.first { Task { await diagnostics.save(pickedFolder: folder) } }
                case .failure(let error):
                    let nsError = error as NSError
                    if nsError.domain != NSCocoaErrorDomain || nsError.code != CocoaError.userCancelled.rawValue {
                        DebugLog.shared.record("diagnostics", "folder_picker_failed", details: diagnosticErrorFields(error))
                        diagnostics.reportFailure(error)
                    } else {
                        DebugLog.shared.record("diagnostics", "folder_picker_cancelled")
                    }
                }
            } onCancellation: {
                DebugLog.shared.record("diagnostics", "folder_picker_cancelled")
            }
        }
    }
}

private struct HandoffConflictReview: View {
    @ObservedObject var handoff: ProjectHandoffSync
    let project: ShowProject

    var body: some View {
        List {
            if handoff.conflicts.isEmpty { Text("All edits have been resolved.") }
            ForEach(handoff.conflicts, id: \.key) { conflict in
                Section {
                    ForEach(conflict.alternatives, id: \.version) { option in
                        Button {
                            Task { await handoff.resolve(conflict, with: option) }
                        } label: {
                            Text(value(option, field: conflict.field)).multilineTextAlignment(.leading)
                        }
                    }
                } header: {
                    Text("\(rowName(conflict.row)) · \(conflict.field.capitalized)")
                } footer: {
                    Text("Select the value to keep on your devices.")
                }
            }
            Text(handoff.status).font(.footnote).foregroundStyle(.secondary)
        }
        .navigationTitle("Concurrent edits")
    }

    private func rowName(_ row: String) -> String {
        let id = row.split(separator: "/").last.map(String.init) ?? row
        if let track = project.tracks.first(where: { $0.id.uuidString == id }) { return track.name }
        if let cue = project.tracks.lazy.flatMap(\.cues).first(where: { $0.id.uuidString == id }) {
            return "Cue \(cue.number) · \(cue.label)"
        }
        if let tag = project.customTags.first(where: { $0.id == id }) { return tag.displayName }
        return row == "resume" ? "Playhead" : (row == "project" ? project.name : row)
    }

    private func value(_ alternative: HandoffAlternative, field: String) -> String {
        let bytes = alternative.value
        let decoder = JSONDecoder()
        if field == "present", let keep = try? decoder.decode(Bool.self, from: bytes) {
            return keep ? "Keep item" : "Delete item"
        }
        if field == "position", let mark = try? decoder.decode(HandoffPosition.self, from: bytes),
           let track = project.tracks.first(where: { $0.id == mark.trackID }) {
            return "\(track.name) · \(Timecode.format(track.timecodeStartFrames + mark.frame, rate: track.rate))"
        }
        if let text = try? decoder.decode(String.self, from: bytes) {
            return text.isEmpty ? "(Empty)" : (field == "parent" ? rowName("track/" + text) : text)
        }
        if let order = try? decoder.decode([String].self, from: bytes) {
            return order.map(rowName).joined(separator: " → ")
        }
        if field == "cue", let cue = try? decoder.decode(Cue.self, from: bytes) {
            return project.tag(for: cue).displayName
        }
        if let object = try? JSONSerialization.jsonObject(with: bytes),
           let formatted = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) {
            return String(decoding: formatted, as: UTF8.self)
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

private extension HandoffConflict {
    var key: String { row + "/" + field }
}
