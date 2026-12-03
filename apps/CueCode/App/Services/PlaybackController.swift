import AVFoundation
import Combine
import Foundation
import UIKit

/// Foreground programming transport. The audio node's sample clock drives the
/// timeline; the muted AVPlayer is a video reference, never the LTC clock.
@MainActor
final class PlaybackController: ObservableObject {
    let player = AVPlayer()
    @Published private(set) var positionFrame: Int64 = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var isPreparing = false
    @Published private var pendingPlaybackPorts: [String]?
    var playAfterPreparation: Bool { pendingPlaybackPorts != nil }
    @Published private(set) var isPrepared = false
    @Published private(set) var isAwaitingDownload = false
    @Published private(set) var preparationProgress = 0.0
    @Published private(set) var routeName = "System output"
    @Published private(set) var outputChannelCount = 2
    @Published private(set) var outputChannelNames: [String] = []
    @Published private(set) var isUSBOutput = false
    @Published private(set) var channelRequestNote: String?
    @Published private(set) var sampleRate = 48_000.0
    @Published private(set) var canOutputLTC = false
    @Published private(set) var routeDescription = "Connect an audio output."
    @Published var errorMessage: String?
    /// Explicit transport actions checkpoint a playhead. Display timer ticks stay local.
    var onHandoffPosition: ((HandoffPosition) -> Void)?
    var handoffPosition: HandoffPosition { HandoffPosition(trackID: track?.id, frame: currentFrame()) }

    private var track: ShowTrack?
    private var sourceURL: URL?
    private var engine: AVAudioEngine?
    private var audioNode: AVAudioPlayerNode?
    private var preparedFile: AVAudioFile?
    private var preparedAudio: PreparedAudio?
    private var preparationTask: Task<Void, Never>?
    private var preparationGeneration = 0
    private var playbackGeneration = 0
    private var scheduledStartSample: Int64 = 0
    private var preparedRouteKey: String?
    private var displayTimer: Timer?
    private var notifications: [NSObjectProtocol] = []
    private var engineConfigurationObserver: NSObjectProtocol?
    private var isInterrupted = false
    private let activateSession: () throws -> Void
    private let readOutputPortIDs: () -> [String]
    private var videoSeekGeneration = 0
    private var videoHasStarted = false
    private var videoSeekIsPending = false
    private var videoCorrectionCounter = 0
    private var scrubStartFrame: Int64?

