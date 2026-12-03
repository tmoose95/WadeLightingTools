import SwiftUI
import UniformTypeIdentifiers

struct DiagnosticsSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var diagnostics: DebugReportSettings
    @State private var chooseFolder = false

    var body: some View {
        NavigationStack {
            Form {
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
