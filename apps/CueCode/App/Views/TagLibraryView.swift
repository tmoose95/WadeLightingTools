import SwiftUI

struct TagLibraryView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: AppStore

    var body: some View {
        NavigationStack {
            List(store.project.availableTags) { tag in
                NavigationLink {
                    TagEditorForm(tag: tag)
                } label: {
                    Label(tag.displayName, systemImage: tag.symbolName)
                        .foregroundStyle(tag.color)
                }
            }
            .navigationTitle("Edit Tags")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    NavigationLink {
                        TagEditorForm(tag: nil)
                    } label: {
                        Label("Add Tag", systemImage: "plus")
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("tagLibraryAddTag")
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

struct TagEditorForm: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: AppStore
    let tag: CueTag?
    let onSave: (CueTag) -> Void
    @State private var name: String
    @State private var icon: CueTagIcon
    @State private var color: CueTagColor
    @State private var validationError: String?

    init(tag: CueTag?, onSave: @escaping (CueTag) -> Void = { _ in }) {
        self.tag = tag
        self.onSave = onSave
        _name = State(initialValue: tag?.displayName ?? "")
        _icon = State(initialValue: tag?.icon ?? .tag)
        _color = State(initialValue: tag?.paletteColor ?? .teal)
    }

    var body: some View {
        Form {
            Section("Tag name") {
                HStack {
                    Image(systemName: icon.rawValue).foregroundStyle(color.color)
                        .frame(width: 30).accessibilityHidden(true)
                    TextField("Tag name", text: $name)
                }
            }
            Section("Icon") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 48, maximum: 65))], spacing: 8) {
                    ForEach(CueTagIcon.allCases) { option in
                        Button { icon = option } label: {
                            Image(systemName: option.rawValue)
                                .font(.title3)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .foregroundStyle(option == icon ? color.color : Color.secondary)
                                .background(option == icon ? color.color.opacity(0.16) : .clear,
                                            in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(option.displayName)
                        .accessibilityAddTraits(option == icon ? .isSelected : [])
                    }
                }
                .padding(.vertical, 5)
            }
            Section("Color") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 48, maximum: 65))], spacing: 8) {
                    ForEach(CueTagColor.allCases) { option in
                        Button { color = option } label: {
                            ZStack {
                                Circle().fill(option.color).frame(width: 30, height: 30)
                                if option == color { Image(systemName: "checkmark").bold().foregroundStyle(.black) }
                            }
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(option.displayName)
                        .accessibilityAddTraits(option == color ? .isSelected : [])
                    }
                }
                .padding(.vertical, 5)
            }
            if let validationError { Text(validationError).foregroundStyle(.red) }
        }
        .navigationTitle(tag == nil ? "New Tag" : "Edit Tag")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button(tag == nil ? "Create" : "Save", action: save)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .protectHandoffDraft()
    }

    private func save() {
        do {
            let saved: CueTag
            if let tag {
                saved = try store.updateTag(id: tag.id, name: name, icon: icon, color: color)
            } else {
                saved = try store.createTag(named: name, icon: icon, color: color)
            }
            onSave(saved)
            dismiss()
        } catch {
            validationError = error.localizedDescription
        }
    }
}
