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

    func testCustomSixOutputDACPatchUsesSelectedJacksOnly() async throws {
        let rate = 48_000
        let url = try source(rate: rate) { channel, _ in channel == 0 ? 0.125 : 0.5 }
        let patch = AudioRouting(channels: [.mute, .audioRight, .mute, .audioLeft, .ltc, .mute],
                                 musicGain: 0.5, ltcGain: 0.3)
        let track = ShowTrack(rate: .fps30, durationFrames: 30, timecodeStartFrames: 108_000, audioRouting: patch)
        let pcm = try await rendered(track, from: url, rate: rate)
        for index in [0, 2, 5] { checkSamples(pcm[index], "Muted jack \(index + 1)") { _ in 0 } }
        checkSamples(pcm[1], "Right on output 2") { _ in 0.25 }
        checkSamples(pcm[3], "Left on output 4") { _ in 0.0625 }
        XCTAssertTrue(pcm[4].contains { $0 > 0.29 } && pcm[4].contains { $0 < -0.29 })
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

    func test25FPSPreRollDecodesFrom00595700AndMusicStartsAt01000000() async throws {
        let hz = 48_000
        let fps = 25
        let samplesPerFrame = hz / fps
        let musicStart = try Timecode.parse("01:00:00:00", rate: .fps25)
        let input = try source(rate: hz, channels: 1) { _, _ in 0.5 }
        let track = ShowTrack(rate: .fps25, durationFrames: 25, timecodeStartFrames: musicStart,
            audioRouting: AudioRouting(channels: [.audioMono, .ltc], musicGain: 0.5, ltcGain: 0.25),
            preRollEnabled: true, preRollFrames: 75)
        let pcm = try await rendered(track, from: input, rate: hz)
        let music = pcm[0], ltc = pcm[1]
        checkSamples(music, "Music onset at sample 144000") { $0 < 144_000 ? 0 : 0.25 }
        XCTAssertEqual(music.count, 4 * hz)
        guard ltc.count == 4 * hz else { return XCTFail("Expected 100 complete LTC frames") }

        // Decode the transmitted biphase waveform independently of the encoder.
        // At 48 kHz and 25 fps each bit spans 24 samples. A mid-bit polarity
        // change represents a one. Sample each half-bit away from its edges.
        let samplesPerBit = samplesPerFrame / 80
        for frame in 0..<100 {
            let firstSample = frame * samplesPerFrame
            let bits = (0..<80).map { bit -> Int in
                let start = firstSample + bit * samplesPerBit
                let first = ltc[start + samplesPerBit / 4]
                let second = ltc[start + 3 * samplesPerBit / 4]
                return first.sign == second.sign ? 0 : 1
            }
            XCTAssertEqual(Array(bits[64..<80]), [0,0,1,1,1,1,1,1,1,1,1,1,1,1,0,1])
            XCTAssertEqual(bits[10], 0, "Non-drop-frame flag")
            // The frame boundary must coincide with this sample, including the
            // frame that carries the first non-silent music sample.
            XCTAssertEqual(ltc[firstSample], 0, accuracy: 0.000_001)
            XCTAssertGreaterThan(abs(ltc[firstSample + 1]), 0)
            if firstSample > 0 {
                XCTAssertNotEqual(ltc[firstSample - 1].sign, ltc[firstSample + 1].sign)
            }
            func digit(_ offset: Int, width: Int) -> Int {
                (0..<width).reduce(0) { $0 + (bits[offset + $1] << $1) }
            }
            let ff = digit(0, width: 4) + 10 * digit(8, width: 2)
            let ss = digit(16, width: 4) + 10 * digit(24, width: 3)
            let mm = digit(32, width: 4) + 10 * digit(40, width: 3)
            let hh = digit(48, width: 4) + 10 * digit(56, width: 2)
            let elapsed = 3_597 * fps + frame  // Starts at 00:59:57:00.
            XCTAssertEqual([hh, mm, ss, ff],
                           [elapsed / (3600 * fps), elapsed / (60 * fps) % 60,
                            elapsed / fps % 60, elapsed % fps], "LTC at sample \(firstSample)")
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

    func testZoomedWaveformSeparatesTransientsAndPreservesSignedLevel() async throws {
        let input = try source(rate: 48_000, channels: 1) { _, sample in
            switch sample {
            case 12_048: return 0.625
            case 12_480: return -0.75
            case 18_000: return 1     // Exactly at the detail window's exclusive end.
            default: return 0
            }
        }
        let overview = try await WaveformAnalyzer.envelope(url: input, bins: 8)
        XCTAssertEqual(overview.peaks[2], WaveformPeak(minimum: -0.75, maximum: 0.625))
        let detail = try await WaveformAnalyzer.envelope(url: input, bins: 128, seconds: 0.25..<0.375)
        XCTAssertEqual(detail.range, 0.25..<0.375)
        XCTAssertEqual(detail.peaks.count, 128)
        XCTAssertEqual(detail.peaks[1], WaveformPeak(minimum: 0, maximum: 0.625))
        XCTAssertEqual(detail.peaks[10], WaveformPeak(minimum: -0.75, maximum: 0))
        XCTAssertEqual(detail.peak(from: 0.27, to: 0.375), .silence)
        XCTAssertEqual(detail.peak(from: 0.25, to: 0.375), overview.peaks[2])
        XCTAssertNil(detail.peak(from: 0.375, to: 0.5))
        XCTAssertNil(detail.peak(from: -.infinity, to: 0))
    }

    func testWaveformWindowsIsolateStripeAndKeepOppositeStereoPolarity() async throws {
        let stereo = try source(rate: 48_000) { channel, _ in channel == 0 ? 0.875 : -0.25 }
        let interval = 0.3..<0.35
        let all = try await WaveformAnalyzer.envelope(url: stereo, bins: 48, seconds: interval)
        XCTAssertEqual(all.peaks, Array(repeating: WaveformPeak(minimum: -0.25, maximum: 0.875), count: 48))
        let leftStripe = try await WaveformAnalyzer.envelope(url: stereo, bins: 48, seconds: interval, stripe: .left)
        XCTAssertEqual(leftStripe.peaks, Array(repeating: WaveformPeak(minimum: -0.25, maximum: -0.25), count: 48))
        let rightStripe = try await WaveformAnalyzer.envelope(url: stereo, bins: 48, seconds: interval, stripe: .right)
        XCTAssertEqual(rightStripe.peaks, Array(repeating: WaveformPeak(minimum: 0.875, maximum: 0.875), count: 48))
        let onlyLTC = try await WaveformAnalyzer.envelope(url: stereo, bins: 48, seconds: interval, stripe: .left,
                                                         isolatesAllMusic: true)
        XCTAssertEqual(onlyLTC.peaks, Array(repeating: .silence, count: 48))
    }

    func testCompressedAudioWaveformReadsTheRequestedMediaWindow() async throws {
        let sourceURL = try source(rate: 48_000, channels: 1) { _, sample in
            sample < 24_000 ? 0 : 0.5 * sinf(Float(sample) * 2 * .pi * 440 / 48_000)
        }
        let sourceFile = try AVAudioFile(forReading: sourceURL)
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: sourceFile.processingFormat,
                                                frameCapacity: AVAudioFrameCount(sourceFile.length)))
        try sourceFile.read(into: pcm)
        let compressed = directory.appendingPathComponent("Waveform detail.m4a")
        do {
            let output = try AVAudioFile(forWriting: compressed, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128_000
            ])
            try output.write(from: pcm)
        }
        let quiet = try await WaveformAnalyzer.envelope(url: compressed, bins: 32, seconds: 0.10..<0.20)
        let loud = try await WaveformAnalyzer.envelope(url: compressed, bins: 32, seconds: 0.65..<0.85)
        let quietPeak = try XCTUnwrap(quiet.peak(from: 0.10, to: 0.20))
        let loudPeak = try XCTUnwrap(loud.peak(from: 0.65, to: 0.85))
        XCTAssertLessThan(max(abs(quietPeak.minimum), abs(quietPeak.maximum)), 0.02)
        XCTAssertLessThan(loudPeak.minimum, -0.35)
        XCTAssertGreaterThan(loudPeak.maximum, 0.35)
    }

    func testWaveformBoundsRequestsToMediaAndCapsDetailStorage() async throws {
        let input = try source(rate: 48_000, channels: 1) { _, _ in 0.25 }
        let excessive = try await WaveformAnalyzer.envelope(url: input, bins: .max, seconds: -1..<2)
        XCTAssertEqual(excessive.range, 0..<1)
        XCTAssertEqual(excessive.peaks.count, 16_384)
        let clipped = try await WaveformAnalyzer.envelope(url: input, bins: 16_000, seconds: 0.875..<5)
        XCTAssertEqual(clipped.range, 0.875..<1)
        XCTAssertEqual(clipped.peaks.count, 6_000)   // One native sample per bin at maximum detail.
        XCTAssertTrue(clipped.peaks.allSatisfy { $0 == WaveformPeak(minimum: 0.25, maximum: 0.25) })
        let outside = try await WaveformAnalyzer.envelope(url: input, bins: 64, seconds: 1..<1.5)
        XCTAssertTrue(outside.peaks.isEmpty)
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
        try store.createProject(named: "Import fixture")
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
    func testCreateMarkRetagAndDeleteCustomCueThroughStore() throws {
        let projectFolder = directory.appendingPathComponent("TagProject")
        try FileManager.default.createDirectory(at: projectFolder, withIntermediateDirectories: true)
        try JSONEncoder().encode(ShowProject.demo()).write(to: projectFolder.appendingPathComponent("project.json"))
        let store = AppStore(projectDirectory: projectFolder)
        let tag = try XCTUnwrap(store.addCustomTag(named: "Followspots"))
        let other = try XCTUnwrap(store.addCustomTag(named: "Lasers"))
        var cue = try XCTUnwrap(store.addCue(tag: tag, frame: 37))
        XCTAssertEqual(cue.frame, 37)
        XCTAssertEqual(store.project.tag(for: cue), tag)
        cue.assign(tag: other)
        store.updateCue(cue)
        let reopened = AppStore(projectDirectory: projectFolder)
        let restored = try XCTUnwrap(reopened.selectedTrack?.sortedCues.first { $0.tagID == other.id })
        XCTAssertEqual(restored.id, cue.id)
        XCTAssertEqual(restored.frame, 37)
        XCTAssertEqual(reopened.project.customTags, [tag, other])
        let export = try reopened.exportCSV()
        defer { try? FileManager.default.removeItem(at: export) }
        let csv = try String(contentsOf: export, encoding: .utf8)
        XCTAssertTrue(csv.contains("\"01:00:01:07\",\"9\",\"Lasers\",\"Followspots cue\""))
        reopened.deleteCue(cue.id)
        let afterDelete = AppStore(projectDirectory: projectFolder)
        XCTAssertFalse(try XCTUnwrap(afterDelete.selectedTrack).cues.contains { $0.id == cue.id })
        XCTAssertEqual(afterDelete.project.customTags, [tag, other])
    }

    @MainActor
    func testRenameOneCuePreservesSyncedFieldsSiblingAndSharedTagOnRelaunch() throws {
        let cue = Cue(number: "1", label: "Wash", frame: 2)
        let sibling = Cue(number: "2", label: "Wash", frame: 3)
        let track = ShowTrack(durationFrames: 100, cues: [cue, sibling])
        let project = ShowProject(tracks: [track])
        let store = AppStore(projectDirectory: directory)
        try store.cacheProject(project)
        try store.openProject(project.id)
        let target = CueLabelRename(id: cue.id, projectID: project.id, trackID: track.id, originalLabel: cue.label)
        var synced = cue
        synced.number = "1.3"
        synced.frame = 24
        synced.note = "New focus"
        store.updateCue(synced)

        let current = target.currentCue(in: store.project, selectedTrackID: store.selectedTrackID)
        let renamed = try XCTUnwrap(target.renamed(current, to: "  Rooftop wash  "))
        store.updateCue(renamed)
        let reopened = AppStore(projectDirectory: directory)
        var expected = synced
        expected.label = "Rooftop wash"
        XCTAssertEqual(reopened.selectedTrack?.cues, [expected, sibling])
        XCTAssertEqual(reopened.project.availableTags, project.availableTags)
    }

    func testCueRenameRejectsStaleSelectionAndHonorsImportedLabelCells() throws {
        let cue = Cue(label: "Wash")
        let track = ShowTrack(cues: [cue])
        let project = ShowProject(tracks: [track])
        let target = CueLabelRename(id: cue.id, projectID: project.id, trackID: track.id, originalLabel: cue.label)
        XCTAssertNil(target.currentCue(in: ShowProject(tracks: [track]), selectedTrackID: track.id))
        XCTAssertNil(target.currentCue(in: project, selectedTrackID: UUID()))
        XCTAssertNil(target.currentCue(in: project, selectedTrackID: nil))
        XCTAssertNil(target.renamed(nil, to: "New"))
        XCTAssertNil(target.renamed(cue, to: "  "))
        XCTAssertNil(target.renamed(cue, to: cue.label))
        var changed = cue
        changed.label = "Concurrent label"
        XCTAssertNil(target.renamed(changed, to: "New"))
        var imported = cue
        imported.cuePointsCSV = CuePointsCueMetadata(extras: ["Fade": "3"], originalType: "Lighting",
                                                     importedTag: CueTag(kind: .lighting))
        let blank = try XCTUnwrap(target.renamed(imported, to: ""))
        XCTAssertEqual(blank.label, "")
        XCTAssertEqual(blank.cuePointsCSV, imported.cuePointsCSV)
        XCTAssertEqual(target.renamed(imported, to: "  new  ")?.label, "  new  ")
    }

    @MainActor
    func testImportPlayAndSeekReferenceVideoWithSilentAudio() async throws {
        let movie = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Reference", withExtension: "mp4"))
        let store = AppStore(projectDirectory: directory.appendingPathComponent("VideoProject"))
        try store.createProject(named: "Import fixture")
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
        let item = try XCTUnwrap(controller.player.currentItem)
        XCTAssertTrue(controller.player.isMuted)
        let readyDeadline = ContinuousClock.now + .seconds(15)
        while (controller.isPreparing || item.status == .unknown) && ContinuousClock.now < readyDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(item.status, .readyToPlay, item.error?.localizedDescription ?? "Video failed to load")
        XCTAssertTrue(controller.isPrepared, controller.errorMessage ?? "Audio preparation timed out")
        controller.toggle()
        XCTAssertTrue(controller.isPlaying, controller.errorMessage ?? "Transport did not start")
        let playDeadline = ContinuousClock.now + .seconds(5)
        var videoAdvanced = false
        while controller.isPlaying && ContinuousClock.now < playDeadline {
            if controller.player.rate > 0 && controller.player.currentTime().seconds >= 0.1 {
                videoAdvanced = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(videoAdvanced, "Muted reference player must advance from the start of the movie")
        XCTAssertTrue(controller.player.isMuted)
        controller.pause()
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
