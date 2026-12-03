import XCTest
@testable import CueCodeCore

final class ImportClockTests: XCTestCase {
    func testDelayedLTCWordMapsBackThroughMidnight() {
        let detected = LTCDetection(rate: .fps25, firstFrame: 5, startSeconds: 1.2 + 1.0 / 48_000)
        let analysis = MediaSignalAnalysis(activeChannels: [true, true], detections: [nil, detected])
        XCTAssertEqual(analysis.importClock?.rate, .fps25)
        XCTAssertEqual(analysis.importClock?.startFrame, FrameRate.fps25.framesPerDay - 25)
    }

    func testUnconfirmedRateAndCompetingClocksNeverSetATimeline() {
        let unsupported = LTCDetection(rate: nil, firstFrame: 121, startSeconds: 0.1)
        let analysis = MediaSignalAnalysis(activeChannels: [true, false], detections: [unsupported, nil])
        XCTAssertNil(analysis.importClock)
        XCTAssertFalse(analysis.importRouting.generatorEnabled)
        XCTAssertEqual(analysis.importRouting.channels, [.ltc, .mute])
        let regular = LTCDetection(rate: .fps30, firstFrame: 108_000, startSeconds: 0)
        let competing = MediaSignalAnalysis(activeChannels: [true, true], detections: [regular, unsupported])
        XCTAssertNil(competing.importClock)
        XCTAssertEqual(competing.importRouting.channels, [.mute, .mute])
    }

    func testChoosingEitherClockKeepsBothDetectedStripesOutOfSavedMusicPatch() throws {
        let lock = LTCDetection(rate: .fps25, firstFrame: 100, startSeconds: 0)
        let measured = MediaSignalAnalysis(activeChannels: [true, true], detections: [lock, lock])
        var routing = try JSONDecoder().decode(AudioRouting.self, from: JSONEncoder().encode(measured.importRouting))
        XCTAssertEqual(StripedChannel.allCases, [.none, .left, .right])
        for side in [StripedChannel.left, .right] {
            routing.selectSourceStripe(side)
            XCTAssertTrue(routing.isolatesAllMusic)
            XCTAssertEqual(routing.sourceLTCChannel, side == .left ? 0 : 1)
        }
        routing.selectSourceStripe(.none)
        XCTAssertFalse(routing.isolatesAllMusic)
    }
}
