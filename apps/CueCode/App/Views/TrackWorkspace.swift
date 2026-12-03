import SwiftUI
import AVKit

struct TrackWorkspace: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var handoff: ProjectHandoffSync
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.layoutDirection) private var direction
    @ScaledMetric(relativeTo: .caption) private var railClockHeight: CGFloat = 44
    let track: ShowTrack
    let windowInsets: UIEdgeInsets
    let browseProjects: () -> Void
    let browseTracks: () -> Void
    let importMedia: () -> Void
    let linkMedia: () -> Void
    let exportGrandMA3: () -> Void
    let exportCuePoints: (UUID?) -> Void
    let exportFolder: () -> Void
    let openSettings: () -> Void
    @State private var editingCue: Cue?
    @State private var cueToRename: CueLabelRename?
    @State private var showsTrackSettings = false
    @State private var showsAudioOutputs = false
    @State private var filterID: String?
    private var filter: CueTag? { store.project.availableTags.first { $0.id == filterID } }
    @State private var cueToDelete: Cue?
    @State private var openSwipeCue: UUID?
    @State private var showsNewTag = false
    @State private var showsTagLibrary = false
    @State private var editingTag: CueTag?
    @State private var newTagCueID: UUID?
    @State private var waveform: WaveformEnvelope = .empty
    @State private var waveformMedia: WaveformMediaSource?
    @State private var waveformIsLoading = false
    @State private var waveformError: String?
    @State private var zoom: Double = 1
    @State private var lastMarked: String?
    private struct WorkspaceRegions: Equatable {
        var division: CGRect?
        var occlusions: [CGRect] = []
    }

    @State private var regions = WorkspaceRegions()
    @State private var statusFrame: CGRect?
    @State private var hinge: WorkspaceHingePose?
    @State private var orientation: UIInterfaceOrientation = .unknown
    @State private var showsTransportDetails = false

    private var visibleCues: [Cue] {
        track.sortedCues.filter { filter == nil || $0.tagID == filter?.id }
    }
    private var nextCue: Cue? {
        track.sortedCues.first { $0.frame > playback.positionFrame }
    }
    private var currentCue: Cue? {
        track.sortedCues.last { $0.frame >= track.firstPlayableFrame && $0.frame <= playback.positionFrame }
    }

    private struct WaveformSource: Equatable {
        let projectID: UUID?
        let filename: String?
        let awaitingMedia: Bool
        let stripe: StripedChannel
        let isolatesAllMusic: Bool
    }

    var body: some View {
        Group {
            if #available(iOS 27.1, *) {
                workspace
                    .onHingeChange { _, context in
                        // A fold can change without resizing the window. Switch
                        // interaction modes once per pose, never once per degree.
                        let pose = context.hinge.flatMap { hinge -> WorkspaceHingePose? in
                            if hinge.status == .fullyOpen { return .fullyOpen }
                            if hinge.status == .partiallyOpen { return .partiallyOpen }
                            if hinge.status == .closed { return .closed }
                            return nil
                        }
                        if pose != hinge { hinge = pose }
                    }
            } else {
                workspace
            }
        }
        .background { WorkspaceOrientationReader(orientation: $orientation, statusFrame: $statusFrame).allowsHitTesting(false).accessibilityHidden(true) }
        .sheet(item: $editingCue) { cue in
            CueEditorSheet(track: track, cue: cue, tags: store.project.availableTags) { updated in store.updateCue(updated) }
                .onAppear { DebugLog.shared.record("navigation", "cue_editor.open") }
        }
        .sheet(item: $cueToRename) { target in
            CueRenameSheet(target: target)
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
        .sheet(isPresented: $showsNewTag) {
            NavigationStack {
                TagEditorForm(tag: nil) { tag in
                    if let id = newTagCueID, let cue = track.cues.first(where: { $0.id == id }) {
                        retag(cue, as: tag)
                    }
                }
            }
        }
        .sheet(isPresented: $showsTagLibrary) { TagLibraryView() }
        .sheet(item: $editingTag) { tag in
            NavigationStack { TagEditorForm(tag: tag) }
        }
        .alert("Delete cue?", isPresented: Binding(
            get: { cueToDelete != nil }, set: { if !$0 { cueToDelete = nil } }
        ), presenting: cueToDelete) { cue in
            Button("Delete Cue", role: .destructive) { store.deleteCue(cue.id) }
            Button("Cancel", role: .cancel) {}
        } message: { cue in
            Text("Remove cue \(cue.number), “\(cue.label)”, from this track?")
        }
        .task(id: WaveformSource(projectID: store.activeProjectID, filename: track.mediaFilename,
                                 awaitingMedia: playback.isAwaitingDownload, stripe: track.audioRouting.sourceStripe,
                                 isolatesAllMusic: track.audioRouting.isolatesAllMusic)) {
            await analyzeWaveform()
        }
        .onChange(of: track.id) { _, _ in
            lastMarked = nil
            filterID = nil
            openSwipeCue = nil
            cueToRename = nil
            zoom = 1
        }
        .onChange(of: filterID) { _, tagID in
            DebugLog.shared.record("cues", "filter", details: ["tagID": tagID ?? "all"])
        }
        .onChange(of: zoom) { _, value in
            DebugLog.shared.record("timeline", "zoom", details: ["factor": String(Int(value))])
        }
        .sensoryFeedback(.selection, trigger: track.cues.count)
    }

    private var workspace: some View {
        GeometryReader { proxy in
            let placement = WorkspaceTransportPlacement(hinge: hinge, orientation: orientation,
                                                        isPhone: UIDevice.current.userInterfaceIdiom == .phone)
            Group {
                if placement == .bottom {
                    WorkspaceTransportDock(placement: .bottom) {
                        GeometryReader { content in
                            contentPane(size: content.size, division: nil)
                        }
                    } transport: {
                        bottomTransport
                    }
                } else {
                    sideWorkspace(safeSize: proxy.size)
                }
            }
            .onChange(of: placement, initial: true) { _, edge in
                DebugLog.shared.record("workspace", "transport", details: ["placement": edge.rawValue])
            }
        }
    }

    private func sideWorkspace(safeSize: CGSize) -> some View {
        // MainView has already respected the physical left inset or inserted the iPad sidebar.
        // Expand only this workspace into its right gutter and above/below its safe content.
        let insets = UIEdgeInsets(top: windowInsets.top, left: 0, bottom: windowInsets.bottom, right: windowInsets.right)
        let full = CGSize(width: safeSize.width + insets.right, height: safeSize.height + insets.top + insets.bottom)
        let fold = hinge == .partiallyOpen || hinge == nil ? regions.division : nil
        let geometry = WorkspaceRailGeometry(size: full, safeInsets: insets, division: fold, occlusions: regions.occlusions,
                                             statusFrame: statusFrame?.offsetBy(dx: 0, dy: insets.top),
                                             hasSideStatusColumn: hinge != nil)
        return WorkspaceSideDock(geometry: geometry) {
            contentPane(size: geometry.contentFrame.size, division: geometry.contentDivision)
        } transport: {
            rightTransport(height: geometry.controlsFrame.height, width: geometry.controlsFrame.width,
                           division: geometry.controlsDivision)
        }
        .frame(width: full.width, height: full.height)
        .background {
            if #available(iOS 27.1, *) {
                Color.clear.onGeometryChange(for: WorkspaceRegions.self) { proxy in
                    WorkspaceRegions(division: proxy.reservedRegions(kind: .division, layoutDirectionBehavior: .fixed)
                        .first(where: \.isActive)?.frame,
                                     occlusions: proxy.reservedRegions(kind: .occlusion, layoutDirectionBehavior: .fixed)
                        .filter(\.isActive).map(\.frame))
                } action: { regions = $0 }
            }
        }
        .offset(y: -insets.top)
        .frame(width: safeSize.width, height: safeSize.height, alignment: direction == .rightToLeft ? .topTrailing : .topLeading)
    }

    private func contentPane(size: CGSize, division: CGRect?) -> some View {
        let layout = WorkspaceLayout(size: size, regularWidth: horizontalSizeClass == .regular && !typeSize.isAccessibilitySize,
                                     division: division, isPad: UIDevice.current.userInterfaceIdiom == .pad)
        return workspaceContent(layout, size: size)
            .onChange(of: layout.diagnosticName, initial: true) { _, name in
                DebugLog.shared.record("workspace", "layout", details: [
                    "mode": name, "widthPoints": String(Int(size.width)), "heightPoints": String(Int(size.height))
                ])
            }
    }

    @ViewBuilder private func workspaceContent(_ layout: WorkspaceLayout, size: CGSize) -> some View {
        switch layout {
        case .studio:
            studio(size: size)
        case .tablet:
            tablet(size: size)
        case .book(let firstWidth, let gap):
            HStack(spacing: gap) {
                foldMonitor.environment(\.layoutDirection, direction).frame(width: firstWidth)
                foldControls.environment(\.layoutDirection, direction)
            }
            .environment(\.layoutDirection, .leftToRight)
        case .tabletop(let firstHeight, let gap):
            VStack(spacing: gap) {
                foldMonitor.frame(height: firstHeight)
                foldControls
            }
        case .compact:
            compactWorkspace(height: size.height)
        }
    }

    private var titleBar: some View {
        HStack(spacing: 10) {
            Button(action: browseProjects) {
                VStack(spacing: 3) {
                    Image(systemName: "folder").font(.body)
                    Text("Projects").font(.caption2.weight(.medium))
                }
                .frame(minWidth: 48, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(CueTheme.accent)
            .accessibilityIdentifier("browseProjectsFromWorkspace")
            .disabled(store.isImporting)
            Button(action: browseTracks) {
                HStack(spacing: 10) {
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
            ProjectExportMenu(selectedTrackID: track.id, hasTracks: !store.project.tracks.isEmpty, exportGrandMA3: exportGrandMA3,
                              exportCuePointsCSV: exportCuePoints, exportFolder: exportFolder)
                .foregroundStyle(CueTheme.accent)
            Menu {
                Button("Project tracks", systemImage: "music.note.list", action: browseTracks)
                Button("Import media", systemImage: "plus", action: importMedia)
                    .disabled(store.isImporting || store.needsRecovery)
                if track.cuePointsCSV != nil {
                    Button(track.mediaFilename == nil ? "Link Media…" : "Relink Media…", systemImage: "link", action: linkMedia)
                        .disabled(store.isImporting)
                }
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
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                titleBar
                signalControls
                waveformPanel(height: height < 500 ? 85 : 128)
                readoutPanel()
                markPanel
                cuePanel
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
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
            waveformPanel(height: min(170, max(94, size.height * 0.20)))
            HStack(alignment: .top, spacing: 12) {
                ScrollView {
                    VStack(spacing: 12) {
                        readoutPanel()
                        markPanel
                    }
                }
                .frame(width: min(380, size.width * 0.40))
                ScrollView { cuePanel }
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("studioWorkspace")
    }

    private func tablet(size: CGSize) -> some View {
        let cueWidth = min(400, max(245, size.width * 0.31))
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                titleBar
                signalControls.fixedSize(horizontal: true, vertical: false)
            }
            waveformPanel(height: min(218, max(112, size.height * 0.21)))
            HStack(alignment: .top, spacing: 16) {
                ScrollView {
                    VStack(spacing: 14) {
                        readoutPanel(wide: size.width - cueWidth - 48 >= 570)
                        markPanel
                    }
                }
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("tabletTimeline")
                ScrollView { cuePanel }
                    .frame(width: cueWidth)
                    .accessibilityIdentifier("tabletCueList")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tabletWorkspace")
    }

    private var foldMonitor: some View {
        GeometryReader { pane in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    titleBar
                    waveformPanel(height: min(176, max(86, pane.size.height * 0.25)))
                    readoutPanel(wide: pane.size.width >= 570)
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

    private func waveformPanel(height: CGFloat) -> some View {
        Panel(inset: 10) {
            timeline(height: height)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("waveformViewer")
    }

    private func readoutPanel(wide: Bool = false) -> some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                if wide && !typeSize.isAccessibilitySize {
                    HStack(alignment: .center, spacing: 14) {
                        timeDisplay.frame(maxWidth: .infinity, alignment: .leading)
                        Divider().frame(height: 52)
                        upcomingCue.frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    timeDisplay
                    Divider()
                    upcomingCue
                }
                if track.isVideo {
                    ReferenceVideoView(player: playback.player)
                        .frame(maxHeight: 190)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("Reference video")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspaceTimeDisplay")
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
                Button { zoom = min(WaveformView.maximumZoom, zoom * 2) } label: {
                    Image(systemName: "plus.magnifyingglass").frame(width: 34, height: 36)
                }
                .accessibilityLabel("Zoom in").disabled(zoom >= WaveformView.maximumZoom)
            }
            .buttonStyle(.plain).foregroundStyle(CueTheme.trace)
            WaveformView(overview: waveform, source: waveformMedia, durationFrames: track.durationFrames,
                         preRollFrames: track.effectivePreRollFrames, positionFrame: playback.positionFrame,
                         cues: track.sortedCues.filter { $0.frame >= track.firstPlayableFrame },
                         tagColors: Dictionary(uniqueKeysWithValues: store.project.availableTags.map { ($0.id, $0.color) }),
                         rate: track.rate, zoom: zoom, isLoading: waveformIsLoading, message: waveformError,
                         seek: playback.seek(to:))
                .frame(height: height)
            positionSlider.accessibilityLabel("Track position")
        }
    }

    private var positionSlider: some View {
        Slider(value: Binding(
            get: { Double(min(track.durationFrames, max(track.firstPlayableFrame, playback.positionFrame))) },
            set: { playback.scrub(to: Int64($0)) }
        ), in: Double(track.firstPlayableFrame)...Double(max(1, track.durationFrames)), step: 1,
               onEditingChanged: { editing in if !editing { playback.finishScrub() } })
        .tint(CueTheme.trace)
        .accessibilityValue(Timecode.formatPosition(playback.positionFrame, rate: track.rate))
    }

    private var railTimecode: some View {
        let clock = Timecode.format(track.timecodeStartFrames + playback.positionFrame, rate: track.rate)
        return ViewThatFits(in: .horizontal) {
            Text(verbatim: clock).fixedSize()
            VStack(spacing: 0) {
                Text(verbatim: String(clock.prefix(5)))
                Text(verbatim: String(clock.suffix(5)))
            }
            .lineLimit(1).minimumScaleFactor(0.6)
        }
        .font(.system(.caption, design: .monospaced).weight(.semibold))
        .foregroundStyle(CueTheme.accent)
        .padding(.horizontal, 2)
        .frame(height: railClockHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Transport timecode").accessibilityValue(clock)
        .accessibilityIdentifier("transportTimecode")
    }

    private var railSeek: some View {
        GeometryReader { proxy in
            positionSlider
                .environment(\.layoutDirection, .leftToRight)
                .accessibilityLabel("Seek playback")
                .accessibilityIdentifier("transportSeek")
                .frame(width: max(0, proxy.size.height - 8), height: 44)
                .rotationEffect(.degrees(90))
                .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
    }

    private var needsLink: Bool { track.cuePointsCSV != nil && track.mediaFilename == nil }

    private var startControl: some View {
        Button { playback.stop() } label: {
            Image(systemName: "backward.end.fill").frame(width: 44, height: 44)
        }
        .accessibilityLabel("Return to start").accessibilityIdentifier("transportStart")
    }

    private var previousControl: some View {
        Button { playback.step(frames: -1) } label: {
            Image(systemName: "backward.frame.fill").frame(width: 44, height: 44)
        }
        .accessibilityLabel("Previous frame").accessibilityIdentifier("transportPrevious")
    }

    private var playControl: some View {
        Button { playback.toggle() } label: {
            Image(systemName: playback.isPlaying || playback.playAfterPreparation ? "pause.fill" : "play.fill")
                .font(.title3.bold()).frame(width: 44, height: 44)
                .foregroundStyle(CueTheme.background)
                .background(CueTheme.accent, in: Capsule())
        }
        .accessibilityLabel(playback.playAfterPreparation ? "Cancel pending playback" : (playback.isPlaying ? "Pause" : "Play"))
        .accessibilityIdentifier("transportPlayPause")
        .disabled(playback.isAwaitingDownload || needsLink)
    }

    private var nextControl: some View {
        Button { playback.step(frames: 1) } label: {
            Image(systemName: "forward.frame.fill").frame(width: 44, height: 44)
        }
        .accessibilityLabel("Next frame").accessibilityIdentifier("transportNext")
    }

    private var linkControl: some View {
        Button(action: linkMedia) {
            VStack(spacing: 1) {
                Image(systemName: "link")
                if !typeSize.isAccessibilitySize { Text("Link").font(.caption2) }
            }
            .frame(width: 44, height: 44)
        }
        .accessibilityLabel("Link Media").accessibilityIdentifier("linkCuePointsMedia")
        .disabled(store.isImporting)
    }

    private var stateText: String {
        if playback.isPreparing { return "Preparing routed audio" }
        if playback.isPlaying { return "Playing" }
        return playback.isPrepared ? "Ready" : "Idle"
    }

    private var statusControl: some View {
        Button { showsTransportDetails = true } label: {
            Group {
                if playback.isPreparing {
                    ProgressView(value: playback.preparationProgress).progressViewStyle(.circular)
                } else if handoff.downloadingSelectedMedia {
                    ProgressView().controlSize(.small)
                } else {
                    if handoff.selectedMediaStatus != nil {
                        Image(systemName: "icloud")
                    } else if typeSize.isAccessibilitySize {
                        Image(systemName: "info.circle")
                    } else {
                        Text(playback.isPlaying ? "Play" : (playback.isPrepared ? "Hold" : "Idle"))
                            .font(.caption.weight(.medium))
                    }
                }
            }
            .frame(width: 44, height: 44)
        }
        .accessibilityLabel("Playback information")
        .accessibilityValue(handoff.selectedMediaStatus ?? stateText)
        .popover(isPresented: $showsTransportDetails) {
            ViewThatFits(in: .vertical) {
                transportDetails.fixedSize(horizontal: false, vertical: true)
                ScrollView { transportDetails }
            }
            .padding()
        }
    }

    private var transportDetails: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(stateText).font(.headline)
            if playback.isPreparing {
                ProgressView(value: playback.preparationProgress).accessibilityLabel("Preparing routed audio")
            }
            if let status = handoff.selectedMediaStatus {
                Text(status)
                if !handoff.downloadingSelectedMedia {
                    Button("Retry") { handoff.retrySelectedMedia() }
                }
            }
        }
    }

    private var bottomTransport: some View {
        HStack(spacing: 4) {
            startControl
            previousControl
            playControl
            nextControl
            if needsLink { linkControl }
            statusControl
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity).padding(.vertical, 4)
        .background(CueTheme.panel)
        .accessibilityElement(children: .contain).accessibilityIdentifier("transportBottom")
    }

    private func rightTransport(height: CGFloat, width: CGFloat, division: CGRect?) -> some View {
        let fold = division.flatMap { rect in
            rect.width > rect.height && rect.minY > 0 && rect.maxY < height ? rect : nil
        }
        return VStack(spacing: 0) {
            if let fold {
                railSection(height: fold.minY, controls: 2, includesTimeline: true) {
                    startControl
                    previousControl
                }
                Color.clear.frame(height: fold.height).accessibilityHidden(true)
                railSection(height: height - fold.maxY, controls: needsLink ? 4 : 3) {
                    playControl
                    nextControl
                    if needsLink { linkControl }
                    statusControl
                }
            } else {
                railSection(height: height, controls: needsLink ? 6 : 5, includesTimeline: true) {
                    startControl
                    previousControl
                    playControl
                    nextControl
                    if needsLink { linkControl }
                    statusControl
                }
            }
        }
        .buttonStyle(.plain)
        .frame(width: width).frame(maxHeight: .infinity)
    }

    @ViewBuilder private func railSection<Controls: View>(height: CGFloat, controls: Int, includesTimeline: Bool = false,
                                                          @ViewBuilder buttons: () -> Controls) -> some View {
        let minimumHeight = CGFloat(controls) * 44 + (includesTimeline ? railClockHeight + 88 : 0)
        let availableHeight = max(minimumHeight, height)
        let freeHeight = availableHeight - minimumHeight
        let spacing = includesTimeline ? min(8, freeHeight / CGFloat(controls + 3)) : freeHeight / CGFloat(controls + 1)
        let section = VStack(spacing: spacing) {
            if includesTimeline {
                railTimecode
                railSeek
            }
            buttons()
        }
        .padding(.vertical, spacing)
        .frame(height: availableHeight)
        if height < minimumHeight {
            ScrollView { section }
                .frame(height: max(0, height)).clipped()
        } else {
            section
        }
    }

    @ViewBuilder private var upcomingCue: some View {
        if let next = nextCue {
            let tag = store.project.tag(for: next)
            Button { playback.seek(to: next.frame) } label: {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("UP NEXT · \(tag.displayName.uppercased())")
                            .font(.caption2.weight(.bold)).foregroundStyle(tag.color)
                        Text(next.label).font(.headline).lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 4) {
                        Text("−" + Timecode.formatPosition(next.frame - playback.positionFrame, rate: track.rate))
                            .font(.caption.monospacedDigit().weight(.semibold)).foregroundStyle(tag.color).lineLimit(1).minimumScaleFactor(0.65)
                        Text("cue \(next.number)").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Seek to next cue \(next.number), \(next.label)")
        } else {
            Label(track.cues.isEmpty ? "Mark your first cue below" : "No more cues in this track",
                  systemImage: "checkmark.circle")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private var markPanel: some View {
        Panel {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    SectionHeading(title: "Mark a cue")
                    Button { showsTagLibrary = true } label: {
                        Image(systemName: "pencil").frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("Edit tags")
                    Button("New Tag", systemImage: "plus") { beginNewTag() }
                        .font(.caption.weight(.semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(minHeight: 44)
                        .disabled(store.needsRecovery)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 9)], spacing: 9) {
                    ForEach(store.project.availableTags) { kind in
                        Button { mark(kind) } label: {
                            VStack(spacing: 8) {
                                Image(systemName: kind.symbolName).font(.title3)
                                Text(kind.displayName).font(.caption.weight(.semibold)).lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, minHeight: 52)
                            .foregroundStyle(kind.color)
                            .background(kind.color.opacity(0.10), in: RoundedRectangle(cornerRadius: 13))
                            .overlay(RoundedRectangle(cornerRadius: 13).stroke(kind.color.opacity(0.2), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .contextMenu { Button("Edit Tag", systemImage: "pencil") { editingTag = kind } }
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
                        Button("All tags") { filterID = nil }
                        ForEach(store.project.availableTags) { kind in
                            Button(kind.displayName, systemImage: kind.symbolName) { filterID = kind.id }
                        }
                    } label: {
                        Image(systemName: filter == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    }
                    .accessibilityLabel("Filter by tag")
                }
                if let filter {
                    HStack {
                        TagPill(tag: filter)
                        Spacer()
                        Button("Clear") { self.filterID = nil }.font(.caption)
                    }
                }
                if visibleCues.isEmpty {
                    ContentUnavailableView(filter == nil ? "No cues yet" : "No cues with this tag", systemImage: "flag")
                        .frame(maxWidth: .infinity)
                } else {
                    LazyVStack(spacing: 8) {
                        ForEach(visibleCues) { cue in
                            CueRow(openSwipeCue: $openSwipeCue, cue: cue, track: track, tag: store.project.tag(for: cue),
                                   tags: store.project.availableTags, isCurrent: currentCue?.id == cue.id,
                                   canEdit: !store.needsRecovery,
                                   seek: { playback.seek(to: cue.frame) },
                                   edit: { editingCue = cue },
                                   rename: { beginRename(cue.id) },
                                   changeTag: { retag(cue, as: $0) },
                                   newTag: { beginNewTag(for: cue) },
                                   delete: { cueToDelete = cue })
                        }
                    }
                }
            }
        }
    }

    private func mark(_ kind: CueTag) {
        if let cue = store.addCue(tag: kind, frame: playback.currentFrame()) {
            lastMarked = "Marked \(kind.displayName) cue \(cue.number) at \(Timecode.format(track.timecodeStartFrames + cue.frame, rate: track.rate))."
        }
    }

    private func beginNewTag(for cue: Cue? = nil) {
        newTagCueID = cue?.id
        showsNewTag = true
    }

    private func beginRename(_ cueID: UUID) {
        guard let projectID = store.activeProjectID, store.selectedTrackID == track.id,
              let cue = store.selectedTrack?.cues.first(where: { $0.id == cueID }) else { return }
        cueToRename = CueLabelRename(id: cueID, projectID: projectID, trackID: track.id, originalLabel: cue.label)
    }

    private func retag(_ cue: Cue, as tag: CueTag) {
        guard cue.tagID != tag.id else { return }
        var updated = cue
        updated.assign(tag: tag)
        store.updateCue(updated)
    }

    private func analyzeWaveform() async {
        let context = ["trackID": track.id.uuidString, "stripe": track.audioRouting.sourceStripe.rawValue]
        waveform = .empty
        waveformMedia = nil
        waveformError = nil
        waveformIsLoading = false
        if playback.isAwaitingDownload {
            waveformError = "Waiting for track media"
            return
        }
        guard let url = store.mediaURL(for: track) else {
            if track.cuePointsCSV != nil && track.mediaFilename == nil {
                waveformError = "No media linked"
                return
            }
            waveformError = "Media unavailable"
            DebugLog.shared.record("waveform", "mediaMissing", details: context)
            return
        }
        if track.audioRouting.isolatesAllMusic {
            waveformError = "No music channel"
            return
        }
        waveformIsLoading = true
        DebugLog.shared.record("waveform", "analyzing", details: context)
        do {
            let source = WaveformMediaSource(url: url, stripe: track.audioRouting.sourceStripe,
                                             isolatesAllMusic: track.audioRouting.isolatesAllMusic)
            waveformMedia = source
            let result = try await WaveformAnalyzer.envelope(url: source.url, bins: 4096, stripe: source.stripe,
                                                              isolatesAllMusic: source.isolatesAllMusic)
            try Task.checkCancellation()
            waveform = result
            waveformIsLoading = false
            DebugLog.shared.record("waveform", "analyzed", details: context.merging(["bins": String(result.peaks.count)]) { _, new in new })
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

struct CueLabelRename: Identifiable {
    let id: UUID
    let projectID: UUID
    let trackID: UUID
    let originalLabel: String

    func currentCue(in project: ShowProject, selectedTrackID: UUID?) -> Cue? {
        guard project.id == projectID, selectedTrackID == trackID else { return nil }
        return project.tracks.first(where: { $0.id == trackID })?.cues.first(where: { $0.id == id })
    }

    func renamed(_ current: Cue?, to text: String) -> Cue? {
        guard var cue = current, cue.id == id, cue.label == originalLabel else { return nil }
        let label = cue.cuePointsCSV == nil ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text
        guard label != cue.label, cue.cuePointsCSV != nil || !label.isEmpty else { return nil }
        cue.label = label
        return cue
    }
}

private struct CueRenameSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: AppStore
    let target: CueLabelRename
    @State private var label: String

    init(target: CueLabelRename) {
        self.target = target
        _label = State(initialValue: target.originalLabel)
    }

    private var currentCue: Cue? {
        guard store.activeProjectID == target.projectID else { return nil }
        return target.currentCue(in: store.project, selectedTrackID: store.selectedTrackID)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Cue label", text: $label)
                    .accessibilityIdentifier("cueRenameLabel")
                if let currentCue, currentCue.label != target.originalLabel {
                    Text("This cue’s label changed. Reopen Rename Cue to use its latest label.")
                } else if currentCue == nil {
                    Text("This cue is no longer on the selected track.")
                }
            }
            .navigationTitle("Rename Cue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.accessibilityIdentifier("cueRenameCancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard !store.needsRecovery, let updated = target.renamed(currentCue, to: label) else { return }
                        store.updateCue(updated)
                        dismiss()
                    }
                    .disabled(store.needsRecovery || target.renamed(currentCue, to: label) == nil)
                    .accessibilityIdentifier("cueRenameSave")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .protectHandoffDraft()
    }
}

private struct CueRow: View {
    @Binding var openSwipeCue: UUID?
    let cue: Cue
    let track: ShowTrack
    let tag: CueTag
    let tags: [CueTag]
    let isCurrent: Bool
    let canEdit: Bool
    let seek: () -> Void
    let edit: () -> Void
    let rename: () -> Void
    let changeTag: (CueTag) -> Void
    let newTag: () -> Void
    let delete: () -> Void
    @State private var choosesTag = false

    var body: some View {
        let clock = Timecode.format(track.timecodeStartFrames + cue.frame, rate: track.rate)
        HStack(alignment: .top, spacing: 4) {
            Button(action: seek) {
                HStack(spacing: 9) {
                    RoundedRectangle(cornerRadius: 2).fill(tag.color).frame(width: 3)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text(cue.number).font(.caption.bold())
                            Label(tag.displayName, systemImage: tag.symbolName)
                                .font(.caption.weight(.semibold)).lineLimit(2)
                            if isCurrent {
                                Image(systemName: "speaker.wave.2.fill").font(.caption2)
                            }
                        }
                        .foregroundStyle(tag.color)
                        Text(cue.label).font(.subheadline.weight(.semibold))
                        Text(clock).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        if !cue.note.isEmpty {
                            Text(cue.note).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Seek to cue \(cue.number), \(cue.label)")
            .accessibilityValue("\(tag.displayName), \(clock)")
            .disabled(cue.frame < track.firstPlayableFrame)
            Menu {
                actions
            } label: {
                Image(systemName: "ellipsis.circle").font(.body).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Actions for cue \(cue.number)")
            .disabled(!canEdit)
        }
        .padding(8)
        .background(isCurrent ? CueTheme.accent.opacity(0.08) : Color.white.opacity(0.025),
                    in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12)
            .stroke(isCurrent ? CueTheme.accent.opacity(0.35) : .clear, lineWidth: 1))
        .contextMenu { if canEdit { actions } }
        .modifier(CueSwipeActions(openCue: $openSwipeCue, cueID: cue.id, canEdit: canEdit,
                                  changeTag: { choosesTag = true }, rename: rename, delete: delete))
        .confirmationDialog("Change tag for cue \(cue.number)", isPresented: $choosesTag,
                            titleVisibility: .visible) {
            tagActions
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder private var actions: some View {
        Menu("Change Tag", systemImage: "tag") {
            tagActions
        }
        Button("Rename Cue", systemImage: "pencil", action: rename)
        Button("Edit Cue", systemImage: "slider.horizontal.3", action: edit)
        Button("Delete Cue", systemImage: "trash", role: .destructive, action: delete)
    }

    @ViewBuilder private var tagActions: some View {
        ForEach(tags) { option in
            Button {
                changeTag(option)
            } label: {
                Label(option.displayName, systemImage: option.id == tag.id ? "checkmark" : option.symbolName)
            }
        }
        Button("New Tag…", systemImage: "plus", action: newTag)
    }
}
