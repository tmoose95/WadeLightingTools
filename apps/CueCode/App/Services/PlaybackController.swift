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
    @Published private(set) var isPrepared = false
    @Published private(set) var preparationProgress = 0.0
    @Published private(set) var routeName = "System output"
    @Published private(set) var outputChannelCount = 2
    @Published private(set) var sampleRate = 48_000.0
    @Published private(set) var canOutputLTC = false
    @Published private(set) var routeDescription = "Connect an audio output."
    @Published var errorMessage: String?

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
    private var videoSeekGeneration = 0
    private var videoHasStarted = false
    private var videoSeekIsPending = false
    private var videoCorrectionCounter = 0

    init() {
        player.isMuted = true
        player.actionAtItemEnd = .pause
        readRoute()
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

    func load(track newTrack: ShowTrack, url: URL?) {
        let sameMedia = track?.id == newTrack.id && sourceURL == url
        let sameConfiguration = sameMedia
            && track?.rate == newTrack.rate
            && track?.durationFrames == newTrack.durationFrames
            && track?.timecodeStartFrames == newTrack.timecodeStartFrames
            && track?.effectivePreRollFrames == newTrack.effectivePreRollFrames
            && track?.audioRouting == newTrack.audioRouting
        if sameConfiguration, preparedFile != nil || isPreparing {
            track = newTrack
            return
        }
        let previousFrame = currentFrame()
        let savedPosition: Int64
        if sameMedia, previousFrame > 0, let previousRate = track?.rate {
            // Keep the same musical position when the programmer changes fps.
            savedPosition = newTrack.rate.frames(forSeconds: previousRate.seconds(forFrames: previousFrame))
        } else {
            // Enabling pre-roll at the beginning prepares the full lead-in.
            savedPosition = newTrack.firstPlayableFrame
        }
        pause()
        invalidatePreparedAudio()
        track = newTrack
        sourceURL = url
        positionFrame = min(newTrack.durationFrames, max(newTrack.firstPlayableFrame, savedPosition))
        errorMessage = nil
        if newTrack.isVideo, let url {
            if !sameMedia { player.replaceCurrentItem(with: AVPlayerItem(url: url)) }
        } else {
            player.replaceCurrentItem(with: nil)
        }
        player.isMuted = true
        seekVideo(to: positionFrame, resume: false)
        guard let url else {
            errorMessage = "The media file is unavailable. Import it again to prepare this track."
            return
        }
        prepare(track: newTrack, url: url)
    }

    /// Reads actual hardware. A route change never starts audio or silently
    /// remaps a saved LTC feed to the phone's speakers.
    func refreshRoute() {
        let previous = preparedRouteKey
        readRoute()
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
        if isPlaying { pause(); return }
        guard !isPreparing else { return }
        guard !isInterrupted else {
            errorMessage = "Audio is temporarily unavailable. Finish the interruption, then tap Play."
            return
        }
        guard let track, sourceURL != nil else {
            errorMessage = "Import media before starting playback."
            return
        }
        guard preparedFile != nil else {
            prepareCurrentTrack()
            return
        }
        readRoute()
        guard preparedRouteKey == routeKey else {
            pause()
            invalidatePreparedAudio()
            errorMessage = "The output device changed. Review the audio routing, then prepare the track again."
            return
        }
        guard !routesLTC(track) || canOutputLTC else {
            errorMessage = ltcRouteProblem
            return
        }
        if positionFrame >= track.durationFrames { positionFrame = track.firstPlayableFrame }
        beginPlayback()
    }

    func pause() {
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
        pause()
        seek(to: track?.firstPlayableFrame ?? 0)
    }

    func seek(to frame: Int64) {
        guard let track else { positionFrame = 0; return }
        let target = min(track.durationFrames, max(track.firstPlayableFrame, frame))
        let shouldResume = isPlaying
        pause()
        positionFrame = target
        seekVideo(to: target, resume: false)
        if shouldResume && target < track.durationFrames { beginPlayback() }
    }

    func step(frames: Int64) {
        pause()
        let (sum, overflow) = currentFrame().addingReportingOverflow(frames)
        seek(to: overflow ? (frames > 0 ? (track?.durationFrames ?? 0) : (track?.firstPlayableFrame ?? 0)) : sum)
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
        sampleRate = session.sampleRate
        let wired: Set<AVAudioSession.Port> = [.headphones, .usbAudio, .HDMI, .lineOut]
        canOutputLTC = !outputs.isEmpty && outputs.allSatisfy { wired.contains($0.portType) }
            && outputChannelCount > 0 && !UIAccessibility.isMonoAudioEnabled
        routeDescription = "\(outputChannelCount) output channels · \(Int(sampleRate.rounded())) Hz"
    }

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [])
        try? session.setPreferredSampleRate(48_000)
        try session.setActive(true)
        let maximumChannels = session.maximumOutputNumberOfChannels
        if maximumChannels > 0, maximumChannels <= 64 {
            try? session.setPreferredOutputNumberOfChannels(maximumChannels)
        }
        readRoute()
    }

    private func prepare(track: ShowTrack, url: URL) {
        preparationGeneration += 1
        let generation = preparationGeneration
        isPreparing = true
        isPrepared = false
        preparationProgress = 0
        preparationTask = Task { [weak self] in
            guard let self else { return }
            do {
                try self.configureSession()
                guard self.outputChannelCount > 0 else { throw AudioRenderError.invalidFormat }
                guard !self.routesLTC(track) || self.canOutputLTC else {
                    throw PlaybackError.route(self.ltcRouteProblem)
                }
                guard track.audioRouting.channels.count <= self.outputChannelCount else {
                    throw AudioRenderError.outputChannelsUnavailable
                }
                let expectedRouteKey = self.routeKey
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
                    try? FileManager.default.removeItem(at: result.url)
                    if self.preparationGeneration == generation {
                        self.isPreparing = false
                        self.errorMessage = "The audio output changed during preparation. Review routing and prepare the track again."
                    }
                    return
                }
                do {
                    try self.installPreparedAudio(result, expectedRouteKey: expectedRouteKey)
                } catch {
                    try? FileManager.default.removeItem(at: result.url)
                    throw error
                }
                self.isPreparing = false
                self.isPrepared = true
                self.preparationProgress = 1
            } catch is CancellationError {
                if self.preparationGeneration == generation { self.isPreparing = false }
            } catch {
                guard self.preparationGeneration == generation else { return }
                self.isPreparing = false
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
                self.errorMessage = "The audio hardware configuration changed. Prepare the track again before playback."
            }
        }
    }

    private func beginPlayback() {
        guard let track, let preparedAudio, let file = preparedFile,
              let engine, let audioNode, !isPreparing, !isInterrupted else { return }
        guard preparedRouteKey == routeKey else {
            errorMessage = "The output changed. Prepare the track for the current device."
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
                    self.videoHasStarted = false
                }
            }
            segmentStart += Int64(count)
        }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            readRoute()
            guard preparedRouteKey == routeKey else {
                throw PlaybackError.route("The audio route changed while starting. Review routing and prepare the track again.")
            }
            if !engine.isRunning { try engine.start() }
            audioNode.play()
            isPlaying = true
            seekVideo(to: positionFrame, resume: positionFrame >= 0)
        } catch {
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
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.readRoute()
                guard let key = self.preparedRouteKey, key != self.routeKey else { return }
                self.pause()
                self.invalidatePreparedAudio()
                self.errorMessage = "The audio output changed. Playback stopped. Review channel routing and prepare the track again."
            }
        })
        notifications.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let kind = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            Task { @MainActor in
                guard let self else { return }
                self.pause()
                self.isInterrupted = kind == .began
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
                self.errorMessage = "Audio services restarted. Prepare the track again before playback."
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
                self.errorMessage = "The system Mono Audio setting changed. Review routing before playback."
            }
        })
        notifications.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.pause() } })
    }
}

private enum PlaybackError: LocalizedError {
    case route(String)
    var errorDescription: String? {
        switch self { case .route(let message): return message }
    }
}
