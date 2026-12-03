import SwiftUI
import AVKit

struct TrackWorkspace: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    let track: ShowTrack
    let browseTracks: () -> Void
    let importMedia: () -> Void
    let exportCues: () -> Void
    let openSettings: () -> Void
    @State private var editingCue: Cue?
    @State private var showsTrackSettings = false
    @State private var showsAudioOutputs = false
    @State private var filter: CueKind?
    @State private var waveform: [Float] = []
    @State private var waveformIsLoading = false
    @State private var waveformError: String?
    @State private var zoom: Double = 1
    @State private var lastMarked: String?
    @State private var division: CGRect?
    @State private var partiallyOpen: Bool?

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
        Group {
            if #available(iOS 27.1, *) {
                workspace
                    .onGeometryChange(for: CGRect?.self) { proxy in
                        proxy.reservedRegions(kind: .division).first(where: \.isActive)?.frame
                    } action: { division = $0 }
                    .onHingeChange { _, context in
                        // A fold can change without resizing the window. Switch
                        // interaction modes once per pose, never once per degree.
                        let bent = context.hinge.map { $0.status == .partiallyOpen }
                        if bent != partiallyOpen { partiallyOpen = bent }
                    }
            } else {
                workspace
            }
        }
        .sheet(item: $editingCue) { cue in
            CueEditorSheet(track: track, cue: cue) { updated in store.updateCue(updated) }
                .onAppear { DebugLog.shared.record("navigation", "cue_editor.open") }
        }
        .sheet(isPresented: $showsTrackSettings) {
            TrackSettingsSheet(track: track) { updated in store.updateTrack(updated) }
                .onAppear { DebugLog.shared.record("navigation", "track_settings.open") }
        }
        .sheet(isPresented: $showsAudioOutputs) {
            AudioOutputSheet(track: track) { store.updateTrack($0) }
                .environmentObject(playback)
                .onAppear { DebugLog.shared.record("navigation", "audio_outputs.open") }
        }
        .task(id: WaveformSource(filename: track.mediaFilename, stripe: track.audioRouting.sourceStripe)) {
            await analyzeWaveform()
        }
        .onChange(of: track.id) { _, _ in
            lastMarked = nil
            filter = nil
            zoom = 1
        }
        .onChange(of: filter) { _, kind in
            DebugLog.shared.record("cues", "filter", details: ["department": kind?.rawValue ?? "all"])
        }
        .onChange(of: zoom) { _, value in
            DebugLog.shared.record("timeline", "zoom", details: ["factor": String(Int(value))])
        }
        .sensoryFeedback(.selection, trigger: track.cues.count)
    }

    private var workspace: some View {
        GeometryReader { proxy in
            let layout = WorkspaceLayout(size: proxy.size, regularWidth: horizontalSizeClass == .regular && !typeSize.isAccessibilitySize,
                                         division: partiallyOpen == false ? nil : division)
            Group {
                switch layout {
                case .studio:
                    studio(size: proxy.size)
                case .book(let firstWidth, let gap):
                    HStack(spacing: gap) {
                        foldMonitor.frame(width: firstWidth)
                        foldControls
                    }
                case .tabletop(let firstHeight, let gap):
                    VStack(spacing: gap) {
                        foldMonitor.frame(height: firstHeight)
                        foldControls
                    }
                case .compact:
                    compactWorkspace(height: proxy.size.height)
                }
            }
            .onChange(of: layout.diagnosticName, initial: true) { _, name in
                DebugLog.shared.record("workspace", "layout", details: [
                    "mode": name, "widthPoints": String(Int(proxy.size.width)),
                    "heightPoints": String(Int(proxy.size.height))
                ])
            }
        }
    }

    private var titleBar: some View {
        HStack(spacing: 10) {
            Button(action: browseTracks) {
                HStack(spacing: 10) {
                    Image("CueMark")
                        .resizable().scaledToFit().frame(width: 41, height: 41)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(store.project.name).font(.caption.weight(.medium))
                            .foregroundStyle(CueTheme.muted).lineLimit(1)
                        HStack(spacing: 5) {
                            Text(track.name).font(.headline).lineLimit(2).foregroundStyle(.white)
                            Image(systemName: "chevron.down").font(.caption2.bold())
                                .foregroundStyle(CueTheme.muted)
                        }
                    }
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Project tracks")
            .accessibilityValue(track.name)
            Spacer(minLength: 0)
            Menu {
                Button("Project tracks", systemImage: "music.note.list", action: browseTracks)
                Button("Import media", systemImage: "plus", action: importMedia)
                    .disabled(store.isImporting || store.needsRecovery)
                Button("Export cue sheet", systemImage: "square.and.arrow.up", action: exportCues)
                Button("Settings", systemImage: "gearshape", action: openSettings)
            } label: {
                Image(systemName: "ellipsis").font(.headline)
                    .frame(width: 44, height: 44)
                    .background(.white.opacity(0.07), in: Circle())
            }
            .foregroundStyle(.white)
            .accessibilityLabel("Project actions")
        }
    }

    private var signalControls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                generatorSwitch
                outputButton
                settingsButton
            }
            VStack(alignment: .leading, spacing: 0) {
                generatorSwitch
                HStack(spacing: 8) { outputButton; settingsButton }
            }
        }
        .font(.caption.weight(.semibold))
        .buttonStyle(.plain)
    }

    private var generatorSwitch: some View {
        Toggle(isOn: Binding(
            get: { track.audioRouting.generatorEnabled },
            set: { enabled in
                playback.pause()
                var updated = track
                updated.audioRouting.generatorEnabled = enabled
                store.updateTrack(updated)
            }
        )) {
            Text(track.audioRouting.generatorEnabled ? "Generator ON" : "Generator OFF")
        }
        .toggleStyle(.switch)
        .tint(CueTheme.accent)
        .fixedSize(horizontal: true, vertical: false)
        .frame(minHeight: 44)
        .accessibilityLabel("Generator")
        .accessibilityIdentifier("generatorSwitch")
        .disabled(store.needsRecovery)
    }

    private var outputButton: some View {
        Button {
            playback.pause()
            showsAudioOutputs = true
        } label: {
            Label("Outputs", systemImage: "cable.connector")
                .foregroundStyle(CueTheme.trace).padding(.horizontal, 3).frame(minHeight: 44)
        }
        .accessibilityLabel("Audio outputs")
    }

    private var settingsButton: some View {
        Button {
            playback.pause()
            showsTrackSettings = true
        } label: {
            Label("Track & TC", systemImage: "slider.horizontal.3")
                .foregroundStyle(.white).padding(.horizontal, 3).frame(minHeight: 44)
        }
    }

    private func compactWorkspace(height: CGFloat) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    titleBar
                    signalControls
                    monitor(wide: false, waveformHeight: height < 500 ? 76 : 105)
                    markPanel
                    cuePanel
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
            }
            transportBar
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("compactWorkspace")
    }

    private func studio(size: CGSize) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 16) {
                titleBar
                signalControls.fixedSize(horizontal: true, vertical: false)
            }
            ViewThatFits(in: .vertical) {
                VStack(spacing: 12) {
                    monitor(wide: true, waveformHeight: min(156, max(92, size.height * 0.15)))
                        .fixedSize(horizontal: false, vertical: true)
                    studioLower(width: size.width)
                        .frame(minHeight: 155)
                }
                ScrollView {
                    VStack(spacing: 12) {
                        monitor(wide: true, waveformHeight: 92)
                        transportBar
                        markPanel
                        cuePanel
                    }
                }
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("studioWorkspace")
    }

    private func studioLower(width: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ScrollView {
                VStack(spacing: 12) {
                    transportBar
                    markPanel
                }
            }
            .frame(width: min(380, width * 0.40))
            ScrollView { cuePanel }
        }
    }

    private var foldMonitor: some View {
        GeometryReader { pane in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    titleBar
                    monitor(wide: pane.size.width > 530, waveformHeight: min(165, max(80, pane.size.height * 0.25)))
                }
                .padding(12)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("foldMonitor")
    }

    private var foldControls: some View {
        GeometryReader { pane in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    transportBar
                    signalControls
                    if pane.size.width >= 580 && !typeSize.isAccessibilitySize {
                        HStack(alignment: .top, spacing: 12) {
                            markPanel.frame(width: pane.size.width * 0.37)
                            cuePanel
                        }
                    } else {
                        markPanel
                        cuePanel
                    }
                }
                .padding(12)
            }
        }
        .background(CueTheme.panel.opacity(0.48))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("foldControls")
    }

    private func monitor(wide: Bool, waveformHeight: CGFloat) -> some View {
        Panel {
            VStack(alignment: .leading, spacing: 9) {
                if wide && !typeSize.isAccessibilitySize {
                    HStack(alignment: .center, spacing: 17) {
                        VStack(alignment: .leading, spacing: 14) {
                            timeDisplay
                            upcomingCue
                        }
                        .frame(idealWidth: 248, maxWidth: 290, alignment: .leading)
                        Divider()
                        timeline(height: waveformHeight)
                            .frame(minWidth: 200, maxWidth: .infinity)
                    }
                } else {
                    timeDisplay
                    timeline(height: waveformHeight)
                    Divider()
                    upcomingCue
                }
                if track.isVideo {
                    ReferenceVideoView(player: playback.player)
                        .frame(maxHeight: wide ? 160 : 205)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("Reference video")
                }
            }
        }
    }

    private var timeDisplay: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                Image(systemName: "timer").foregroundStyle(CueTheme.accent)
                Text("TIMECODE").tracking(1.2)
                Spacer(minLength: 3)
                Text(track.rate.displayName).monospacedDigit().lineLimit(1)
            }
            .font(.caption2.weight(.semibold)).foregroundStyle(CueTheme.muted)
            let value = Timecode.format(track.timecodeStartFrames + playback.positionFrame, rate: track.rate)
            Text(value)
                .font(.system(size: 46, weight: .semibold, design: .rounded))
                .monospacedDigit().foregroundStyle(CueTheme.accent)
                .lineLimit(1).minimumScaleFactor(0.44).allowsTightening(true)
                .accessibilityLabel("Timecode").accessibilityValue(value)
        }
    }

    private func timeline(height: CGFloat) -> some View {
        VStack(spacing: 3) {
            HStack(spacing: 4) {
                Text("Waveform").font(.caption.weight(.semibold)).foregroundStyle(CueTheme.muted)
                Spacer()
                Button { zoom = max(1, zoom / 2) } label: {
                    Image(systemName: "minus.magnifyingglass").frame(width: 34, height: 36)
                }
                .accessibilityLabel("Zoom out").disabled(zoom <= 1)
                Text("\(Int(zoom))×").font(.caption2.monospacedDigit()).foregroundStyle(CueTheme.muted)
                Button { zoom = min(16, zoom * 2) } label: {
                    Image(systemName: "plus.magnifyingglass").frame(width: 34, height: 36)
                }
                .accessibilityLabel("Zoom in").disabled(zoom >= 16)
            }
            .buttonStyle(.plain).foregroundStyle(CueTheme.trace)
            WaveformView(samples: waveform, durationFrames: track.durationFrames,
                         preRollFrames: track.effectivePreRollFrames, positionFrame: playback.positionFrame,
                         cues: track.sortedCues.filter { $0.frame >= track.firstPlayableFrame },
                         rate: track.rate, zoom: zoom, isLoading: waveformIsLoading, message: waveformError,
                         seek: playback.seek(to:))
                .frame(height: height)
            Slider(value: Binding(
                get: { Double(min(track.durationFrames, max(track.firstPlayableFrame, playback.positionFrame))) },
                set: { playback.scrub(to: Int64($0)) }
            ), in: Double(track.firstPlayableFrame)...Double(max(1, track.durationFrames)), step: 1,
                   onEditingChanged: { editing in if !editing { playback.finishScrub() } })
            .tint(CueTheme.trace)
            .accessibilityLabel("Track position")
            .accessibilityValue(Timecode.formatPosition(playback.positionFrame, rate: track.rate))
        }
    }

    private var transportBar: some View {
        VStack(spacing: 4) {
            HStack(spacing: 0) {
                Button { playback.stop() } label: {
                    Image(systemName: "backward.end.fill").frame(width: 44, height: 46)
                }
                .accessibilityLabel("Return to start")
                Spacer(minLength: 0)
                Button { playback.step(frames: -1) } label: {
                    Image(systemName: "backward.frame.fill").frame(width: 44, height: 46)
                }
                .accessibilityLabel("Previous frame")
                Button { playback.toggle() } label: {
                    Image(systemName: playback.isPlaying ? "pause.fill" :
                          (playback.isPrepared ? "play.fill" : "arrow.triangle.2.circlepath"))
                        .font(.title3.bold()).frame(minWidth: 60, minHeight: 44)
                        .foregroundStyle(CueTheme.background)
                        .background(CueTheme.accent, in: Capsule())
                }
                .accessibilityLabel(playback.isPlaying ? "Pause" : (playback.isPrepared ? "Play" : "Prepare audio"))
                Button { playback.step(frames: 1) } label: {
                    Image(systemName: "forward.frame.fill").frame(width: 44, height: 46)
                }
                .accessibilityLabel("Next frame")
                Spacer(minLength: 0)
                Circle().fill(playback.isPlaying ? CueTheme.trace : CueTheme.muted.opacity(0.6))
                    .frame(width: 6, height: 6).padding(.trailing, 4)
                Text(playback.isPlaying ? "Play" : (playback.isPreparing ? "Prep" : (playback.isPrepared ? "Hold" : "Idle")))
                    .font(.caption2.bold()).foregroundStyle(CueTheme.muted)
            }
            .buttonStyle(.plain).disabled(playback.isPreparing)
            if playback.isPreparing {
                ProgressView(value: playback.preparationProgress)
                    .accessibilityLabel("Preparing routed audio")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(CueTheme.panel, in: RoundedRectangle(cornerRadius: 17))
        .overlay { RoundedRectangle(cornerRadius: 17).strokeBorder(CueTheme.line) }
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
                    Text("−" + Timecode.formatPosition(next.frame - playback.positionFrame, rate: track.rate))
                        .font(.caption.monospacedDigit().weight(.semibold)).foregroundStyle(next.kind.color).lineLimit(1).minimumScaleFactor(0.65)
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
                SectionHeading(title: "Mark a cue")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 9)], spacing: 9) {
                    ForEach(CueKind.allCases) { kind in
                        Button { mark(kind) } label: {
                            VStack(spacing: 8) {
                                Image(systemName: kind.symbolName).font(.title3)
                                Text(kind.displayName).font(.caption.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity, minHeight: 52)
                            .foregroundStyle(kind.color)
                            .background(kind.color.opacity(0.10), in: RoundedRectangle(cornerRadius: 13))
                            .overlay(RoundedRectangle(cornerRadius: 13).stroke(kind.color.opacity(0.2), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Mark \(kind.displayName) cue")
                        .disabled(store.needsRecovery)
                    }
                }
                if let lastMarked {
                    Text(lastMarked)
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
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

    private func analyzeWaveform() async {
        let context = ["trackID": track.id.uuidString, "stripe": track.audioRouting.sourceStripe.rawValue]
        waveform = []
        waveformError = nil
        waveformIsLoading = false
        guard let url = store.mediaURL(for: track) else {
            waveformError = "Media unavailable"
            DebugLog.shared.record("waveform", "mediaMissing", details: context)
            return
        }
        waveformIsLoading = true
        DebugLog.shared.record("waveform", "analyzing", details: context)
        do {
            let result = try await WaveformAnalyzer.samples(url: url, bins: 1000, stripe: track.audioRouting.sourceStripe)
            try Task.checkCancellation()
            waveform = result
            waveformIsLoading = false
            DebugLog.shared.record("waveform", "analyzed", details: context.merging(["bins": String(result.count)]) { _, new in new })
        } catch is CancellationError {
            DebugLog.shared.record("waveform", "cancelled", details: context)
            return
        } catch {
            guard !Task.isCancelled else { return }
            waveformError = "Waveform unavailable; playback may still work."
            waveformIsLoading = false
            let error = error as NSError
            DebugLog.shared.record("waveform", "failed", details: context.merging([
                "domain": error.domain, "code": String(error.code)
            ]) { _, new in new })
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