    init(activateSession: @escaping () throws -> Void = { try AVAudioSession.sharedInstance().setActive(true) },
         readOutputPortIDs: @escaping () -> [String] = { AVAudioSession.sharedInstance().currentRoute.outputs.map(\.uid) }) {
        self.activateSession = activateSession
        self.readOutputPortIDs = readOutputPortIDs
        player.isMuted = true
        player.actionAtItemEnd = .pause
        readRoute()
        record("initial_route", details: routeDetails)
        observeSession()
        displayTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshPosition() }
        }
    }

    deinit {
        preparationTask?.cancel()
        displayTimer?.invalidate()
        for token in notifications { NotificationCenter.default.removeObserver(token) }
        if let engineConfigurationObserver {
            NotificationCenter.default.removeObserver(engineConfigurationObserver)
        }
        engine?.stop()
        if let url = preparedAudio?.url { try? FileManager.default.removeItem(at: url) }
    }

    func load(track newTrack: ShowTrack, url: URL?, awaitingDownload: Bool = false) {
        let pending = awaitingDownload && url == nil
        let sameTrack = track?.id == newTrack.id
        let sameMedia = track?.id == newTrack.id && sourceURL == url
        let sameConfiguration = sameMedia
            && track?.rate == newTrack.rate
            && track?.durationFrames == newTrack.durationFrames
            && track?.timecodeStartFrames == newTrack.timecodeStartFrames
            && track?.effectivePreRollFrames == newTrack.effectivePreRollFrames
            && track?.audioRouting == newTrack.audioRouting
        if sameConfiguration, preparedFile != nil || isPreparing || (isAwaitingDownload && pending) {
            track = newTrack
            return
        }
        let previousFrame = currentFrame()
        let savedPosition: Int64
        if sameTrack, isAwaitingDownload || track?.mediaFilename == nil, let previousRate = track?.rate {
            if previousFrame < 0 {
                let secondsBeforeMusic = Double(previousFrame.magnitude) / previousRate.framesPerSecond
                savedPosition = -newTrack.rate.frames(forSeconds: secondsBeforeMusic)
            } else {
                savedPosition = newTrack.rate.frames(forSeconds: previousRate.seconds(forFrames: previousFrame))
            }
        } else if sameMedia, previousFrame > 0, let previousRate = track?.rate {
            // Keep the same musical position when the programmer changes fps.
            savedPosition = newTrack.rate.frames(forSeconds: previousRate.seconds(forFrames: previousFrame))
        } else {
            // Enabling pre-roll at the beginning prepares the full lead-in.
            savedPosition = newTrack.firstPlayableFrame
        }
        pause()
        invalidatePreparedAudio()
        track = newTrack
        scrubStartFrame = nil
        sourceURL = url
        isAwaitingDownload = pending
        positionFrame = min(newTrack.durationFrames, max(newTrack.firstPlayableFrame, savedPosition))
        errorMessage = nil
        if newTrack.isVideo, let url {
            if !sameMedia { player.replaceCurrentItem(with: AVPlayerItem(url: url)) }
        } else {
            player.replaceCurrentItem(with: nil)
        }
        player.isMuted = true
        seekVideo(to: positionFrame, resume: false)
        record("track_loaded", details: [
            "frame": String(positionFrame), "video": String(newTrack.isVideo),
            "durationFrames": String(newTrack.durationFrames), "fps": String(newTrack.rate.nominalFPS)
        ])
        guard let url else {
            if pending {
                record("waiting_for_cloud_media")
                return
            }
            if newTrack.mediaFilename == nil {
                record("cue_only_track")
                return
            }
            record("media_unavailable")
            errorMessage = "The media file is unavailable. Import it again to prepare this track."
            return
        }
        prepare(track: newTrack, url: url)
    }

    func unload() {
        guard track != nil else { return }
        pauseTransport()
        invalidatePreparedAudio()
        player.replaceCurrentItem(with: nil)
        track = nil
        sourceURL = nil
        scrubStartFrame = nil
        positionFrame = 0
        isAwaitingDownload = false
        errorMessage = nil
    }

    /// Reads actual hardware. A route change never starts audio or silently
    /// remaps a saved LTC feed to the phone's speakers.
    func refreshRoute() {
        let previous = preparedRouteKey
        do {
            try configureSession()
            record("route_refreshed", details: routeDetails)
        } catch {
            readRoute()
            record("route_refresh_failed", details: diagnosticErrorFields(error))
            channelRequestNote = error.localizedDescription
        }
        if let previous, previous != routeKey {
            pause()
            invalidatePreparedAudio()
        }
    }

    func prepareCurrentTrack() {
        guard let track, let sourceURL else { return }
        pause()
        invalidatePreparedAudio()
        prepare(track: track, url: sourceURL)
    }

    func toggle() {
        guard !isAwaitingDownload else { return }
        if isPlaying || playAfterPreparation {
            pause()
            return
        }
        guard let track, sourceURL != nil else {
            record("play_blocked", details: ["reason": "no_media"])
            errorMessage = "Import media before starting playback."
            return
        }
        errorMessage = nil
        if isInterrupted {
            // iOS can send .began without a corresponding .ended. An explicit
            // Play can recover, but only the system can grant activation.
            let selectedPorts = readOutputPortIDs()
            do {
                try activateSession()
                isInterrupted = false
                readRoute()
                record("session_reactivated_on_play", details: routeDetails)
                guard selectedPorts.isEmpty || selectedPorts == readOutputPortIDs() else {
                    invalidatePreparedAudio()
                    errorMessage = "The output changed while activating audio. Check the selected device, then tap Play."
                    return
                }
            } catch {
                record("session_reactivation_failed", details: diagnosticErrorFields(error))
                errorMessage = "iOS could not activate audio. \(error.localizedDescription) Tap Play to retry."
                return
            }
        }
        readRoute()
        guard !routesLTC(track) || canOutputLTC else {
            record("play_blocked", details: ["reason": "unsafe_ltc_route"])
            errorMessage = ltcRouteProblem
            return
        }
        guard !isPreparing, preparedFile != nil, preparedRouteKey == routeKey else {
            let selectedPorts = readOutputPortIDs()
            guard !selectedPorts.isEmpty else {
                errorMessage = "iOS has no active audio output. Choose an output, then tap Play."
                return
            }
            if !isPreparing { prepareCurrentTrack() }
            pendingPlaybackPorts = selectedPorts
            record("play_requested_during_preparation")
            return
        }
        startFromPlayhead()
    }

    private func startFromPlayhead() {
        guard let track else { return }
        if positionFrame >= track.durationFrames { positionFrame = track.firstPlayableFrame }
        beginPlayback()
    }

    func pause() {
        let wasPlaying = isPlaying
        pauseTransport()
        if wasPlaying {
            record("paused", details: ["frame": String(positionFrame)])
            onHandoffPosition?(handoffPosition)
        }
    }

    private func pauseTransport() {
        pendingPlaybackPorts = nil
        let position = currentFrame()
        playbackGeneration += 1
        audioNode?.stop()
        engine?.pause()
        player.pause()
        videoSeekGeneration += 1
        videoSeekIsPending = false
        isPlaying = false
        videoHasStarted = false
        positionFrame = position
    }

    func stop() {
        pauseTransport()
        movePlayhead(to: track?.firstPlayableFrame ?? 0)
        record("stopped", details: ["frame": String(positionFrame)])
        onHandoffPosition?(handoffPosition)
    }

    func seek(to frame: Int64) {
        let previous = currentFrame()
        movePlayhead(to: frame)
        record("seek", details: ["fromFrame": String(previous), "toFrame": String(positionFrame)])
        onHandoffPosition?(HandoffPosition(trackID: track?.id, frame: positionFrame))
    }

    func scrub(to frame: Int64) {
        if scrubStartFrame == nil { scrubStartFrame = currentFrame() }
        movePlayhead(to: frame)
    }

    func finishScrub() {
        guard let start = scrubStartFrame else { return }
        scrubStartFrame = nil
        record("scrub", details: ["fromFrame": String(start), "toFrame": String(positionFrame)])
        onHandoffPosition?(HandoffPosition(trackID: track?.id, frame: positionFrame))
    }

    private func movePlayhead(to frame: Int64) {
        guard let track else { positionFrame = 0; return }
        let target = min(track.durationFrames, max(track.firstPlayableFrame, frame))
        let shouldResume = isPlaying
        pauseTransport()
        positionFrame = target
        seekVideo(to: target, resume: false)
        if shouldResume && target < track.durationFrames { beginPlayback(logStart: false) }
    }

    func step(frames: Int64) {
        pauseTransport()
        let (sum, overflow) = currentFrame().addingReportingOverflow(frames)
        movePlayhead(to: overflow ? (frames > 0 ? (track?.durationFrames ?? 0) : (track?.firstPlayableFrame ?? 0)) : sum)
        record("step", details: ["frames": String(frames), "toFrame": String(positionFrame)])
        onHandoffPosition?(handoffPosition)
    }

    func currentFrame() -> Int64 {
        guard let track else { return positionFrame }
        guard isPlaying, let audioNode, let nodeTime = audioNode.lastRenderTime,
              let time = audioNode.playerTime(forNodeTime: nodeTime),
              let preparedAudio else {
            return min(track.durationFrames, max(track.firstPlayableFrame, positionFrame))
        }
        // Presentation latency is the system's downstream-output estimate.
        // Accounting for it keeps a tapped cue closer to the music being heard
        // instead of displaying samples that are still queued for the device.
        let latency = audioNode.outputPresentationLatency
        let latencySamples = latency.isFinite && latency > 0
            ? Int64((latency * preparedAudio.sampleRate).rounded()) : 0
        let elapsed = max(0, time.sampleTime - latencySamples)
        let samplePosition = min(preparedAudio.sampleCount, scheduledStartSample + elapsed)
        let frame = Int64(floor(Double(samplePosition) * track.rate.framesPerSecond / preparedAudio.sampleRate + 0.0000001))
            - track.effectivePreRollFrames
        return min(track.durationFrames, max(track.firstPlayableFrame, frame))
    }

    private var routeKey: String {
        let session = AVAudioSession.sharedInstance()
        let ports = session.currentRoute.outputs.map { "\($0.uid):\($0.portType.rawValue)" }.joined(separator: "|")
        return "\(ports)|\(session.outputNumberOfChannels)|\(session.sampleRate)|mono:\(UIAccessibility.isMonoAudioEnabled)"
    }

    private func record(_ action: String, details: [String: String] = [:]) {
        var values = details
        if values["trackID"] == nil { values["trackID"] = track?.id.uuidString }
        DebugLog.shared.record("playback", action, details: values)
    }

    private var routeDetails: [String: String] {
        let ports = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType.rawValue }
        return ["ports": ports.joined(separator: ","), "channels": String(outputChannelCount),
                "sampleRate": String(sampleRate), "monoAudio": String(UIAccessibility.isMonoAudioEnabled),
                "canOutputLTC": String(canOutputLTC)]
    }

    private func routesLTC(_ track: ShowTrack) -> Bool {
        track.audioRouting.channels.contains(.ltc)
            && (track.audioRouting.generatorEnabled || track.audioRouting.sourceStripe != .none)
    }

    private var ltcRouteProblem: String {
        if UIAccessibility.isMonoAudioEnabled {
            return "Turn off iOS Mono Audio before routing separate music and LTC channels. Mono Audio can combine the two signals."
        }
        return "LTC output requires a wired headphone, USB, HDMI, or line output. Choose a wired audio device, or change the output routing to music only for speaker playback."
    }

    private func readRoute() {
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs
        routeName = outputs.map(\.portName).joined(separator: " + ")
        if routeName.isEmpty { routeName = "No output device" }
        outputChannelCount = max(0, session.outputNumberOfChannels)
        isUSBOutput = outputs.contains { $0.portType == .usbAudio }
        outputChannelNames = outputs.flatMap { port in
            (port.channels ?? []).sorted { $0.channelNumber < $1.channelNumber }.map(\.channelName)
        }
        sampleRate = session.sampleRate
        let wired: Set<AVAudioSession.Port> = [.headphones, .usbAudio, .HDMI, .lineOut]
        canOutputLTC = !outputs.isEmpty && outputs.allSatisfy { wired.contains($0.portType) }
            && outputChannelCount > 0 && !UIAccessibility.isMonoAudioEnabled
        routeDescription = "\(outputChannelCount) output channels · \(Int(sampleRate.rounded())) Hz"
    }

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback || session.mode != .default || !session.categoryOptions.isEmpty {
            try session.setCategory(.playback, mode: .default, options: [])
        }
        if session.preferredSampleRate != 48_000 {
            do { try session.setPreferredSampleRate(48_000) }
            catch { record("preferred_sample_rate_failed", details: diagnosticErrorFields(error)) }
        }
        try activateSession()
        requestOutputChannels(session)
        readRoute()
    }

    private func requestOutputChannels(_ session: AVAudioSession) {
        channelRequestNote = nil
        let requested = min(session.maximumOutputNumberOfChannels, AudioRouting.maximumOutputChannels)
        guard requested > 0, requested != session.outputNumberOfChannels else { return }
        do {
            try session.setPreferredOutputNumberOfChannels(requested)
            record("output_channels_requested", details: [
                "requested": String(requested), "active": String(session.outputNumberOfChannels)
            ])
            if session.outputNumberOfChannels < requested {
                channelRequestNote = "iOS currently exposes \(session.outputNumberOfChannels) of \(requested) requested outputs."
            }
        } catch {
            var failure = diagnosticErrorFields(error)
            failure["requested"] = String(requested)
            failure["active"] = String(session.outputNumberOfChannels)
            record("output_channels_request_failed", details: failure)
            channelRequestNote = "The device accepted \(session.outputNumberOfChannels) outputs. \(error.localizedDescription)"
        }
    }

    private func prepare(track: ShowTrack, url: URL) {
        preparationGeneration += 1
        let generation = preparationGeneration
        let operation = ["trackID": track.id.uuidString, "preparation": String(generation)]
        record("preparation_started", details: operation)
        isPreparing = true
        isPrepared = false
        preparationProgress = 0
        preparationTask = Task { [weak self] in
            guard let self, !Task.isCancelled, self.preparationGeneration == generation else { return }
            var stage = "audio_session"
            do {
                try self.configureSession()
                stage = "output_validation"
                guard self.outputChannelCount > 0 else { throw AudioRenderError.invalidFormat }
                guard !self.routesLTC(track) || self.canOutputLTC else {
                    throw PlaybackError.route(self.ltcRouteProblem)
                }
                guard track.audioRouting.channels.count <= self.outputChannelCount else {
                    throw AudioRenderError.outputChannelsUnavailable
                }
                let expectedRouteKey = self.routeKey
                stage = "render"
                let result = try await AudioRenderService.render(
                    track: track, sourceURL: url, sampleRate: self.sampleRate,
                    outputChannelCount: self.outputChannelCount
                ) { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.preparationGeneration == generation else { return }
                        self.preparationProgress = progress
                    }
                }
                guard !Task.isCancelled, self.preparationGeneration == generation,
                      expectedRouteKey == self.routeKey else {
                    self.record("render_discarded", details: operation)
                    try? FileManager.default.removeItem(at: result.url)
                    if self.preparationGeneration == generation {
                        self.isPreparing = false
                        self.pendingPlaybackPorts = nil
                        self.errorMessage = "The audio output changed during preparation. Check the selected device, then tap Play."
                    }
                    return
                }
                do {
                    stage = "engine_setup"
                    try self.installPreparedAudio(result, expectedRouteKey: expectedRouteKey)
                } catch {
                    try? FileManager.default.removeItem(at: result.url)
                    throw error
                }
                self.isPreparing = false
                self.isPrepared = true
                self.preparationProgress = 1
                self.record("preparation_completed", details: operation.merging([
                    "sampleRate": String(result.sampleRate), "samples": String(result.sampleCount),
                    "channels": String(result.channelCount), "preRollSamples": String(result.preRollSamples)
                ]) { _, value in value })
                if let selectedPorts = self.pendingPlaybackPorts {
                    self.pendingPlaybackPorts = nil
                    if selectedPorts == self.readOutputPortIDs() {
                        self.startFromPlayhead()
                    } else {
                        self.errorMessage = "The output changed during preparation. Check the selected device, then tap Play."
                        self.record("pending_play_cancelled", details: ["reason": "route_changed"])
                    }
                }
            } catch is CancellationError {
                self.record("preparation_cancelled", details: operation)
                if self.preparationGeneration == generation {
                    self.isPreparing = false
                    self.pendingPlaybackPorts = nil
                }
            } catch {
                guard self.preparationGeneration == generation else { return }
                var failure = diagnosticErrorFields(error)
                failure["stage"] = stage
                self.record("preparation_failed", details: operation.merging(failure) { _, value in value })
                self.isPreparing = false
                self.pendingPlaybackPorts = nil
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func installPreparedAudio(_ result: PreparedAudio, expectedRouteKey: String) throws {
        let file = try AVAudioFile(forReading: result.url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        let hardware = engine.outputNode.outputFormat(forBus: 0)
        guard Int(hardware.channelCount) == result.channelCount,
              abs(hardware.sampleRate - result.sampleRate) < 0.001,
              Int(file.processingFormat.channelCount) == result.channelCount else {
            throw PlaybackError.route("The audio device does not expose the prepared channel layout. Playback is blocked to avoid downmixing LTC into the music.")
        }
        engine.attach(node)
        // Exact channel count and sample rate: no stereo mixer after routing.
        engine.connect(node, to: engine.outputNode, format: file.processingFormat)
        engine.prepare()
        self.engine = engine
        audioNode = node
        preparedFile = file
        preparedAudio = result
        preparedRouteKey = expectedRouteKey
        // Install after connecting/preparing our graph, so our own initial
        // format setup cannot be mistaken for a later hardware reconfiguration.
        engineConfigurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self, weak engine] _ in
            Task { @MainActor in
                guard let self, let engine, self.engine === engine else { return }
                self.pause()
                self.invalidatePreparedAudio()
                self.readRoute()
                self.record("engine_configuration_changed", details: self.routeDetails)
                self.channelRequestNote = "The audio hardware configuration changed. Check the selected output, then tap Play."
            }
        }
    }

    private func beginPlayback(logStart: Bool = true) {
        guard let track, let preparedAudio, let file = preparedFile,
              let engine, let audioNode, !isPreparing, !isInterrupted else { return }
        guard preparedRouteKey == routeKey else {
            record("play_blocked", details: ["reason": "route_changed"])
            errorMessage = "The output changed. Check the selected device, then tap Play."
            return
        }
        let sample = Int64((Double(positionFrame + track.effectivePreRollFrames)
            * preparedAudio.sampleRate / track.rate.framesPerSecond).rounded())
        let start = min(preparedAudio.sampleCount, max(0, sample))
        guard preparedAudio.sampleCount > start else { return }
        playbackGeneration += 1
        let generation = playbackGeneration
        audioNode.stop()
        scheduledStartSample = start
        var segmentStart = start
        while segmentStart < preparedAudio.sampleCount {
            // Adjacent segments handle files larger than UInt32.max samples.
            let count = AVAudioFrameCount(min(Int64(UInt32.max), preparedAudio.sampleCount - segmentStart))
            let isFinal = segmentStart + Int64(count) == preparedAudio.sampleCount
            audioNode.scheduleSegment(
                file, startingFrame: segmentStart, frameCount: count, at: nil,
                completionCallbackType: .dataPlayedBack
            ) { [weak self] _ in
                guard isFinal else { return }
                Task { @MainActor in
                    guard let self, self.playbackGeneration == generation, self.isPlaying else { return }
                    self.player.pause()
                    self.isPlaying = false
                    self.positionFrame = self.track?.durationFrames ?? 0
                    self.onHandoffPosition?(self.handoffPosition)
                    self.videoHasStarted = false
                    self.record("ended", details: ["frame": String(self.positionFrame)])
                }
            }
            segmentStart += Int64(count)
        }
        do {
            try activateSession()
            readRoute()
            guard preparedRouteKey == routeKey else {
                throw PlaybackError.route("The audio route changed while starting. Check the selected device, then tap Play.")
            }
            if !engine.isRunning { try engine.start() }
            audioNode.play()
            isPlaying = true
            if logStart {
                record("started", details: ["frame": String(positionFrame), "sample": String(start)])
            }
            seekVideo(to: positionFrame, resume: positionFrame >= 0)
        } catch {
            record("start_failed", details: diagnosticErrorFields(error))
            // stop() may run scheduled completion handlers. They must not move
            // the playhead to the end after a failed start or route check.
            playbackGeneration += 1
            audioNode.stop()
            player.pause()
            isPlaying = false
            errorMessage = "Audio playback could not start. " + error.localizedDescription
        }
    }

    private func refreshPosition() {
        guard isPlaying, let track else { return }
        positionFrame = currentFrame()
        guard track.isVideo, player.currentItem != nil else { return }
        if positionFrame < 0 { player.pause(); return }
        if !videoHasStarted {
            if !videoSeekIsPending { seekVideo(to: positionFrame, resume: true) }
            return
        }
        videoCorrectionCounter += 1
        if videoCorrectionCounter >= 15, !videoSeekIsPending {
            videoCorrectionCounter = 0
            let target = Double(positionFrame) / track.rate.framesPerSecond
            if abs(player.currentTime().seconds - target) > 0.1 {
                seekVideo(to: positionFrame, resume: true)
            }
        }
    }

    private func seekVideo(to frame: Int64, resume: Bool) {
        guard let track, track.isVideo, player.currentItem != nil else { return }
        videoSeekGeneration += 1
        let generation = videoSeekGeneration
        let time = CMTime(value: max(0, frame), timescale: CMTimeScale(track.rate.nominalFPS))
        player.pause()
        player.isMuted = true
        videoHasStarted = false
        videoSeekIsPending = true
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.videoSeekGeneration == generation else { return }
                self.videoSeekIsPending = false
                guard finished else { return }
                if resume, self.isPlaying, self.positionFrame >= 0 {
                    self.player.play()
                    self.videoHasStarted = true
                }
            }
        }
    }

    private func invalidatePreparedAudio() {
        pendingPlaybackPorts = nil
        preparationGeneration += 1
        preparationTask?.cancel()
        preparationTask = nil
        isPreparing = false
        isPrepared = false
        preparationProgress = 0
        playbackGeneration += 1
        if let engineConfigurationObserver {
            NotificationCenter.default.removeObserver(engineConfigurationObserver)
            self.engineConfigurationObserver = nil
        }
        audioNode?.stop()
        engine?.stop()
        preparedFile = nil
        audioNode = nil
        engine = nil
        preparedRouteKey = nil
        if let url = preparedAudio?.url { try? FileManager.default.removeItem(at: url) }
        preparedAudio = nil
    }

    private func observeSession() {
        let center = NotificationCenter.default
        notifications.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let reason = raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            Task { @MainActor in
                guard let self else { return }
                let previous = self.preparedRouteKey
                let hardwareChanged = reason == .newDeviceAvailable || reason == .oldDeviceUnavailable
                if hardwareChanged || (previous != nil && previous != self.routeKey) {
                    self.pause()
                    self.invalidatePreparedAudio()
                }
                // A USB interface may initially negotiate stereo. Expand the
                // route as soon as it arrives, including while editing its patch.
                let session = AVAudioSession.sharedInstance()
                if hardwareChanged || (reason == .routeConfigurationChange &&
                    session.preferredOutputNumberOfChannels != min(session.maximumOutputNumberOfChannels, AudioRouting.maximumOutputChannels)) {
                    self.requestOutputChannels(session)
                }
                self.readRoute()
                var details = self.routeDetails
                details["reasonCode"] = raw.map(String.init) ?? "unknown"
                self.record("route_changed", details: details)
                if let previous, previous != self.routeKey {
                    self.channelRequestNote = self.channelRequestNote ?? "Output changed. Check this patch before preparing playback."
                }
            }
        })
        notifications.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let kind = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            Task { @MainActor in
                guard let self else { return }
                self.isInterrupted = kind == .began
                if kind == .began { self.pause() }
                self.record(kind == .began ? "interruption_began" : "interruption_ended", details: [
                    "frame": String(self.positionFrame)
                ])
                // Never resume LTC automatically after an interruption.
            }
        })
        notifications.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.pause()
                self.invalidatePreparedAudio()
                self.readRoute()
                self.isInterrupted = false
                self.record("media_services_reset", details: self.routeDetails)
                self.channelRequestNote = "Audio services restarted. Check the selected output, then tap Play."
            }
        })
        notifications.append(center.addObserver(
            forName: UIAccessibility.monoAudioStatusDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.pause()
                self.invalidatePreparedAudio()
                self.readRoute()
                self.record("mono_audio_changed", details: self.routeDetails)
                self.errorMessage = "The system Mono Audio setting changed. Review routing before playback."
            }
        })
        notifications.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let wasPlaying = self.isPlaying
                self.pause()
                self.record("entered_background", details: [
                    "wasPlaying": String(wasPlaying), "frame": String(self.positionFrame)
                ])
            }
        })
    }
}

private enum PlaybackError: LocalizedError {
    case route(String)
    var errorDescription: String? {
        switch self { case .route(let message): return message }
    }
}
