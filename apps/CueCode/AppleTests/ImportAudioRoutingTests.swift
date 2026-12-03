import AVFoundation
import XCTest
@testable import CueCode

final class ImportAudioRoutingTests: XCTestCase {
    private let sampleRate = 48_000
    private let frames = 96_000
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func media(_ channels: [[Float]]) throws -> URL {
        let url = directory.appendingPathComponent(UUID().uuidString + ".caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate),
                                                 channels: AVAudioChannelCount(channels.count)))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = buffer.frameCapacity
        let output = try XCTUnwrap(buffer.floatChannelData)
        for (index, input) in channels.enumerated() {
            input.withUnsafeBufferPointer { output[index].update(from: $0.baseAddress!, count: frames) }
        }
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        try AVAudioFile(forWriting: url, settings: settings).write(from: buffer)
        return url
    }

    private var music: [Float] {
        (0..<frames).map { i in Float(0.4 * sin(Double(i) * 2 * .pi * 317 / Double(sampleRate))) }
    }

    private func stripe(start: Int64) -> [Float] {
        var samples = [Float](repeating: 0, count: frames)
        cc_ltc_render(&samples, frames, 0, Int32(sampleRate), 25, start, 0.7)
        return samples
    }

    private func output(_ track: ShowTrack, _ url: URL) async throws -> [[Float]] {
        let count = track.audioRouting.channels.count
        let rendered = try await AudioRenderService.render(track: track, sourceURL: url, sampleRate: Double(sampleRate),
                                                           outputChannelCount: count, outputDirectory: directory) { _ in }
        let file = try AVAudioFile(forReading: rendered.url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                    frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let data = try XCTUnwrap(buffer.floatChannelData)
        return (0..<count).map { Array(UnsafeBufferPointer(start: data[$0], count: Int(buffer.frameLength))) }
    }

    @MainActor
    func testImportedStripeOnEitherSideSetsClockAndPatchAndPersistsUserOverride() async throws {
        let project = directory.appendingPathComponent("project")
        let store = AppStore(projectDirectory: project)
        try store.createProject(named: "Routing fixture")
        let start = try Timecode.parse("23:59:59:22", rate: .fps25)
        let ltc = stripe(start: start)
        let song = music
        for side in 0...1 {
            let url = try media(side == 0 ? [ltc, song] : [song, ltc])
            await store.importMedia(url: url)
            XCTAssertNil(store.errorMessage)
            var track = try XCTUnwrap(store.selectedTrack)
            XCTAssertEqual(track.rate, .fps25)
            XCTAssertEqual(track.timecodeStartFrames, start)
            XCTAssertEqual(track.durationFrames, 50)
            XCTAssertEqual(track.audioRouting.sourceStripe, side == 0 ? .left : .right)
            XCTAssertEqual(track.audioRouting.channels, side == 0 ? [.ltc, .audioRight] : [.audioLeft, .ltc])
            XCTAssertFalse(track.audioRouting.generatorEnabled)
            let result = try await output(track, url)
            for i in stride(from: 1, to: frames, by: 191) {
                XCTAssertEqual(result[side][i], ltc[i] * track.audioRouting.ltcGain, accuracy: 0.00001)
                XCTAssertEqual(result[1 - side][i], song[i], accuracy: 0.00001)
            }
            track.audioRouting.channels = [.mute, .audioMono]
            store.updateTrack(track)
            let reopened = AppStore(projectDirectory: project)
            reopened.selectTrack(track.id)
            XCTAssertEqual(reopened.selectedTrack?.audioRouting, track.audioRouting)
        }
    }

    @MainActor
    func testImportedLTCWithAClockJumpRoutesTheStripeAndReturnsAnInlineNotice() async throws {
        let store = AppStore(projectDirectory: directory.appendingPathComponent("project"))
        try store.createProject(named: "Routing fixture")
        let first = stripe(start: 25 * 3_600)
        let second = stripe(start: 25 * 7_200)
        let discontinuous = Array(first.prefix(sampleRate)) + Array(second.prefix(sampleRate))
        let url = try media([music, discontinuous])
        let result = await store.importMedia(url: url)
        let imported = try XCTUnwrap(result)
        XCTAssertEqual(imported.track.audioRouting.sourceStripe, .right)
        XCTAssertEqual(imported.track.audioRouting.channels, [.audioLeft, .ltc])
        XCTAssertFalse(imported.track.audioRouting.generatorEnabled)
        XCTAssertEqual(imported.track.rate, .fps30)
        XCTAssertEqual(imported.track.timecodeStartFrames, 0)
        XCTAssertNotNil(imported.notice)
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testMusicWithoutLTCRetainsStereoOrSingleActiveJackAndMonoFeedsBoth() async throws {
        let store = AppStore(projectDirectory: directory.appendingPathComponent("project"))
        try store.createProject(named: "Routing fixture")
        let audio = music
        let quiet = [Float](repeating: 0, count: frames)
        let fixtures: [([[Float]], [OutputSignal])] = [
            ([audio, audio], [.audioLeft, .audioRight]), ([audio, quiet], [.audioLeft, .mute]),
            ([quiet, audio], [.mute, .audioRight]), ([audio], [.audioLeft, .audioRight])
        ]
        for (channels, expected) in fixtures {
            let url = try media(channels)
            await store.importMedia(url: url)
            XCTAssertNil(store.errorMessage)
            let track = try XCTUnwrap(store.selectedTrack)
            XCTAssertEqual(track.audioRouting.sourceStripe, .none)
            XCTAssertEqual(track.audioRouting.channels, expected)
            XCTAssertTrue(track.audioRouting.generatorEnabled)
            let result = try await output(track, url)
            for jack in 0..<2 {
                let original = channels[min(jack, channels.count - 1)]
                for i in stride(from: 1, to: frames, by: 379) {
                    XCTAssertEqual(result[jack][i], original[i], accuracy: 0.00001)
                }
            }
        }
    }

    @MainActor
    func testAllLTCSourcesHaveNoMusicWaveformOrMusicOutput() async throws {
        let store = AppStore(projectDirectory: directory.appendingPathComponent("project"))
        try store.createProject(named: "Routing fixture")
        let ltc = stripe(start: 25 * 3_600)
        for channels in [[ltc], [ltc, stripe(start: 25 * 7_200)]] {
            let url = try media(channels)
            await store.importMedia(url: url)
            var track = try XCTUnwrap(store.selectedTrack)
            XCTAssertEqual(track.audioRouting.sourceStripe, .left)
            XCTAssertEqual(track.audioRouting.timecodeOnlySource, channels.count == 1 ? .mono : .bothChannels)
            XCTAssertFalse(track.audioRouting.generatorEnabled)
            XCTAssertEqual(track.audioRouting.channels, channels.count == 1 ? [.ltc, .mute] : [.mute, .mute])
            let waveform = try await WaveformAnalyzer.samples(url: url, bins: 16, stripe: track.audioRouting.sourceStripe,
                                                              isolatesAllMusic: track.audioRouting.isolatesAllMusic)
            XCTAssertEqual(waveform, Array(repeating: 0, count: 16))
            track.audioRouting.channels = [.ltc, .audioMono]
            for index in channels.indices {
                track.audioRouting.selectSourceStripe(index == 0 ? .left : .right)
                let result = try await output(track, url)
                for i in stride(from: 1, to: frames, by: 379) {
                    XCTAssertEqual(result[0][i], channels[index][i] * track.audioRouting.ltcGain, accuracy: 0.00001)
                    XCTAssertEqual(result[1][i], 0)
                }
            }
        }
    }
}
