import Foundation

struct LTCDetection: Equatable, Sendable {
    /// Nil for an unsupported, uncertain, or discontinuous clock. The channel still carries LTC.
    let rate: FrameRate?
    /// Address and file position of the first validated word in a consecutive run.
    let firstFrame: Int64
    let startSeconds: Double
}

struct MediaSignalAnalysis: Sendable {
    let activeChannels: [Bool]
    let detections: [LTCDetection?]
    var channelCount: Int { activeChannels.count }
    var ltcChannels: [Int] { detections.indices.filter { detections[$0] != nil } }
}

/// Streaming detector. The presentation timestamp of each buffer anchors LTC to
/// the media timeline, including audio tracks that start after video frame zero.
final class MediaSignalDetector {
    private let channels: [ChannelDetector]
    private var nextSample: Int64?

    init(sampleRate: Double, channelCount: Int) {
        precondition(sampleRate.isFinite && sampleRate >= 8_000)
        precondition((1...2).contains(channelCount))
        channels = (0..<channelCount).map { _ in ChannelDetector(sampleRate: sampleRate) }
    }

    func append(interleaved samples: [Float], startSample: Int64) {
        let count = channels.count
        let frames = samples.count / count
        if let nextSample, abs(Double(nextSample) - Double(startSample)) > 1.5 {
            channels.forEach { $0.resetSignal() }
        }
        for channel in channels.indices {
            let detector = channels[channel]
            for frame in 0..<frames {
                detector.sample(samples[frame * count + channel], at: startSample + Int64(frame))
            }
        }
        nextSample = startSample + Int64(frames)
    }

    var analysis: MediaSignalAnalysis {
        MediaSignalAnalysis(activeChannels: channels.map(\.active), detections: channels.map(\.detection))
    }
}

private final class ChannelDetector {
    let sampleRate: Double
    let halfMinimum: Double
    let intervalSplit: Double
    let fullMaximum: Double
    private let activitySamples: Int
    private var activityCount = 0
    private(set) var active = false
    private(set) var detection: LTCDetection?

