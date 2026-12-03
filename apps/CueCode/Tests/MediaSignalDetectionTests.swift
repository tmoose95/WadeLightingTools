import XCTest
@testable import CueCodeCore
import CueCodeLTC

final class MediaSignalDetectionTests: XCTestCase {
    private func stripe(rate: FrameRate, hz: Int, seconds: Int = 2, level: Float = 0.1,
                        address: Int64 = 90_000) -> [Float] {
        let count = hz * seconds
        var result = Array(repeating: Float.zero, count: count)
        cc_ltc_render(&result, count, 0, Int32(hz), Int32(rate.nominalFPS), address, level)
        return result
    }

    private func feed(_ detector: MediaSignalDetector, _ channels: [[Float]], start: Int64 = 0) {
        let frames = channels[0].count
        for i in stride(from: 0, to: frames, by: 973) {
            let end = min(frames, i + 973)
            var block = [Float]()
            block.reserveCapacity((end - i) * channels.count)
            for sample in i..<end {
                for channel in channels { block.append(channel[sample]) }
            }
            detector.append(interleaved: block, startSample: start + Int64(i))
        }
    }

    func testQuietDelayedLeftAndRightStripesAcrossRatesAndMidnight() throws {
        for hz in [24_000, 44_100] {
            for (side, rate) in FrameRate.allCases.enumerated() {
                let detector = MediaSignalDetector(sampleRate: Double(hz), channelCount: 2)
                let zero = [Float](repeating: 0, count: hz)
                feed(detector, [zero, zero])
                let start = rate.framesPerDay - 8
                let tc = stripe(rate: rate, hz: hz, level: 0.0003, address: start)
                let music = tc.indices.map { Float(0.3 * sin(Double($0) * 0.1)) }
                let index = side % 2
                feed(detector, index == 0 ? [tc, music] : [music, tc], start: Int64(hz))
                let result = detector.analysis
                XCTAssertEqual(result.activeChannels, [true, true])
                XCTAssertEqual(result.ltcChannels, [index])
                let lock = try XCTUnwrap(result.detections[index])
                XCTAssertEqual(lock.rate, rate)
                let elapsed = Int64(((lock.startSeconds - 1) * rate.framesPerSecond).rounded())
                XCTAssertEqual(lock.firstFrame, (start + elapsed) % rate.framesPerDay)
            }
        }
    }

    func testMusicSilenceClicksAndRepeatedWordsDoNotBecomeTimecode() {
        let hz = 24_000
        let detector = MediaSignalDetector(sampleRate: Double(hz), channelCount: 2)
        var silent = [Float](repeating: 0, count: hz)
        silent[100] = 1
        let tone = (0..<hz).map { Float(sin(2 * Double.pi * 2000 * Double($0) / Double(hz))) }
        feed(detector, [silent, tone])
        XCTAssertEqual(detector.analysis.activeChannels, [false, true])
        XCTAssertEqual(detector.analysis.ltcChannels, [])
        let word = Array(stripe(rate: .fps25, hz: hz).prefix(hz / 25))
        let repeated = Array(repeating: word, count: 25).flatMap { $0 }
        feed(detector, [repeated, repeated], start: Int64(hz))
        XCTAssertEqual(detector.analysis.ltcChannels, [])
    }

    func testFractionalAndDiscontinuousClocksAreIsolatedWithoutAnIntegerOrigin() throws {
        let hz = 48_000
        let samples = stripe(rate: .fps30, hz: hz)
        let slower = (0..<samples.count).map { samples[Int(Double($0) * 1000 / 1001)] }
        let fractional = MediaSignalDetector(sampleRate: Double(hz), channelCount: 1)
        feed(fractional, [slower])
        XCTAssertEqual(fractional.analysis.ltcChannels, [0])
        XCTAssertNil(try XCTUnwrap(fractional.analysis.detections[0]).rate)

        let jumps = MediaSignalDetector(sampleRate: Double(hz), channelCount: 2)
        feed(jumps, [samples, samples])
        let different = stripe(rate: .fps30, hz: hz, address: 400_000)
        feed(jumps, [different, different], start: Int64(samples.count))
        XCTAssertEqual(jumps.analysis.ltcChannels, [0, 1])
        XCTAssertNil(try XCTUnwrap(jumps.analysis.detections[1]).rate)
    }

    func testDropFrameStripeAcrossSkippedAddressesIsIsolated() throws {
        // Encode a synthetic 29.97 DF sequence crossing 00:00:59:29 to 00:01:00:02.
        let hz = 48_000
        var halfBits = [Float]()
        for frame in 0..<55 {
            let address = Int64(1770 + frame + (frame >= 30 ? 2 : 0))
            var bits = [UInt8](repeating: 0, count: 80)
            XCTAssertEqual(cc_ltc_bits(&bits, address, 30), 0)
            bits[10] = 1
            bits[27] ^= 1  // Maintain frame parity after setting the DF flag.
            var polarity: Float = -0.1
            for bit in bits {
                polarity = -polarity
                halfBits.append(polarity)
                if bit == 1 { polarity = -polarity }
                halfBits.append(polarity)
            }
        }
        let halfRate = 160.0 * 30_000 / 1001
        let samples = (0..<Int(Double(halfBits.count) * Double(hz) / halfRate)).map {
            halfBits[Int(Double($0) * halfRate / Double(hz))]
        }
        let detector = MediaSignalDetector(sampleRate: Double(hz), channelCount: 1)
        feed(detector, [samples])
        XCTAssertEqual(detector.analysis.ltcChannels, [0])
        XCTAssertNil(try XCTUnwrap(detector.analysis.detections[0]).rate)
    }

    func testExternalStripeWithUnusedPhaseCorrectionNeedsAConsistentAddressRun() throws {
        // Independent 30-fps biphase source. The phase-correction bit stays
        // clear and the waveform keeps its actual polarity across word boundaries.
        let hz = 48_000
        let sync: [UInt8] = [0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 1]
        var samples = [Float]()
        var polarity: Float = 0.08
        for frame in 0..<35 {
            var word = [UInt8](repeating: 0, count: 80)
            func field(_ offset: Int, _ value: Int, width: Int) {
                for bit in 0..<width { word[offset + bit] = UInt8((value >> bit) & 1) }
            }
            field(0, frame % 30 % 10, width: 4)
            field(8, frame % 30 / 10, width: 2)
            field(16, 3 + frame / 30, width: 4)
            field(32, 2, width: 4)
            field(48, 1, width: 4)
            word.replaceSubrange(64..<80, with: sync)
            for bit in word {
                polarity = -polarity
                samples.append(contentsOf: repeatElement(polarity, count: 10))
                if bit == 1 { polarity = -polarity }
                samples.append(contentsOf: repeatElement(polarity, count: 10))
            }
        }
        let detector = MediaSignalDetector(sampleRate: Double(hz), channelCount: 1)
        let split = 9 * (hz / 30)
        feed(detector, [Array(samples.prefix(split))])
        XCTAssertTrue(detector.analysis.ltcChannels.isEmpty)
        feed(detector, [Array(samples.dropFirst(split))], start: Int64(split))
        let detected = try XCTUnwrap(detector.analysis.detections[0])
        XCTAssertEqual(detected.rate, .fps30)
        XCTAssertEqual(detected.firstFrame - Int64((detected.startSeconds * 30).rounded()),
                       Int64((3600 + 2 * 60 + 3) * 30))
    }
}
