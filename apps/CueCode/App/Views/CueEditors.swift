import SwiftUI

struct CueEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let track: ShowTrack
    let tags: [CueTag]
    let original: Cue
    let onSave: (Cue) -> Void
    @State private var number: String
    @State private var label: String
    @State private var tagID: String
    @State private var timecode: String
    @State private var note: String
    @State private var validationError: String?

    init(track: ShowTrack, cue: Cue, tags: [CueTag], onSave: @escaping (Cue) -> Void) {
        self.track = track
        self.tags = tags
        self.original = cue
        self.onSave = onSave
        _number = State(initialValue: cue.number)
        _label = State(initialValue: cue.label)
        _tagID = State(initialValue: cue.tagID)
        _timecode = State(initialValue: Timecode.format(track.timecodeStartFrames + cue.frame, rate: track.rate))
        _note = State(initialValue: cue.note)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Cue") {
                    TextField("Number", text: $number).keyboardType(.decimalPad)
                    TextField("Label", text: $label)
                    Picker("Tag", selection: $tagID) {
                        ForEach(tags) { tag in
                            Label(tag.displayName, systemImage: tag.symbolName).tag(tag.id)
                        }
                    }
                }
                Section {
                    TextField("HH:MM:SS:FF", text: $timecode)
                        .font(.system(.title3, design: .monospaced))
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                    LabeledContent("Frame rate", value: track.rate.displayName)
                } header: {
                    Text("Cue timecode")
                } footer: {
                    Text("Enter the absolute timecode for this cue, including the track's start offset.")
                }
                Section("Notes") {
                    TextEditor(text: $note).frame(minHeight: 120)
                }
                if let validationError {
                    Section { Text(validationError).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Edit cue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.bold() }
            }
        }
        .protectHandoffDraft()
    }

    private func save() {
        do {
            let absolute = try Timecode.parse(timecode, rate: track.rate)
            let originalClock = Timecode.format(track.timecodeStartFrames + original.frame, rate: track.rate)
            var position = absolute - track.timecodeStartFrames
            // An unchanged end marker must not turn into frame zero on a 24-hour track.
            if timecode == originalClock {
                position = original.frame
            } else {
                if position < -track.configuredPreRollFrames { position += track.rate.framesPerDay }
                if position > track.durationFrames { position -= track.rate.framesPerDay }
            }
            guard position >= -track.configuredPreRollFrames, position <= track.durationFrames else {
                DebugLog.shared.record("validation", "cue_rejected", details: ["reason": "outside_track_range"])
                validationError = "That timecode is outside this track and its configured pre-roll."
                return
            }
            guard !number.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                DebugLog.shared.record("validation", "cue_rejected", details: ["reason": "missing_number_or_label"])
                validationError = "Enter a cue number and label."
                return
            }
            var cue = original
            cue.number = number.trimmingCharacters(in: .whitespacesAndNewlines)
            cue.label = label.trimmingCharacters(in: .whitespacesAndNewlines)
            if let tag = tags.first(where: { $0.id == tagID }) { cue.assign(tag: tag) }
            cue.frame = position
            cue.note = note
            onSave(cue)
            dismiss()
        } catch {
            DebugLog.shared.record("validation", "cue_rejected", details: diagnosticErrorFields(error))
            validationError = error.localizedDescription
        }
    }
}