    // Adaptive hysteresis rejects zero-crossing chatter, including in quiet LTC.
    private var peak: Float = 0
    private var polarity = 0
    private var lastEdge: Int64?
    private var halfStart: Int64?
    private var aligned = false
    private var bits = [UInt8](repeating: 0, count: 80)
    private var positions = [Int64](repeating: 0, count: 80)
    private var cursor = 0
    private var bitCount = 0
    private var sync: UInt16 = 0
    private var runStart: LTCDetection?
    private var runIsDrop = false
    private var runHasOddParity = false
    private var ambiguousClock = false
    private var lastFrame: Int64?
    private var lastWordEnd: Int64?
    private var consecutive = 0

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        halfMinimum = sampleRate / (30 * 160) * 0.65
        intervalSplit = (sampleRate / (24 * 160) + sampleRate / (30 * 80)) / 2
        fullMaximum = sampleRate / (24 * 80) * 1.2
        activitySamples = max(1, Int(sampleRate * 0.003))
    }

    func resetSignal() {
        lastEdge = nil
        polarity = 0
        peak = 0
        resetBits()
    }

    private func resetBits() {
        halfStart = nil
        aligned = false
        bitCount = 0
        sync = 0
        runStart = nil
        consecutive = 0
        lastWordEnd = nil
        lastFrame = nil
    }

    func sample(_ value: Float, at index: Int64) {
        guard value.isFinite else { resetSignal(); return }
        let magnitude = abs(value)
        if !active, magnitude > 0.0001 {
            activityCount += 1
            active = activityCount >= activitySamples
        }
        peak = max(magnitude, peak * 0.9995)
        let threshold = max(Float(0.00001), peak * 0.12)
        let sign: Int
        if value > threshold { sign = 1 }
        else if value < -threshold { sign = -1 }
        else { return }
        guard sign != polarity else { return }
        polarity = sign
        defer { lastEdge = index }
        guard let previous = lastEdge else { return }
        let interval = Double(index - previous)
        guard interval >= halfMinimum && interval <= fullMaximum else { resetBits(); return }
        if interval >= intervalSplit {
            if halfStart != nil { resetBits() }
            aligned = true
            push(0, start: previous, end: index)
        } else if aligned {
            if let start = halfStart {
                halfStart = nil
                push(1, start: start, end: index)
            } else {
                halfStart = previous
            }
        }
    }

    private func push(_ bit: UInt8, start: Int64, end: Int64) {
        bits[cursor] = bit
        positions[cursor] = start
        cursor = (cursor + 1) % 80
        bitCount = min(80, bitCount + 1)
        sync = (sync << 1) | UInt16(bit)
        // 0011111111111101, in forward transmission order.
        guard bitCount == 80, sync == 0x3FFD else { return }
        let firstSample = positions[cursor]
        let measuredFPS = sampleRate / Double(end - firstSample)
        guard let rate = FrameRate.allCases.min(by: {
            abs($0.framesPerSecond - measuredFPS) < abs($1.framesPerSecond - measuredFPS)
        }), abs(measuredFPS - rate.framesPerSecond) < 0.35 else { return }
        func field(_ offset: Int, _ width: Int) -> Int {
            (0..<width).reduce(0) { $0 + (Int(bits[(cursor + offset + $1) % 80]) << $1) }
        }
        let units = [field(0, 4), field(16, 4), field(32, 4), field(48, 4)]
        let ff = units[0] + 10 * field(8, 2), ss = units[1] + 10 * field(24, 3)
        let mm = units[2] + 10 * field(40, 3), hh = units[3] + 10 * field(56, 2)
        guard units.allSatisfy({ $0 < 10 }), ff < rate.nominalFPS,
              ss < 60, mm < 60, hh < 24 else { return }
        let oddParity = !bits.reduce(0, { $0 + Int($1) }).isMultiple(of: 2)
        let address = Int64(((hh * 60 + mm) * 60 + ss) * rate.nominalFPS + ff)
        let drop = field(10, 1) != 0
        if drop && (rate != .fps30 || (mm % 10 != 0 && ss == 0 && ff < 2)) { return }
        var expectedNext = ((lastFrame ?? 0) + 1) % rate.framesPerDay
        if drop && expectedNext % 1800 == 0 && expectedNext % 18000 != 0 {
            expectedNext += 2
        }
        if runStart?.rate == rate, runIsDrop == drop, let lastWordEnd,
           firstSample == lastWordEnd, address == expectedNext {
            consecutive += 1
            runHasOddParity = runHasOddParity || oddParity
        } else {
            runStart = LTCDetection(rate: rate, firstFrame: address, startSeconds: Double(firstSample) / sampleRate)
            runIsDrop = drop
            runHasOddParity = oddParity
            consecutive = 1
        }
        lastFrame = address
        lastWordEnd = end
        // Some recorders leave the phase-correction bit unset. Confirm a longer
        // run of correctly timed sync words and sequential BCD addresses when
        // parity cannot corroborate the signal.
        guard consecutive >= (runHasOddParity ? 12 : 6), let runStart else { return }
        active = true
        if detection == nil {
            detection = LTCDetection(rate: nil, firstFrame: runStart.firstFrame, startSeconds: runStart.startSeconds)
        }
        // A valid stripe can still use an unsupported clock. Observe a longer
        // interval to distinguish integer rates from their 1000/1001 variants.
        if drop { ambiguousClock = true }
        if let previous = detection, let priorRate = previous.rate {
            let elapsedFrames = Int64(((runStart.startSeconds - previous.startSeconds) * rate.framesPerSecond).rounded())
            let predicted = (previous.firstFrame + elapsedFrames) % rate.framesPerDay
            if rate != priorRate || predicted != runStart.firstFrame { ambiguousClock = true }
        }
        if consecutive >= 16 {
            let actual = Double(end) / sampleRate - runStart.startSeconds
            let expected = Double(consecutive) / rate.framesPerSecond
            if abs(actual / expected - 1) > 0.0005 { ambiguousClock = true }
            if !ambiguousClock, detection?.rate == nil { detection = runStart }
        }
        if ambiguousClock, let previous = detection, previous.rate != nil {
            detection = LTCDetection(rate: nil, firstFrame: previous.firstFrame, startSeconds: previous.startSeconds)
        }
    }
}
