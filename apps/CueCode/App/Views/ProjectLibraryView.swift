import SwiftUI

struct ProjectLibraryView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var handoff: ProjectHandoffSync
    let openWorkspace: () -> Void
    let openSettings: () -> Void

    @State private var nameRequest: ProjectNameRequest?
    @State private var opening: UUID?
    @State private var openError: String?

    var body: some View {
        NavigationStack {
            List {
                if store.needsRecovery {
                    Section("Project recovery") {
                        Text("CodeCues could not read the project library. Preserve the unreadable files to reopen it.")
                        Button("Preserve Files and Reopen Library") { store.recoverProjectLibrary() }
                    }
                } else if handoff.projects.isEmpty && handoff.enabled && handoff.isRefreshingProjects {
                    ProgressView("Checking for projects…")
                } else if handoff.projects.isEmpty {
                    Section {
                        ContentUnavailableView {
                            Label("No projects yet", systemImage: "folder")
                        } description: {
                            Text("Create a project to import tracks and mark cues.")
                        } actions: {
                            Button("Create Project") { nameRequest = .create }
                                .buttonStyle(.borderedProminent)
                        }
                        .listRowBackground(Color.clear)
                    }
                } else {
                    Section("Recent projects") {
                        ForEach(handoff.projects) { project in
                            projectRow(project)
                        }
                    }
                }
                if handoff.enabled {
                    Section("iCloud") {
                        HStack {
                            if handoff.isSyncing || handoff.isRefreshingProjects {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "icloud").accessibilityHidden(true)
                            }
                            Text(handoff.status)
                        }
                        .font(.footnote)
                        Button("Refresh Projects", systemImage: "arrow.clockwise") {
                            Task { await handoff.refreshProjects() }
                        }
                        .disabled(handoff.isRefreshingProjects)
                    }
                }
            }
            .navigationTitle("Projects")
            .refreshable { await handoff.refreshProjects() }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Settings", systemImage: "gearshape", action: openSettings)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("New Project") { nameRequest = .create }
                    .disabled(store.needsRecovery || opening != nil)
                }
            }
        }
        .accessibilityIdentifier("projectLibrary")
        .task { await handoff.refreshProjects() }
        .sheet(item: $nameRequest) { request in
            ProjectNameForm(request: request) { name in
                switch request {
                case .create:
                    try await handoff.createProject(named: name)
                    nameRequest = nil
                    openWorkspace()
                case .rename(let id, _):
                    try await handoff.renameProject(id, to: name)
                    nameRequest = nil
                }
            }
        }
        .alert("Couldn’t open project", isPresented: Binding(
            get: { openError != nil }, set: { if !$0 { openError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: { Text(openError ?? "") }
    }

    private func projectRow(_ project: HandoffProjectChoice) -> some View {
        HStack(spacing: 10) {
            Button {
                opening = project.id
                Task {
                    defer { opening = nil }
                    do {
                        try await handoff.openProject(project.id)
                        openWorkspace()
                    } catch {
                        openError = error.localizedDescription
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "folder")
                        .foregroundStyle(CueTheme.accent)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(project.name).font(.headline)
                        Text(project.updatedAt.formatted(.relative(presentation: .named)))
                            .font(.caption).foregroundStyle(.secondary)
                        let location = project.isLocal
                            ? (project.isInCloud ? "On this device and iCloud" : "On this device")
                            : "In iCloud"
                        Text(location).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if opening == project.id {
                        ProgressView().controlSize(.small)
                    } else if store.activeProjectID == project.id {
                        Image(systemName: "checkmark").accessibilityLabel("Current project")
                    }
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(opening != nil)
            Button {
                nameRequest = .rename(project.id, project.name)
            } label: {
                Image(systemName: "pencil").frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Rename " + project.name)
            .disabled(opening != nil)
        }
    }
}

private enum ProjectNameRequest: Identifiable {
    case create
    case rename(UUID, String)

    var id: String {
        switch self {
        case .create: "new"
        case .rename(let id, _): id.uuidString
        }
    }

    var initialName: String {
        if case .rename(_, let name) = self { return name }
        return ""
    }

    var isNew: Bool {
        if case .create = self { return true }
        return false
    }
}

private struct ProjectNameForm: View {
    @Environment(\.dismiss) private var dismiss
    let request: ProjectNameRequest
    let submit: (String) async throws -> Void
    @State private var name: String
    @State private var saving = false
    @State private var errorText: String?
    @FocusState private var focusesName: Bool

    init(request: ProjectNameRequest, submit: @escaping (String) async throws -> Void) {
        self.request = request
        self.submit = submit
        _name = State(initialValue: request.initialName)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Project name") {
                    TextField("Name", text: $name)
                        .accessibilityLabel("Project name")
                        .focused($focusesName)
                        .submitLabel(.done)
                        .onSubmit(save)
                }
                if saving { ProgressView(request.isNew ? "Creating project…" : "Renaming project…") }
                if let errorText { Text(errorText).foregroundStyle(.red) }
            }
            .navigationTitle(request.isNew ? "New Project" : "Rename Project")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(request.isNew ? "Create" : "Save", action: save)
                        .disabled(!canSave)
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .onAppear { focusesName = true }
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { !saving && !trimmedName.isEmpty && (request.isNew || trimmedName != request.initialName) }

    private func save() {
        guard canSave else { return }
        let value = trimmedName
        saving = true
        errorText = nil
        Task {
            defer { saving = false }
            do { try await submit(value) }
            catch { errorText = error.localizedDescription }
        }
    }
}
