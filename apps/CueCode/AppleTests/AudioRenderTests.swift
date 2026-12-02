import AVFoundation
import XCTest
@testable import CueCode

final class AudioRenderTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    // Write real stereo/mono audio. No mock decoder or alternate routing code.
    private func source(rate: Int, channels: Int = 2,
                        sample: (Int, Int) -> Float) throws -> URL {
        let url = directory.appendingPathComponent(UUID().uuidString + ".caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(rate),
                                                 channels: AVAudioChannelCount(channels)))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate)))
        pcm.frameLength = pcm.frameCapacity
        let data = try XCTUnwrap(pcm.floatChannelData)
        for c in 0..<channels {
            for i in 0..<rate { data[c][i] = sample(c, i) }
        }
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let file = try AVAudioFile(forWriting: url, settings: settings)
        try file.write(from: pcm)
        return url
    }

    private func rendered(_ track: ShowTrack, from url: URL, rate: Int = 48_000,
                          outputs: Int? = nil) async throws -> [[Float]] {
        let count = outputs ?? track.audioRouting.channels.count
        let result = try await AudioRenderService.render(track: track, sourceURL: url,
            sampleRate: Double(rate), outputChannelCount: count, outputDirectory: directory) { _ in }
        let file = try AVAudioFile(forReading: result.url)
        XCTAssertEqual(file.length, result.sampleCount)
        XCTAssertEqual(file.processingFormat.channelCount, AVAudioChannelCount(count))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: pcm)
        let data = try XCTUnwrap(pcm.floatChannelData)
        return (0..<count).map { Array(UnsafeBufferPointer(start: data[$0], count: Int(pcm.frameLength))) }
    }

    private func checkSamples(_ signal: [Float], _ message: String = "",
                              file: StaticString = #filePath, line: UInt = #line,
                              expected: (Int) -> Float) {
        if let i = signal.indices.first(where: { abs(signal[$0] - expected($0)) > 0.000_01 || !signal[$0].isFinite }) {
            XCTFail("\(message) sample \(i): got \(signal[i]), expected \(expected(i))", file: file, line: line)
        }
    }

    func testMusicStartsOnTheSpecifiedLTCFrameAtEveryRateAndPreRoll() async throws {
        for hz in [44_100, 48_000] {
            let input = try source(rate: hz, channels: 1) { _, _ in 0.5 }
            for rate in FrameRate.allCases {
                let fps = rate.nominalFPS
                for seconds in 0...3 {
                    let start = try Timecode.parse("00:00:00:07", rate: rate)
                    let track = ShowTrack(rate: rate, durationFrames: Int64(fps), timecodeStartFrames: start,
                        audioRouting: AudioRouting(channels: [.audioMono, .ltc], musicGain: 0.5, ltcGain: 0.25),
                        preRollEnabled: true, preRollFrames: Int64(seconds * fps))
                    let pcm = try await rendered(track, from: input, rate: hz)
                    let sampleCount = hz * (1 + seconds)
                    XCTAssertEqual(pcm[0].count, sampleCount)
                    let context = "\(fps) fps, \(hz) Hz, \(seconds)s"
                    checkSamples(pcm[0], context) { $0 < seconds * hz ? 0 : 0.25 }
                    var reference = Array(repeating: Float.zero, count: sampleCount)
                    cc_ltc_render(&reference, sampleCount, 0, Int32(hz), Int32(fps),
                                  start - Int64(fps * seconds), 0.25)
                    checkSamples(pcm[1], context) { reference[$0] }
                }
            }
        }
    }

    func testAllAssignmentsAndBothStripeSidesWithAndWithoutGeneratorOverride() async throws {
        let input = try source(rate: 48_000) { channel, _ in channel == 0 ? 0.75 : -0.25 }
        var track = ShowTrack(durationFrames: 30, audioRouting: AudioRouting(
            channels: [.audioLeft, .audioRight, .audioMono, .ltc, .mute], musicGain: 0.5, ltcGain: 0.25))
        for stripe in StripedChannel.allCases {
            track.audioRouting.selectSourceStripe(stripe)
            if stripe != .none { XCTAssertFalse(track.audioRouting.generatorEnabled) }
            for generated in [false, true] {
                track.audioRouting.generatorEnabled = generated
                let pcm = try await rendered(track, from: input, outputs: 6)
                let left: Float = stripe == .left ? -0.25 : 0.75
                let right: Float = stripe == .right ? 0.75 : -0.25
                checkSamples(pcm[0]) { _ in left * 0.5 }
                checkSamples(pcm[1]) { _ in right * 0.5 }
                checkSamples(pcm[2]) { _ in (left + right) * 0.25 }
                if generated {
                    var reference = Array(repeating: Float.zero, count: pcm[3].count)
                    let count = reference.count
                    cc_ltc_render(&reference, count, 0, 48_000, 30, 0, 0.25)
                    checkSamples(pcm[3]) { reference[$0] }
                } else {
                    let recorded: Float = stripe == .left ? 0.75 : stripe == .right ? -0.25 : 0
                    checkSamples(pcm[3]) { _ in recorded * 0.25 }
                }
                checkSamples(pcm[4]) { _ in 0 }
                checkSamples(pcm[5]) { _ in 0 }
            }
        }
    }

    func testWaveformExcludesDeclaredStripeAndSwitchesSides() async throws {
        for stripe in [StripedChannel.left, .right] {
            let stripeIndex = stripe == .left ? 0 : 1
            let input = try source(rate: 48_000) { channel, i in
                channel == stripeIndex ? 0.75 : (i < 24_000 ? 0 : 0.25)
            }
            let waveform = try await WaveformAnalyzer.samples(url: input, bins: 2, stripe: stripe)
            XCTAssertEqual(waveform, [0, 1])
        }
    }

    func testMonoStripeAndMissingOutputAreRejectedBeforePlayback() async throws {
        let input = try source(rate: 48_000, channels: 1) { _, _ in 0.5 }
        var track = ShowTrack(durationFrames: 30, audioRouting: .tcRight)
        track.audioRouting.selectSourceStripe(.right)
        do {
            _ = try await rendered(track, from: input)
            XCTFail("A mono file cannot supply separate music and a recorded stripe")
        } catch AudioRenderError.stripeNeedsStereo {}
        do {
            _ = try await rendered(track, from: input, outputs: 1)
            XCTFail("A two-output routing cannot be folded down to one")
        } catch AudioRenderError.outputChannelsUnavailable {}
    }

    @MainActor
    func testImportMarkEditReopenAndExportWithRecordedTimecode() async throws {
        let url = try source(rate: 48_000) { channel, _ in channel == 0 ? 0.25 : 0.75 }
        let projectDirectory = directory.appendingPathComponent("TestProject")
        let store = AppStore(projectDirectory: projectDirectory)
        await store.importMedia(url: url)
        XCTAssertNil(store.errorMessage)
        var track = try XCTUnwrap(store.selectedTrack)
        XCTAssertNotEqual(track.mediaFilename, "Practice.wav")
        XCTAssertFalse(track.isVideo)
        let copiedMedia = try XCTUnwrap(store.mediaURL(for: track))
        XCTAssertNotEqual(copiedMedia, url)
        XCTAssertEqual(try Data(contentsOf: copiedMedia), try Data(contentsOf: url))
        track.timecodeStartFrames = try Timecode.parse("01:02:03:04", rate: track.rate)
        track.preRollEnabled = true
        track.preRollFrames = 60
        store.updateTrack(track)
        var cue = try XCTUnwrap(store.addCue(kind: .lighting, frame: -30))
        cue.label = "Downstage special"
        cue.note = "Warm white"
        store.updateCue(cue)
        track = try XCTUnwrap(store.selectedTrack)
        track.audioRouting.selectSourceStripe(.right)
        store.updateTrack(track)
        XCTAssertNil(store.errorMessage)

        let reopened = AppStore(projectDirectory: projectDirectory)
        reopened.selectTrack(track.id)
        let restored = try XCTUnwrap(reopened.selectedTrack)
        XCTAssertEqual(restored.cues, [cue])
        XCTAssertFalse(restored.audioRouting.generatorEnabled)
        XCTAssertEqual(restored.firstPlayableFrame, 0)
        XCTAssertEqual(restored.timecodeStartFrames, track.timecodeStartFrames)
        let export = try reopened.exportCSV()
        defer { try? FileManager.default.removeItem(at: export) }
        let csv = try String(contentsOf: export, encoding: .utf8)
        XCTAssertTrue(csv.contains("\"01:02:02:04\",\"1\",\"Lighting\",\"Downstage special\",\"Warm white\""))
    }

    @MainActor
    func testImportAndSeekReferenceVideoWithSilentAudio() async throws {
        let movie = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Reference", withExtension: "mp4"))
        let store = AppStore(projectDirectory: directory.appendingPathComponent("VideoProject"))
        await store.importMedia(url: movie)
        XCTAssertNil(store.errorMessage)
        let track = try XCTUnwrap(store.selectedTrack)
        XCTAssertTrue(track.isVideo)
        let imported = try XCTUnwrap(store.mediaURL(for: track))
        let preview = try await AVAssetImageGenerator(asset: AVURLAsset(url: imported))
            .image(at: CMTime(value: 12, timescale: 30))
        XCTAssertEqual(preview.image.width, 64)
        let controller = PlaybackController()
        controller.load(track: track, url: imported)
        XCTAssertNotNil(controller.player.currentItem)
        XCTAssertTrue(controller.player.isMuted)
        controller.seek(to: 12)
        XCTAssertEqual(controller.positionFrame, 12)
        controller.step(frames: -1)
        XCTAssertEqual(controller.positionFrame, 11)
        let pcm = try await rendered(track, from: imported)
        XCTAssertFalse(pcm[0].isEmpty)
        checkSamples(pcm[0]) { _ in 0 }
        checkSamples(pcm[1]) { _ in 0 }
    }

    @MainActor
    func testTransportRunsFromPreparedSamplesThenPausesAndSteps() async throws {
        let input = try source(rate: 48_000, channels: 1) { _, _ in 0 }
        let track = ShowTrack(durationFrames: 30, preRollEnabled: true, preRollFrames: 30)
        let controller = PlaybackController()
        controller.load(track: track, url: input)
        let deadline = ContinuousClock.now + .seconds(15)
        while controller.isPreparing && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(controller.isPrepared, controller.errorMessage ?? "Audio preparation timed out")
        XCTAssertEqual(controller.currentFrame(), -30)
        controller.toggle()
        XCTAssertTrue(controller.isPlaying, controller.errorMessage ?? "Transport did not start")
        let startDeadline = ContinuousClock.now + .seconds(5)
        while controller.currentFrame() <= -30 && ContinuousClock.now < startDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        controller.pause()
        XCTAssertGreaterThan(controller.positionFrame, -30)
        let paused = controller.currentFrame()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(controller.currentFrame(), paused)
        controller.seek(to: 12)
        controller.step(frames: 1)
        XCTAssertEqual(controller.currentFrame(), 13)
        controller.stop()
        XCTAssertEqual(controller.currentFrame(), -30)
    }
}
