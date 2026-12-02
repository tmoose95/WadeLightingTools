import SwiftUI
import AVKit

struct TrackWorkspace: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var playback: PlaybackController
    let track: ShowTrack
    @State private var editingCue: Cue?
    @State private var showsTrackSettings = false
    @State private var showsAudioOutputs = false
    @State private var filter: CueKind?
    @State private var waveform: [Float] = []
    @State private var waveformIsLoading = false
    @State private var waveformError: String?
    @State private var zoom: Double = 1
    @State private var lastMarked: String?

    private var visibleCues: [Cue] {
        track.sortedCues.filter { filter == nil || $0.kind == filter }
    }
    private var nextCue: Cue? {
        track.sortedCues.first { $0.frame > playback.positionFrame }
    }
    private var currentCue: Cue? {
        track.sortedCues.last { $0.frame >= track.firstPlayableFrame && $0.frame <= playback.positionFrame }
    }

    private struct WaveformSource: Equatable {
        let filename: String?
        let stripe: StripedChannel
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 16) {
                    workspaceHeader
                    if geometry.size.width >= 680 {
                        HStack(alignment: .top, spacing: 16) {
                            VStack(spacing: 16) {
                                playbackPanel
                                markPanel
                            }
                            .frame(maxWidth: .infinity)
                            cuePanel.frame(width: min(480, geometry.size.width * 0.36))
                        }
                    } else {
                        playbackPanel
                        markPanel
                        cuePanel
                    }
                }
                .padding(16)
                .frame(maxWidth: 1600)
                .frame(maxWidth: .infinity)
            }
            .background(CueTheme.background)
        }
        .sheet(item: $editingCue) { cue in
            CueEditorSheet(track: track, cue: cue) { updated in store.updateCue(updated) }
        }
        .sheet(isPresented: $showsTrackSettings) {
            TrackSettingsSheet(track: track) { updated in store.updateTrack(updated) }
        }
        .sheet(isPresented: $showsAudioOutputs) {
            AudioOutputSheet(track: track) { store.updateTrack($0) }
                .environmentObject(playback)
        }
        .task(id: WaveformSource(filename: track.mediaFilename, stripe: track.audioRouting.sourceStripe)) {
            await analyzeWaveform()
        }
        .onChange(of: track.id) { _, _ in
            lastMarked = nil
            filter = nil
            zoom = 1
        }
        .sensoryFeedback(.selection, trigger: track.cues.count)
    }

    private var workspaceHeader: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                clockSource
                Spacer()
                workspaceActions
            }
            VStack(alignment: .leading, spacing: 12) {
                clockSource
                workspaceActions
            }
        }
    }

    private var clockSource: some View {
        HStack(spacing: 7) {
            Circle().fill(playback.isPlaying ? .green : CueTheme.muted).frame(width: 6, height: 6)
            Text(playback.isPreparing ? "PREPARING AUDIO" : "PROGRAMMING").font(.caption2.weight(.bold))
            Text("· \(track.rate.displayName)").font(.caption2)
        }
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }

    private var workspaceActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                generatorButton
                configurationActions
            }
            VStack(alignment: .leading, spacing: 10) {
                generatorButton
                configurationActions
            }
        }
        .font(.caption.weight(.semibold))
        .buttonStyle(.bordered)
    }

    private var generatorButton: some View {
        Button(action: toggleGenerator) {
            Label(track.audioRouting.generatorEnabled ? "Generator On" : "Generator Off",
                  systemImage: "power")
        }
        .tint(track.audioRouting.generatorEnabled ? CueTheme.accent : CueTheme.muted)
        .accessibilityLabel("Timecode generator")
        .accessibilityValue(track.audioRouting.generatorEnabled ? "On" : "Off")
        .disabled(store.needsRecovery)
    }

    private var configurationActions: some View {
        HStack(spacing: 10) {
            Button("Audio", systemImage: "speaker.wave.2") {
                playback.pause()
                showsAudioOutputs = true
            }
            .accessibilityLabel("Audio outputs")
            Button("Track & TC", systemImage: "slider.horizontal.3") {
                playback.pause()
                showsTrackSettings = true
            }
        }
    }

    private var playbackPanel: some View {
        Panel {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("TIMECODE").font(.caption2.weight(.bold)).foregroundStyle(CueTheme.muted)
                        Text(Timecode.format(track.timecodeStartFrames + playback.positionFrame, rate: track.rate))
                            .font(.system(size: 36, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(CueTheme.accent)
                            .lineLimit(1).minimumScaleFactor(0.55)
                            .accessibilityLabel("Timecode")
                            .accessibilityValue(Timecode.format(track.timecodeStartFrames + playback.positionFrame, rate: track.rate))
                    }
                    Spacer(minLength: 6)
                    VStack(alignment: .trailing, spacing: 4) {
                        Text("POSITION").font(.caption2.weight(.bold)).foregroundStyle(CueTheme.muted)
                        Text(Timecode.formatPosition(playback.positionFrame, rate: track.rate))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                if track.isVideo {
                    ReferenceVideoView(player: playback.player)
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .accessibilityLabel("Reference video")
                }
                VStack(spacing: 10) {
                    HStack {
                        Text("WAVEFORM").font(.caption2.weight(.bold)).foregroundStyle(CueTheme.muted)
                        Spacer()
                        Button("Zoom out", systemImage: "minus.magnifyingglass") { zoom = max(1, zoom / 2) }
                            .labelStyle(.iconOnly).disabled(zoom <= 1)
                        Text("\(Int(zoom))×").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Button("Zoom in", systemImage: "plus.magnifyingglass") { zoom = min(16, zoom * 2) }
                            .labelStyle(.iconOnly).disabled(zoom >= 16)
                    }
                    WaveformView(
                        samples: waveform,
                        durationFrames: track.durationFrames,
                        preRollFrames: track.effectivePreRollFrames,
                        positionFrame: playback.positionFrame,
                        cues: track.sortedCues.filter { $0.frame >= track.firstPlayableFrame },
                        rate: track.rate,
                        zoom: zoom,
                        isLoading: waveformIsLoading,
                        message: waveformError
                    ) { frame in playback.seek(to: frame) }
                    .frame(height: 142)
                    Slider(
                        value: Binding(get: {
                            Double(min(track.durationFrames, max(track.firstPlayableFrame, playback.positionFrame)))
                        }, set: { playback.seek(to: Int64($0)) }),
                        in: Double(track.firstPlayableFrame)...Double(max(1, track.durationFrames)),
                        step: 1
                    )
                    .accessibilityLabel("Track position")
                    .accessibilityValue(Timecode.formatPosition(playback.positionFrame, rate: track.rate))
                    HStack {
                        Text(Timecode.formatPosition(track.firstPlayableFrame, rate: track.rate))
                        Spacer()
                        Text(Timecode.formatPosition(track.durationFrames, rate: track.rate))
                    }
                    .font(.caption2.monospacedDigit()).foregroundStyle(CueTheme.muted)
                }
                HStack(spacing: 8) {
                    Button { playback.stop() } label: {
                        Image(systemName: "backward.end.fill").frame(width: 42, height: 42)
                    }
                    .accessibilityLabel("Return to start")
                    Spacer(minLength: 0)
                    Button { playback.step(frames: -1) } label: {
                        Image(systemName: "backward.frame.fill").frame(width: 42, height: 42)
                    }
                    .accessibilityLabel("Previous frame")
                    Button { playback.toggle() } label: {
                        Image(systemName: playback.isPlaying ? "pause.fill" :
                              (playback.isPrepared ? "play.fill" : "arrow.triangle.2.circlepath"))
                            .font(.title2).frame(width: 66, height: 54)
                            .foregroundStyle(CueTheme.background)
                            .background(CueTheme.accent, in: RoundedRectangle(cornerRadius: 17))
                    }
                    .accessibilityLabel(playback.isPlaying ? "Pause" : (playback.isPrepared ? "Play" : "Prepare audio"))
                    Button { playback.step(frames: 1) } label: {
                        Image(systemName: "forward.frame.fill").frame(width: 42, height: 42)
                    }
                    .accessibilityLabel("Next frame")
                    Spacer(minLength: 0)
                    Text(playback.isPlaying ? "PLAY" : (playback.isPrepared ? "PAUSED" : "PREPARE"))
                        .font(.caption2.weight(.bold)).foregroundStyle(CueTheme.muted)
                        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.plain)
                .disabled(playback.isPreparing)
                if playback.isPreparing {
                    ProgressView(value: playback.preparationProgress) {
                        Text("Preparing routed audio…").font(.caption)
                    }
                }
                Divider()
                upcomingCue
            }
        }
    }

    @ViewBuilder private var upcomingCue: some View {
        if let next = nextCue {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("UP NEXT · \(next.kind.displayName.uppercased())")
                        .font(.caption2.weight(.bold)).foregroundStyle(next.kind.color)
                    Text(next.label).font(.headline).lineLimit(2)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 4) {
                    Text("−" + Timecode.format(next.frame - playback.positionFrame, rate: track.rate))
                        .font(.system(.headline, design: .monospaced)).foregroundStyle(next.kind.color)
                    Text("cue \(next.number)").font(.caption).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
        } else {
            Label(track.cues.isEmpty ? "Mark your first cue below" : "No more cues in this track",
                  systemImage: "checkmark.circle")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private var markPanel: some View {
        Panel {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeading(title: "Mark a cue", subtitle: "At the playhead")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 88), spacing: 9)], spacing: 9) {
                    ForEach(CueKind.allCases) { kind in
                        Button { mark(kind) } label: {
                            VStack(spacing: 8) {
                                Image(systemName: kind.symbolName).font(.title3)
                                Text(kind.displayName).font(.caption.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity, minHeight: 66)
                            .foregroundStyle(kind.color)
                            .background(kind.color.opacity(0.10), in: RoundedRectangle(cornerRadius: 13))
                            .overlay(RoundedRectangle(cornerRadius: 13).stroke(kind.color.opacity(0.2), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Mark \(kind.displayName) cue")
                        .disabled(store.needsRecovery)
                    }
                }
                Text(lastMarked ?? "Tap while playing. Tap a cue in the list to edit its label, notes, or timing.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var cuePanel: some View {
        Panel {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    SectionHeading(title: "Cue list", subtitle: "\(visibleCues.count)")
                    Menu {
                        Button("All departments") { filter = nil }
                        ForEach(CueKind.allCases) { kind in
                            Button(kind.displayName, systemImage: kind.symbolName) { filter = kind }
                        }
                    } label: {
                        Image(systemName: filter == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    }
                    .accessibilityLabel("Filter departments")
                }
                if let filter {
                    HStack {
                        KindPill(kind: filter)
                        Spacer()
                        Button("Clear") { self.filter = nil }.font(.caption)
                    }
                }
                if visibleCues.isEmpty {
                    ContentUnavailableView("No cues yet", systemImage: "flag",
                                           description: Text("Use a department button to add a cue."))
                        .frame(maxWidth: .infinity)
                } else {
                    LazyVStack(spacing: 8) {
                        ForEach(visibleCues) { cue in
                            CueRow(cue: cue, track: track, isCurrent: currentCue?.id == cue.id) {
                                editingCue = cue
                            } seek: {
                                playback.seek(to: cue.frame)
                            }
                            .contextMenu {
                                Button("Go to cue", systemImage: "playhead") { playback.seek(to: cue.frame) }
                                    .disabled(cue.frame < track.firstPlayableFrame)
                                Button("Edit cue", systemImage: "pencil") { editingCue = cue }
                                Button("Delete cue", systemImage: "trash", role: .destructive) {
                                    store.deleteCue(cue.id)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func mark(_ kind: CueKind) {
        if let cue = store.addCue(kind: kind, frame: playback.currentFrame()) {
            lastMarked = "Marked \(kind.displayName) cue \(cue.number) at \(Timecode.format(track.timecodeStartFrames + cue.frame, rate: track.rate))."
        }
    }

    private func toggleGenerator() {
        playback.pause()
        var updated = track
        updated.audioRouting.generatorEnabled.toggle()
        store.updateTrack(updated)
    }

    private func analyzeWaveform() async {
        waveform = []
        waveformError = nil
        waveformIsLoading = false
        guard let url = store.mediaURL(for: track) else {
            waveformError = "Media unavailable"
            return
        }
        waveformIsLoading = true
        do {
            let result = try await WaveformAnalyzer.samples(url: url, bins: 1000, stripe: track.audioRouting.sourceStripe)
            try Task.checkCancellation()
            waveform = result
            waveformIsLoading = false
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            waveformError = "Waveform unavailable; playback may still work."
            waveformIsLoading = false
        }
    }
}

private struct CueRow: View {
    let cue: Cue
    let track: ShowTrack
    let isCurrent: Bool
    let edit: () -> Void
    let seek: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            RoundedRectangle(cornerRadius: 2).fill(cue.kind.color).frame(width: 3)
            Button(action: edit) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(cue.number).font(.caption.weight(.bold)).foregroundStyle(cue.kind.color)
                        Text(cue.kind.displayName.uppercased()).font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        if isCurrent { Image(systemName: "speaker.wave.2.fill").font(.caption2).foregroundStyle(CueTheme.accent) }
                    }
                    Text(cue.label).font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary).multilineTextAlignment(.leading)
                    Text(Timecode.format(track.timecodeStartFrames + cue.frame, rate: track.rate))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    if !cue.note.isEmpty {
                        Text(cue.note).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(2).multilineTextAlignment(.leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Edit cue \(cue.number), \(cue.label)")
            Button(action: seek) {
                Image(systemName: "arrow.right.to.line")
                    .font(.caption).frame(width: 44, height: 44)
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .accessibilityLabel("Seek to cue \(cue.number)")
            .disabled(cue.frame < track.firstPlayableFrame)
        }
        .padding(10)
        .background(isCurrent ? CueTheme.accent.opacity(0.08) : Color.white.opacity(0.025),
                    in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12)
            .stroke(isCurrent ? CueTheme.accent.opacity(0.35) : .clear, lineWidth: 1))
    }
}

