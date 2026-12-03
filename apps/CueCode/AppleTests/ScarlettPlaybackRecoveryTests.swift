import AVFoundation
import XCTest
@testable import CueCode

@MainActor
final class ScarlettPlaybackRecoveryTests: XCTestCase {
    // The simulator provides the audio engine. Notifications model the sequence
    // around a device change; they cannot select a physical USB interface.
    private func loadTrack(into controller: PlaybackController) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let rate = 48_000
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate)))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        samples.update(repeating: 0, count: rate)
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings)
            for _ in 0..<5 { try file.write(from: buffer) }
        }
        let routing = AudioRouting(channels: [.audioMono], generatorEnabled: false)
        let track = ShowTrack(rate: .fps30, durationFrames: 150, audioRouting: routing)
        controller.load(track: track, url: url)
        try await waitUntil { !controller.isPreparing }
        XCTAssertTrue(controller.isPrepared, controller.errorMessage ?? "Initial preparation failed")
    }

    private func waitUntil(_ predicate: () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(predicate(), "Timed out waiting for transport", file: file, line: line)
    }

    private func interrupt(_ controller: PlaybackController) async throws {
        controller.toggle()
        try await waitUntil { controller.isPlaying }
        postInterruption(.began)
        try await waitUntil { !controller.isPlaying }
    }

    private func postInterruption(_ type: AVAudioSession.InterruptionType) {
        var info = [AVAudioSessionInterruptionTypeKey: type.rawValue]
        if type == .ended {
            info[AVAudioSessionInterruptionOptionKey] = AVAudioSession.InterruptionOptions.shouldResume.rawValue
        }
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification,
                                        object: AVAudioSession.sharedInstance(), userInfo: info)
    }

    private func postDisconnect() {
        NotificationCenter.default.post(
            name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue]
        )
    }

    func testUserCanPlayAfterInterruptionBeganWithoutAnEndedNotification() async throws {
        let controller = PlaybackController()
        defer { controller.unload() }
        try await loadTrack(into: controller)
        controller.seek(to: 15)
        try await interrupt(controller)
        let paused = controller.currentFrame()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(controller.currentFrame(), paused)
        controller.toggle()
        try await waitUntil { controller.isPlaying }
        try await waitUntil { controller.currentFrame() > paused }
        XCTAssertNil(controller.errorMessage)
        let recovered = controller.currentFrame()
        postInterruption(.ended)
        try await waitUntil { controller.currentFrame() > recovered + 2 }
        XCTAssertTrue(controller.isPlaying, "An old end notification must not pause a later manual start")
    }

    func testActivationDeniedDuringInterruptionCanBeRetriedFromTheSameFrame() async throws {
        var denyActivation = false
        var attempts = 0
        let controller = PlaybackController(activateSession: {
            attempts += 1
            if denyActivation {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(AVAudioSession.ErrorCode.insufficientPriority.rawValue))
            }
            try AVAudioSession.sharedInstance().setActive(true)
        })
        defer { controller.unload() }
        try await loadTrack(into: controller)
        controller.seek(to: 24)
        try await interrupt(controller)
        let paused = controller.currentFrame()
        let beforeDenial = attempts
        denyActivation = true
        controller.toggle()
        try await waitUntil { !controller.isPreparing && controller.errorMessage != nil }
        XCTAssertGreaterThan(attempts, beforeDenial)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertEqual(controller.currentFrame(), paused)

        denyActivation = false
        controller.toggle()
        try await waitUntil { controller.isPlaying }
        XCTAssertNil(controller.errorMessage)
        try await waitUntil { controller.currentFrame() > paused }
    }

    func testHotUnplugStopsPlaybackAndOneExplicitPlayPreparesAndStarts() async throws {
        let controller = PlaybackController()
        defer { controller.unload() }
        try await loadTrack(into: controller)
        controller.seek(to: 21)
        controller.toggle()
        try await waitUntil { controller.isPlaying }
        postDisconnect()
        try await waitUntil { !controller.isPrepared && !controller.isPlaying }
        let stoppedFrame = controller.currentFrame()
        try await Task.sleep(for: .milliseconds(75))
        XCTAssertEqual(controller.currentFrame(), stoppedFrame)

        controller.toggle()
        try await waitUntil { controller.isPrepared && controller.isPlaying }
        try await waitUntil { controller.currentFrame() > stoppedFrame }
        XCTAssertNil(controller.errorMessage)
    }

    func testInterruptionDuringManualPreparationCancelsPendingPlayEvenWhenEndedRecommendsResume() async throws {
        let controller = PlaybackController()
        defer { controller.unload() }
        try await loadTrack(into: controller)
        postDisconnect()
        try await waitUntil { !controller.isPrepared }
        controller.toggle()
        XCTAssertTrue(controller.isPreparing)
        postInterruption(.began)
        try await waitUntil { !controller.isPreparing }
        postInterruption(.ended)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(controller.isPlaying)
        XCTAssertEqual(controller.currentFrame(), 0)

        controller.toggle()
        try await waitUntil { controller.isPlaying }
    }

    func testSecondDisconnectDuringPreparationRequiresANewPlay() async throws {
        let controller = PlaybackController()
        defer { controller.unload() }
        try await loadTrack(into: controller)
        postDisconnect()
        try await waitUntil { !controller.isPrepared }
        controller.toggle()
        XCTAssertTrue(controller.isPreparing)
        postDisconnect()
        try await waitUntil { !controller.isPreparing }
        XCTAssertFalse(controller.isPlaying)
        XCTAssertFalse(controller.isPrepared)
        controller.toggle()
        try await waitUntil { controller.isPlaying }
    }

    func testSecondTapCancelsQueuedPlaybackWhilePreparationMayFinish() async throws {
        let controller = PlaybackController()
        defer { controller.unload() }
        try await loadTrack(into: controller)
        controller.seek(to: 16)
        postDisconnect()
        try await waitUntil { !controller.isPrepared }
        controller.toggle()
        XCTAssertTrue(controller.isPreparing)
        controller.toggle()
        try await waitUntil { !controller.isPreparing }
        XCTAssertFalse(controller.isPlaying)
        XCTAssertEqual(controller.currentFrame(), 16)
        controller.toggle()
        try await waitUntil { controller.isPlaying }
    }

    func testSwitchToAnotherOutputBeforePreparationCompletesRequiresANewPlay() async throws {
        var ports = ["fixture-port-a"]
        let controller = PlaybackController(readOutputPortIDs: { ports })
        defer { controller.unload() }
        try await loadTrack(into: controller)
        controller.seek(to: 18)
        postDisconnect()
        try await waitUntil { !controller.isPrepared }
        controller.toggle()
        XCTAssertTrue(controller.isPreparing)
        ports = ["fixture-port-b"]
        try await waitUntil { !controller.isPreparing }
        XCTAssertFalse(controller.isPlaying)
        XCTAssertEqual(controller.currentFrame(), 18)
        XCTAssertNotNil(controller.errorMessage)

        controller.toggle()
        try await waitUntil { controller.isPlaying }
        try await waitUntil { controller.currentFrame() > 18 }
        XCTAssertNil(controller.errorMessage)
    }

    func testSwitchToAnotherOutputDuringSessionReactivationRequiresANewPlay() async throws {
        var ports = ["fixture-port-a"]
        var changePortOnActivation = false
        let controller = PlaybackController(activateSession: {
            try AVAudioSession.sharedInstance().setActive(true)
            if changePortOnActivation {
                changePortOnActivation = false
                ports = ["fixture-port-b"]
            }
        }, readOutputPortIDs: { ports })
        defer { controller.unload() }
        try await loadTrack(into: controller)
        controller.seek(to: 14)
        try await interrupt(controller)
        let paused = controller.currentFrame()
        changePortOnActivation = true
        controller.toggle()
        XCTAssertFalse(controller.isPlaying)
        XCTAssertEqual(controller.currentFrame(), paused)
        XCTAssertNotNil(controller.errorMessage)

        controller.toggle()
        try await waitUntil { controller.isPlaying }
        try await waitUntil { controller.currentFrame() > paused }
        XCTAssertNil(controller.errorMessage)
    }
}
