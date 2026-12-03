import SwiftUI

struct ProjectLibraryView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var handoff: ProjectHandoffSync
    @Binding var path: [UUID]
    let openWorkspace: () -> Void
    let openSettings: () -> Void
    let importCuePoints: (UUID?) -> Void

    @State private var nameRequest: LibraryNameRequest?
    @State private var moving: LibraryItem?
    @State private var deletion: LibraryItem?
    @State private var opening: UUID?
    @State private var modifying = false
    @State private var libraryError: String?

    private var folders: [ProjectFolder] { store.organization.folders }
    private var busy: Bool { opening != nil || modifying }

    var body: some View {
        NavigationStack(path: $path) {
            contents(in: nil)
                .navigationDestination(for: UUID.self) { id in
                    if let folder = folders.first(where: { $0.id == id }) { contents(in: folder) }
                }
        }
        .accessibilityIdentifier("projectLibrary")
        .task { await handoff.refreshProjects() }
        .onChange(of: folders.map(\.id), initial: true) { _, ids in
            if let current = path.last, !ids.contains(current) { path.removeAll() }
        }
        .sheet(item: $nameRequest) { request in
            LibraryNameForm(request: request) { name in
                switch request {
                case .createProject(let folder):
                    try await handoff.createProject(named: name, in: folder)
                    nameRequest = nil
                    openWorkspace()
                case .renameProject(let id, _):
                    try await handoff.renameProject(id, to: name)
                    nameRequest = nil
                case .createFolder:
                    let id = try await handoff.createFolder(named: name)
                    nameRequest = nil
                    path = [id]
                case .renameFolder(let id, _):
                    try await handoff.renameFolder(id, to: name)
                    nameRequest = nil
                }
            }
        }
        .sheet(item: $moving) { item in
            MoveProjectSheet(item: item) { projectID, destination in
                try await handoff.moveProject(projectID, to: destination)
                moving = nil
            }
        }
        .alert(item: $deletion) { item in
            Alert(title: Text("Delete “\(item.name)”?"), message: Text(item.message),
                  primaryButton: .destructive(Text(item.button)) {
                perform {
                    switch item {
                    case .project(let id, _): try await handoff.deleteProject(id)
                    case .folder(let id, _): try await handoff.deleteFolder(id)
                    }
                }
            }, secondaryButton: .cancel())
        }
        .alert("Project Library", isPresented: Binding(
            get: { libraryError != nil }, set: { if !$0 { libraryError = nil } }
        )) { Button("OK", role: .cancel) {} } message: { Text(libraryError ?? "") }
    }

    private func contents(in folder: ProjectFolder?) -> some View {
        let grouped = Dictionary(grouping: handoff.projects) { store.organization.folderID(for: $0.id) }
        let displayed = grouped[folder?.id] ?? []
        return List {
            if store.needsRecovery {
                Section("Project recovery") {
                    Text("CodeCues could not read the project library. Preserve the unreadable files to reopen it.")
                    Button("Preserve Files and Reopen Library") { store.recoverProjectLibrary() }
                }
            } else {
                if folder == nil, !folders.isEmpty {
                    Section("Folders") {
                        ForEach(folders) { item in folderRow(item, projectCount: grouped[item.id]?.count ?? 0) }
                    }
                }
                if !displayed.isEmpty {
                    Section(folder == nil && folders.isEmpty ? "Recent projects" : "Projects") {
                        ForEach(displayed) { projectRow($0) }
                    }
                } else if handoff.projects.isEmpty && folders.isEmpty && handoff.enabled && handoff.isRefreshingProjects {
                    ProgressView("Checking for projects…")
                } else if folder != nil || folders.isEmpty {
                    Section {
                        ContentUnavailableView {
                            Label(folder == nil ? "No projects yet" : "Empty folder", systemImage: "folder")
                        } description: {
                            Text(folder == nil ? "Create a project to import tracks and mark cues." :
                                    "Create a project here or move one from Projects.")
                        } actions: {
                            Button("Create Project") { nameRequest = .createProject(folder?.id) }
                                .buttonStyle(.borderedProminent)
                        }
                        .listRowBackground(Color.clear)
                    }
                }
            }
            if handoff.enabled { syncSection }
        }
        .navigationTitle(folder?.name ?? "Projects")
        .refreshable { await handoff.refreshProjects() }
        .toolbar {
            ToolbarItem(placement: .bottomBar) {
                Button("Import CuePoints CSV", systemImage: "square.and.arrow.down") { importCuePoints(folder?.id) }
                    .accessibilityIdentifier("importCuePointsCSV")
                    .disabled(store.needsRecovery || store.isImporting || busy)
            }
            if folder == nil {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Settings", systemImage: "gearshape", action: openSettings)
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if folder == nil {
                    Button("New Folder", systemImage: "folder.badge.plus") { nameRequest = .createFolder }
                        .accessibilityIdentifier("newProjectFolder")
                        .disabled(store.needsRecovery || busy)
                } else if let folder {
                    folderMenu(folder)
                }
                Button("New Project") { nameRequest = .createProject(folder?.id) }
                    .disabled(store.needsRecovery || busy)
            }
        }
    }

    private var syncSection: some View {
        Section("iCloud") {
            HStack {
                if handoff.isSyncing || handoff.isRefreshingProjects { ProgressView().controlSize(.small) }
                else { Image(systemName: "icloud").accessibilityHidden(true) }
                Text(handoff.status)
            }
            .font(.footnote)
            Button("Refresh Projects", systemImage: "arrow.clockwise") {
                Task { await handoff.refreshProjects() }
            }
            .disabled(handoff.isRefreshingProjects)
        }
    }

    private func folderRow(_ folder: ProjectFolder, projectCount: Int) -> some View {
        let item = LibraryItem.folder(folder.id, folder.name)
        return HStack(spacing: 6) {
            Button { path = [folder.id] } label: {
                HStack(spacing: 12) {
                    Image(systemName: "folder.fill").foregroundStyle(CueTheme.accent).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(folder.name).font(.headline)
                        Text(projectCount == 1 ? "1 project" : "\(projectCount) projects").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary).accessibilityHidden(true)
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("libraryFolderRow." + folder.id.uuidString)
            folderMenu(folder)
        }
        .swipeActions(edge: .leading) { leadingActions(item) }
        .swipeActions(edge: .trailing) { deleteAction(item).tint(.red) }
    }

    private func folderMenu(_ folder: ProjectFolder) -> some View {
        let item = LibraryItem.folder(folder.id, folder.name)
        return Menu {
            renameAction(item, inMenu: true)
            moveAction(item, inMenu: true)
            deleteAction(item, inMenu: true)
        } label: { Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44) }
        .buttonStyle(.borderless)
        .accessibilityLabel("Actions for folder " + folder.name)
        .disabled(busy)
    }

    private func projectRow(_ project: HandoffProjectChoice) -> some View {
        let item = LibraryItem.project(project.id, project.name)
        return HStack(spacing: 6) {
            Button {
                opening = project.id
                Task {
                    defer { opening = nil }
                    do {
                        try await handoff.openProject(project.id)
                        openWorkspace()
                    } catch { libraryError = error.localizedDescription }
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "music.note.list").foregroundStyle(CueTheme.accent).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(project.name).font(.headline)
                        Text(project.updatedAt.formatted(.relative(presentation: .named)))
                            .font(.caption).foregroundStyle(.secondary)
                        let location = project.isLocal
                            ? (project.isInCloud ? "On this device and iCloud" : "On this device") : "In iCloud"
                        Text(location).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if opening == project.id { ProgressView().controlSize(.small) }
                    else if store.activeProjectID == project.id {
                        Image(systemName: "checkmark").accessibilityLabel("Current project")
                    }
                }.padding(.vertical, 4).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("libraryProjectRow." + project.id.uuidString)
            .disabled(busy)
            Menu {
                renameAction(item, inMenu: true)
                moveAction(item, inMenu: true)
                deleteAction(item, inMenu: true)
            } label: { Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44) }
            .buttonStyle(.borderless)
            .accessibilityLabel("Actions for project " + project.name)
            .disabled(busy)
        }
        .swipeActions(edge: .leading) { leadingActions(item) }
        .swipeActions(edge: .trailing) { deleteAction(item).tint(.red) }
    }

    @ViewBuilder private func leadingActions(_ item: LibraryItem) -> some View {
        moveAction(item).tint(.blue)
        renameAction(item).tint(.indigo)
    }

    private func renameAction(_ item: LibraryItem, inMenu: Bool = false) -> some View {
        let title = item.isFolder ? "Rename Folder" : "Rename Project"
        return Button(inMenu ? title : "Rename", systemImage: "pencil") {
            switch item {
            case .folder(let id, let name): nameRequest = .renameFolder(id, name)
            case .project(let id, let name): nameRequest = .renameProject(id, name)
            }
        }
        .accessibilityIdentifier(item.isFolder ? "libraryRenameFolder" : "libraryRenameProject")
        .disabled(busy)
    }

    private func moveAction(_ item: LibraryItem, inMenu: Bool = false) -> some View {
        Button(inMenu ? "Move Project…" : "Move Project", systemImage: "folder") { moving = item }
            .accessibilityIdentifier(item.isFolder ? "libraryMoveIntoFolder" : "libraryMoveProject")
            .disabled(busy)
    }

    private func deleteAction(_ item: LibraryItem, inMenu: Bool = false) -> some View {
        // Only the confirmation deletes. A full swipe must leave the row available on Cancel.
        Button(inMenu ? item.button + "…" : "Delete", systemImage: "trash", role: inMenu ? .destructive : nil) {
            deletion = item
        }
        .accessibilityIdentifier(item.isFolder ? "libraryDeleteFolder" : "libraryDeleteProject")
        .disabled(busy)
    }

    private func perform(_ change: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        modifying = true
        Task {
            defer { modifying = false }
            do { try await change() }
            catch { libraryError = error.localizedDescription }
        }
    }
}

