import AVFoundation
import XCTest
@testable import CueCode

final class MediaSignalAnalyzerTests: XCTestCase {
    func testWAVImportDetectsDelayedRightStripeWithoutDownmixing() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("synthetic.wav")
        let rate = 48_000
        let frames = 2 * rate
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = buffer.frameCapacity
        let data = try XCTUnwrap(buffer.floatChannelData)
        for frame in 0..<frames {
            data[0][frame] = Float(0.25 * sin(2 * Double.pi * 440 * Double(frame) / Double(rate)))
            data[1][frame] = 0
        }
        cc_ltc_render(data[1] + rate, rate, 0, Int32(rate), 25, 90_025, 0.01)
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings)
            try file.write(from: buffer)
        }
        let analysis = try await MediaSignalAnalyzer.analyze(url: url)
        XCTAssertEqual(analysis.activeChannels, [true, true])
        XCTAssertEqual(analysis.ltcChannels, [1])
        let stripe = try XCTUnwrap(analysis.detections[1])
        XCTAssertEqual(stripe.rate, .fps25)
        XCTAssertEqual(stripe.firstFrame - Int64((stripe.startSeconds * 25).rounded()), 90_000)
    }
}
