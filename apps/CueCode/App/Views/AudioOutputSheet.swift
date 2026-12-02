import SwiftUI
import AVKit

struct AudioOutputSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var playback: PlaybackController
    let original: ShowTrack
    let onSave: (ShowTrack) -> Void
    @State private var routing: AudioRouting
    @State private var validationError: String?

    init(track: ShowTrack, onSave: @escaping (ShowTrack) -> Void) {
        original = track
        self.onSave = onSave
        _routing = State(initialValue: track.audioRouting)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(playback.routeName).font(.headline)
                            Text("\(playback.outputChannelCount) output channels · \(Int(playback.sampleRate)) Hz")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        SystemRoutePicker().frame(width: 44, height: 44)
                    }
                    Button("Refresh connected output", systemImage: "arrow.clockwise") {
                        playback.refreshRoute()
                        extendMapIfNeeded()
                    }
                    if routing.channels.count > playback.outputChannelCount {
                        Text("This saved map needs \(routing.channels.count) channels. The connected output has \(playback.outputChannelCount).")
                            .font(.footnote).foregroundStyle(.orange)
                        Button("Resize map to connected output") {
                            routing.channels = Array(routing.channels.prefix(max(1, playback.outputChannelCount)))
                        }
                    }
                } header: { Text("Output device") } footer: {
                    Text("CueCode uses the active iOS audio route. Connect a compatible USB audio interface for separate physical channels.")
                }
                Section("Quick routing") {
                    Button("Stereo audio", systemImage: "hifispeaker.2") {
                        applyPreset([.audioLeft, .audioRight])
                    }
                    .disabled(playback.outputChannelCount < 2)
                    Button("TC left · Audio right", systemImage: "arrow.left.arrow.right") {
                        applyPreset([.ltc, .audioMono])
                    }
                    .disabled(playback.outputChannelCount < 2)
                    Button("Audio left · TC right", systemImage: "arrow.left.arrow.right") {
                        applyPreset([.audioMono, .ltc])
                    }
                    .disabled(playback.outputChannelCount < 2)
                    Button("Stereo audio + TC on channel 3", systemImage: "point.3.connected.trianglepath.dotted") {
                        applyPreset([.audioLeft, .audioRight, .ltc])
                    }
                    .disabled(playback.outputChannelCount < 3)
                }
                Section {
                    ForEach(routing.channels.indices, id: \.self) { index in
                        Picker(channelName(index), selection: Binding(
                            get: {
                                routing.channels.indices.contains(index) ? routing.channels[index] : .mute
                            },
                            set: {
                                // A route resize can remove this row before
                                // SwiftUI has retired its existing binding.
                                if routing.channels.indices.contains(index) { routing.channels[index] = $0 }
                            }
                        )) {
                            ForEach(OutputSignal.allCases) { signal in
                                Text(signal.displayName).tag(signal)
                            }
                        }
                    }
                } header: { Text("Channel assignments") } footer: {
                    Text("Each physical output carries one selected signal. Mono averages the clean left and right audio. A declared timecode stripe never enters the music mix.")
                }
                Section("Levels") {
                    gainControl("Track audio", gain: $routing.musicGain)
                    gainControl("LTC", gain: $routing.ltcGain)
                }
                Section {
                    if routing.channels.contains(.ltc) {
                        if !playback.canOutputLTC {
                            Label("Connect a wired audio output before playing LTC.", systemImage: "cable.connector")
                                .foregroundStyle(.orange)
                        }
                        Text("Route the LTC channel to the console's timecode input. Route music channels to your listening path.")
                            .font(.footnote)
                    }
                    if !routing.generatorEnabled && routing.sourceStripe == .none {
                        Text("Generator is off and this file has no declared timecode. Channels assigned to LTC will be silent.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        LabeledContent("LTC source", value: routing.generatorEnabled ? "Generator" : routing.sourceStripe.displayName)
                    }
                }
                if let validationError { Section { Text(validationError).foregroundStyle(.red) } }
            }
            .navigationTitle("Audio outputs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.bold() }
            }
            .onAppear {
                playback.refreshRoute()
                extendMapIfNeeded()
            }
        }
    }

    private func channelName(_ index: Int) -> String {
        if routing.channels.count == 2 {
            return index == 0 ? "Channel 1 · Left" : "Channel 2 · Right"
        }
        return "Channel \(index + 1)"
    }

    private func gainControl(_ title: String, gain: Binding<Float>) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title)
                Spacer()
                Text(gain.wrappedValue <= 0 ? "Mute" : String(format: "%.1f dB", 20 * log10(gain.wrappedValue)))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Slider(value: gain, in: 0...1).accessibilityLabel("\(title) level")
        }
        .padding(.vertical, 5)
    }

    private func extendMapIfNeeded() {
        let count = max(1, playback.outputChannelCount)
        if routing.channels.count < count {
            routing.channels += Array(repeating: .mute, count: count - routing.channels.count)
        }
    }

    private func applyPreset(_ signals: [OutputSignal]) {
        let count = max(signals.count, playback.outputChannelCount)
        routing.channels = signals + Array(repeating: .mute, count: count - signals.count)
    }

    private func save() {
        do {
            try routing.validated(channelCount: routing.channels.count)
            var updated = original
            updated.audioRouting = routing
            onSave(updated)
            dismiss()
        } catch { validationError = error.localizedDescription }
    }
}

private struct SystemRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.prioritizesVideoDevices = false
        view.tintColor = .systemGray
        view.activeTintColor = .systemOrange
        return view
    }
    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}