private enum LibraryItem: Identifiable {
    case project(UUID, String), folder(UUID, String)

    var id: UUID {
        switch self { case .project(let id, _), .folder(let id, _): id }
    }
    var name: String {
        switch self { case .project(_, let name), .folder(_, let name): name }
    }
    var isFolder: Bool {
        if case .folder = self { return true }
        return false
    }
    var button: String {
        switch self { case .project: "Delete Project"; case .folder: "Delete Folder" }
    }
    var message: String {
        switch self {
        case .project: "This removes the project from your library, including its tracks and cues. The deletion reaches other devices when iCloud sync is enabled. Original media in Files stays in place."
        case .folder: "Projects in this folder will move to the top level of Projects."
        }
    }
}

private enum LibraryNameRequest: Identifiable {
    case createProject(UUID?), renameProject(UUID, String), createFolder, renameFolder(UUID, String)

    var id: String {
        switch self {
        case .createProject(let folder): "new-" + (folder?.uuidString ?? "root")
        case .createFolder: "new-folder"
        case .renameProject(let id, _), .renameFolder(let id, _): id.uuidString
        }
    }
    var initialName: String {
        switch self {
        case .renameProject(_, let value), .renameFolder(_, let value): value
        default: ""
        }
    }
    var isNew: Bool {
        switch self { case .createProject, .createFolder: true; default: false }
    }
    var field: String {
        switch self { case .createFolder, .renameFolder: "Folder name"; default: "Project name" }
    }
    var title: String {
        switch self {
        case .createProject: "New Project"
        case .renameProject: "Rename Project"
        case .createFolder: "New Folder"
        case .renameFolder: "Rename Folder"
        }
    }
}

