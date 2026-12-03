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
                        Image(systemName: playback.isUSBOutput ? "cable.connector" : "speaker.wave.2")
                            .font(.title2).foregroundStyle(CueTheme.trace)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(playback.routeName).font(.headline)
                            Text("\(playback.isUSBOutput ? "USB audio · " : "")\(playback.outputChannelCount) outputs · \(Int(playback.sampleRate)) Hz")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        SystemRoutePicker().frame(width: 44, height: 44)
                    }
                    Button("Refresh connected output", systemImage: "arrow.clockwise") {
                        playback.refreshRoute()
                    }
                    if let note = playback.channelRequestNote {
                        Text(note).font(.footnote).foregroundStyle(.secondary)
                    }
                    if routing.channels.count > playback.outputChannelCount {
                        Text("This saved map needs \(routing.channels.count) channels. The connected output has \(playback.outputChannelCount).")
                            .font(.footnote).foregroundStyle(.orange)
                        Button("Resize map to connected output") {
                            routing.channels = Array(routing.channels.prefix(playback.outputChannelCount))
                        }
                        .disabled(playback.outputChannelCount == 0)
                    }
                } header: { Text("Output device") } footer: {
                    Text("Connect a USB‑C DAC or interface. Its available outputs appear here automatically.")
                }
                Section("Quick routing") {
                    Menu("Apply a preset", systemImage: "slider.horizontal.3") {
                        Button("Stereo audio", systemImage: "hifispeaker.2") {
                            applyPreset([.audioLeft, .audioRight])
                        }
                        .disabled(playback.outputChannelCount < 2)
                        Button("TC left · Audio right", systemImage: "arrow.left.arrow.right") {
                            applyPreset(AudioRouting.tcLeft.channels)
                        }
                        .disabled(playback.outputChannelCount < 2)
                        Button("Audio left · TC right", systemImage: "arrow.left.arrow.right") {
                            applyPreset(AudioRouting.tcRight.channels)
                        }
                        .disabled(playback.outputChannelCount < 2)
                        Button("Stereo audio + TC on channel 3", systemImage: "point.3.connected.trianglepath.dotted") {
                            applyPreset([.audioLeft, .audioRight, .ltc])
                        }
                        .disabled(playback.outputChannelCount < 3)
                    }
                }
                Section {
                    ForEach(routing.channels.indices, id: \.self) { index in
                        let current = routing.channels[index]
                        Menu {
                            ForEach(OutputSignal.assignable) { signal in
                                Button {
                                    if routing.channels.indices.contains(index) { routing.channels[index] = signal }
                                } label: {
                                    if current == signal { Label(signal.displayName, systemImage: "checkmark") }
                                    else { Text(signal.displayName) }
                                }
                            }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Output \(index + 1)").font(.body.weight(.medium))
                                    if index >= playback.outputChannelCount {
                                        Text("Disconnected").font(.caption).foregroundStyle(.secondary)
                                    } else if let name = channelName(index) {
                                        Text(name).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Text(current.displayName)
                                Image(systemName: "chevron.up.chevron.down").font(.caption)
                            }
                        }
                        .accessibilityLabel("Output \(index + 1)")
                        .accessibilityValue(current.displayName)
                        .accessibilityIdentifier("output-\(index + 1)")
                        .disabled(index >= playback.outputChannelCount)
                    }
                } header: { Text("Channel assignments") } footer: {
                    Text("Each physical output carries one signal. A recorded timecode stripe stays out of the music.")
                }
                Section("Levels") {
                    gainControl("Track audio", gain: $routing.musicGain)
                    gainControl("LTC", gain: $routing.ltcGain)
                }
                Section {
                    if !routing.generatorEnabled && routing.sourceStripe == .none {
                        Text("LTC outputs are silent with Generator OFF and No Timecode selected.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        LabeledContent("LTC source", value: routing.generatorEnabled ? "Generator" : routing.sourceStripe.displayName)
                        if routing.channels.contains(.ltc) && !playback.canOutputLTC {
                            Label("LTC requires a wired output with iOS Mono Audio turned off.", systemImage: "cable.connector")
                                .font(.footnote).foregroundStyle(.orange)
                        }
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
            }
            .onChange(of: playback.outputChannelCount, initial: true) { _, count in
                routing.includeConnectedOutputs(count)
            }
        }
        .protectHandoffDraft()
    }

    private func channelName(_ index: Int) -> String? {
        if playback.outputChannelNames.indices.contains(index),
           !playback.outputChannelNames[index].isEmpty { return playback.outputChannelNames[index] }
        guard playback.outputChannelCount == 2 else { return nil }
        return index == 0 ? "Left" : "Right"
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

    private func applyPreset(_ signals: [OutputSignal]) {
        routing.channels = signals
        routing.includeConnectedOutputs(playback.outputChannelCount)
    }

    private func save() {
        do {
            try routing.validated(channelCount: routing.channels.count)
            var updated = original
            updated.audioRouting = routing
            onSave(updated)
            dismiss()
        } catch {
            DebugLog.shared.record("validation", "output_settings_rejected", details: diagnosticErrorFields(error))
            validationError = error.localizedDescription
        }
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