struct TrackSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: AppStore
    let original: ShowTrack
    let importNotice: String?
    let onSave: (ShowTrack) -> Void
    @State private var name: String
    @State private var rate: FrameRate
    @State private var start: String
    @State private var routing: AudioRouting
    @State private var preRollSeconds: Int
    @State private var validationError: String?

    init(track: ShowTrack, importNotice: String? = nil, onSave: @escaping (ShowTrack) -> Void) {
        self.original = track
        self.importNotice = importNotice
        self.onSave = onSave
        _name = State(initialValue: track.name)
        _rate = State(initialValue: track.rate)
        _start = State(initialValue: Timecode.format(track.timecodeStartFrames, rate: track.rate))
        _routing = State(initialValue: track.audioRouting)
        _preRollSeconds = State(initialValue: track.preRollEnabled ? Int(track.preRollFrames / Int64(track.rate.nominalFPS)) : 0)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Track") { TextField("Track name", text: $name) }
                if let importNotice {
                    Section("Import result") { Text(importNotice) }
                }
                Section {
                    Picker("Timecode in file", selection: Binding(
                        get: { routing.sourceStripe },
                        set: { routing.selectSourceStripe($0) }
                    )) {
                        ForEach(StripedChannel.allCases) { source in
                            Text(source.displayName).tag(source)
                        }
                    }
                    if let source = routing.timecodeOnlySource {
                        LabeledContent("Detected on import", value: source == .mono ? "Mono LTC" : "LTC on both channels")
                    }
                } header: { Text("Source audio") } footer: {
                    Text("Import checks each channel for recorded LTC and patches the outputs. You can change the source here. Selecting recorded LTC turns off the generator and keeps that signal out of the music.")
                }
                Section {
                    LabeledContent("Music starts at") {
                        TextField("HH:MM:SS:FF", text: $start)
                            .font(.system(.body, design: .monospaced))
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled().textInputAutocapitalization(.never)
                            .frame(minWidth: 140)
                            .accessibilityLabel("Music starts at")
                    }
                    Picker("Frame rate", selection: $rate) {
                        ForEach(FrameRate.allCases) { option in Text(option.displayName).tag(option) }
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Pre-roll").font(.subheadline)
                        Picker("Pre-roll", selection: $preRollSeconds) {
                            Text("0 sec · Off").tag(0)
                            Text("1 sec").tag(1)
                            Text("2 sec").tag(2)
                            Text("3 sec").tag(3)
                        }
                        .pickerStyle(.segmented)
                    }
                    .padding(.vertical, 4)
                    if routing.generatorEnabled, let offset = try? Timecode.parse(start, rate: rate) {
                        LabeledContent("LTC begins at",
                                       value: Timecode.format(offset - Int64(preRollSeconds * rate.nominalFPS), rate: rate))
                        LabeledContent("Audio begins at", value: Timecode.format(offset, rate: rate))
                    }
                } header: { Text("Timecode & pre-roll") } footer: {
                    Text(routing.generatorEnabled
                         ? "The starting timecode belongs to the first audio sample. Pre-roll runs LTC before that point with silent music. Zero seconds disables pre-roll."
                         : "Import fills in the start and frame rate when it can verify recorded LTC at a supported rate. You can adjust either value here. Turn on Generator in the workspace to use pre-roll.")
                }
                Section {
                    Text("24, 25, and 30 fps non-drop formats are supported in this version.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if !routing.channels.contains(.ltc), routing.generatorEnabled {
                        Label("Assign LTC to an output channel in Audio outputs to send it.",
                              systemImage: "arrow.triangle.branch")
                            .font(.footnote)
                    }
                }
                if let validationError {
                    Section { Text(validationError).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Track & timecode")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.bold() }
            }
        }
        .protectHandoffDraft()
    }

    private func save() {
        do {
            let offset = try Timecode.parse(start, rate: rate)
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                DebugLog.shared.record("validation", "track_settings_rejected", details: ["reason": "empty_name"])
                validationError = "Enter a track name."
                return
            }
            var track = original
            track.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            track.rate = rate
            track.timecodeStartFrames = offset
            track.audioRouting = routing
            track.preRollEnabled = preRollSeconds > 0
            track.preRollFrames = Int64(preRollSeconds * rate.nominalFPS)
            if rate != original.rate {
                track.durationFrames = rate.frames(forSeconds: original.rate.seconds(forFrames: original.durationFrames))
                track.cues = original.cues.map { old in
                    var cue = old
                    let magnitude = rate.frames(forSeconds: Double(abs(old.frame)) / original.rate.framesPerSecond)
                    cue.frame = old.frame < 0 ? -magnitude : magnitude
                    return cue
                }
            }
            var draft = store.project
            draft.tracks = [track]
            try draft.validated()
            onSave(track)
            dismiss()
        } catch {
            DebugLog.shared.record("validation", "track_settings_rejected", details: diagnosticErrorFields(error))
            validationError = error.localizedDescription
        }
    }
}

private struct HandoffDraftModifier: ViewModifier {
    @EnvironmentObject private var store: AppStore
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { store.beginEditing(id) }
            .onDisappear { store.finishEditing(id) }
    }
}

extension View {
    func protectHandoffDraft() -> some View { modifier(HandoffDraftModifier()) }
}