private struct LibraryNameForm: View {
    @Environment(\.dismiss) private var dismiss
    let request: LibraryNameRequest
    let submit: (String) async throws -> Void
    @State private var name: String
    @State private var saving = false
    @State private var errorText: String?
    @FocusState private var focusesName: Bool

    init(request: LibraryNameRequest, submit: @escaping (String) async throws -> Void) {
        self.request = request
        self.submit = submit
        _name = State(initialValue: request.initialName)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(request.field) {
                    TextField("Name", text: $name)
                        .accessibilityLabel(request.field).focused($focusesName).submitLabel(.done).onSubmit(save)
                }
                if saving { ProgressView("Saving…") }
                if let errorText { Text(errorText).foregroundStyle(.red) }
            }
            .navigationTitle(request.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(request.isNew ? "Create" : "Save", action: save).disabled(!canSave)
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

private struct MoveProjectSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var handoff: ProjectHandoffSync
    let item: LibraryItem
    let submit: (UUID, UUID?) async throws -> Void
    @State private var saving = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            List {
                switch item {
                case .project(let id, let name):
                    Section("Move “\(name)” to") {
                        destination("Projects", id: nil, projectID: id)
                        ForEach(store.organization.folders) { folder in
                            destination(folder.name, id: folder.id, projectID: id)
                        }
                    }
                case .folder(let id, let name):
                    projectsToMove(into: id, name: name)
                }
                if let errorText { Text(errorText).foregroundStyle(.red) }
            }
            .navigationTitle("Move Project")
            .navigationBarTitleDisplayMode(.inline)
            .accessibilityIdentifier("libraryMoveSheet")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
            }
        }
        .interactiveDismissDisabled(saving)
    }

    @ViewBuilder
    private func projectsToMove(into folder: UUID, name: String) -> some View {
        let eligible = handoff.projects.filter { store.organization.folderID(for: $0.id) != folder }
        if eligible.isEmpty {
            ContentUnavailableView("No projects to move", systemImage: "folder",
                description: Text("Projects outside “\(name)” will appear here."))
                .accessibilityIdentifier("libraryMoveEmpty")
        } else {
            Section("Move a project into “\(name)”") {
                ForEach(eligible) { project in
                    let originID = store.organization.folderID(for: project.id)
                    let origin = store.organization.folders.first(where: { $0.id == originID })?.name ?? "Projects"
                    Button { save(project.id, to: folder) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(project.name)
                            Text(origin).font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .disabled(saving)
                    .accessibilityIdentifier("moveSourceProject." + project.id.uuidString)
                }
            }
        }
    }

    private func destination(_ name: String, id: UUID?, projectID: UUID) -> some View {
        let current = store.organization.folderID(for: projectID) == id
        return Button { save(projectID, to: id) } label: {
            HStack {
                Label(name, systemImage: id == nil ? "tray.full" : "folder")
                Spacer()
                if current { Image(systemName: "checkmark").accessibilityLabel("Current location") }
            }
            .contentShape(Rectangle())
        }
        .disabled(saving || current)
        .accessibilityIdentifier("moveDestination." + (id?.uuidString ?? "root"))
    }

    private func save(_ projectID: UUID, to destination: UUID?) {
        guard !saving else { return }
        saving = true
        errorText = nil
        Task {
            defer { saving = false }
            do { try await submit(projectID, destination) }
            catch { errorText = error.localizedDescription }
        }
    }
}
