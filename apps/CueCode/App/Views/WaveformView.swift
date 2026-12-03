import SwiftUI

struct WaveformMediaSource: Equatable {
    let url: URL
    let stripe: StripedChannel
    let isolatesAllMusic: Bool
}

/// All drawing and hit testing share one horizontal axis. Media starts at frame zero.
struct WaveformAxis: Equatable {
    let duration: Int64
    let preRoll: Int64
    let width: CGFloat

    private var frames: Double { Double(max(1, duration + preRoll)) }
    func x(frame: Int64) -> CGFloat { width * CGFloat(Double(frame + preRoll) / frames) }
    func frame(x: CGFloat) -> Double { Double(x / max(width, 1)) * frames - Double(preRoll) }

    func seekFrame(x: CGFloat) -> Int64 {
        let value = frame(x: min(max(0, x), width))
        return min(duration, max(-preRoll, Int64(value.rounded())))
    }

    func mediaRange(x: CGFloat, to endX: CGFloat, rate: FrameRate) -> Range<Double>? {
        let start = max(0, frame(x: x)) / rate.framesPerSecond
        let end = min(Double(duration), frame(x: endX)) / rate.framesPerSecond
        return end > start ? start..<end : nil
    }
}

struct WaveformView: View {
    static let maximumZoom: Double = 128

    let overview: WaveformEnvelope
    var source: WaveformMediaSource? = nil
    let durationFrames: Int64
    let preRollFrames: Int64
    let positionFrame: Int64
    let cues: [Cue]
    var tagColors: [String: Color] = [:]
    let rate: FrameRate
    let zoom: Double
    let isLoading: Bool
    let message: String?
    let seek: (Int64) -> Void
    @Environment(\.displayScale) private var displayScale
    @State private var scrollOffset: CGFloat = 0
    @State private var viewportWidth: CGFloat = 0
    @Namespace private var scrollSpace

    var body: some View {
        GeometryReader { geometry in
            let visibleWidth = max(1, geometry.size.width)
            let width = visibleWidth * min(Self.maximumZoom, max(1, zoom))
            let axis = WaveformAxis(duration: durationFrames, preRoll: preRollFrames, width: width)
            // Limit each backing surface and decode to a small piece of the viewport.
            let count = max(1, Int(ceil(width / min(512, visibleWidth))))
            let tileWidth = width / CGFloat(count)
            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 0) {
                        ForEach(0..<count, id: \.self) { index in
                            let origin = CGFloat(index) * tileWidth
                            WaveformTile(axis: axis, origin: origin, width: tileWidth, displayScale: displayScale, zoomed: zoom > 1,
                                         overview: overview, source: source, rate: rate, cues: cues, tagColors: tagColors)
                                .frame(width: tileWidth, height: geometry.size.height)
                                .contentShape(Rectangle())
                                .onTapGesture { point in
                                    seek(frame(at: CGPoint(x: origin + point.x, y: point.y), canvasWidth: width))
                                }
                                .id(index)
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        -proxy.frame(in: .named(scrollSpace)).minX
                    } action: { scrollOffset = $0 }
                }
                .coordinateSpace(name: scrollSpace)
                .scrollIndicators(.hidden)
                .overlay {
                    Canvas { context, size in
                        let x = axis.x(frame: positionFrame) - scrollOffset
                        guard x >= -1, x <= size.width + 1 else { return }
                        var line = Path()
                        line.move(to: CGPoint(x: x, y: 0))
                        line.addLine(to: CGPoint(x: x, y: size.height))
                        context.stroke(line, with: .color(CueTheme.accent), lineWidth: 2)
                        var head = Path()
                        head.move(to: CGPoint(x: x - 5, y: 0))
                        head.addLine(to: CGPoint(x: x + 5, y: 0))
                        head.addLine(to: CGPoint(x: x, y: 7))
                        head.closeSubpath()
                        context.fill(head, with: .color(CueTheme.accent))
                    }
                    .allowsHitTesting(false)
                }
                .onChange(of: zoom) { _, _ in
                    reader.scrollTo(tile(at: positionFrame, axis: axis, tileWidth: tileWidth, count: count), anchor: .center)
                }
                .onChange(of: positionFrame) { old, new in
                    guard zoom > 1 else { return }
                    let visible = scrollOffset...(scrollOffset + visibleWidth)
                    // Follow a crossing playhead or an external seek, while allowing independent inspection by panning.
                    if !visible.contains(axis.x(frame: new)),
                       visible.contains(axis.x(frame: old)) || abs(new - old) > Int64(rate.nominalFPS) {
                        reader.scrollTo(tile(at: new, axis: axis, tileWidth: tileWidth, count: count), anchor: .center)
                    }
                }
            }
            .background(CueTheme.background, in: RoundedRectangle(cornerRadius: 9))
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .onChange(of: visibleWidth, initial: true) { _, new in viewportWidth = new }
            .overlay {
                if isLoading && (zoom <= 1 || source == nil) {
                    ProgressView("Reading waveform…").font(.caption)
                        .padding(10).background(CueTheme.panel.opacity(0.9), in: Capsule())
                        .allowsHitTesting(false)
                } else if !isLoading && overview.peaks.isEmpty {
                    Text(message ?? "No audio waveform").font(.caption).foregroundStyle(.secondary)
                        .allowsHitTesting(false)
                }
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Track waveform")
        .accessibilityIdentifier("waveformCanvas")
        .accessibilityValue(accessibleRange)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: seek(min(durationFrames, positionFrame + Int64(rate.nominalFPS)))
            case .decrement: seek(max(-preRollFrames, positionFrame - Int64(rate.nominalFPS)))
            @unknown default: break
            }
        }
    }

    private var accessibleRange: String {
        let axis = WaveformAxis(duration: durationFrames, preRoll: preRollFrames,
                                width: max(1, viewportWidth) * min(Self.maximumZoom, max(1, zoom)))
        let start = axis.seekFrame(x: scrollOffset)
        let end = axis.seekFrame(x: scrollOffset + viewportWidth)
        return "Playhead " + Timecode.formatPosition(positionFrame, rate: rate)
            + ". Showing " + Timecode.formatPosition(start, rate: rate) + " to " + Timecode.formatPosition(end, rate: rate)
    }

    private func tile(at frame: Int64, axis: WaveformAxis, tileWidth: CGFloat, count: Int) -> Int {
        min(count - 1, max(0, Int(axis.x(frame: frame) / tileWidth)))
    }

    func frame(at point: CGPoint, canvasWidth: CGFloat) -> Int64 {
        guard canvasWidth > 0, canvasWidth.isFinite, point.x.isFinite else { return positionFrame }
        let axis = WaveformAxis(duration: durationFrames, preRoll: preRollFrames, width: canvasWidth)
        let elapsed = axis.seekFrame(x: point.x)
        guard (0...32).contains(point.y) else { return elapsed }
        var nearest = elapsed
        var distance: CGFloat = .infinity
        for cue in cues where cue.frame >= -preRollFrames && cue.frame <= durationFrames {
            let delta = abs(point.x - axis.x(frame: cue.frame))
            if delta <= 22 && delta < distance { nearest = cue.frame; distance = delta }
        }
        return nearest
    }
}

private struct WaveformTile: View {
    let axis: WaveformAxis
    let origin: CGFloat
    let width: CGFloat
    let displayScale: CGFloat
    let zoomed: Bool
    let overview: WaveformEnvelope
    let source: WaveformMediaSource?
    let rate: FrameRate
    let cues: [Cue]
    let tagColors: [String: Color]

    private struct Request: Equatable {
        let source: WaveformMediaSource
        let range: Range<Double>
        let bins: Int
    }

    @State private var detail: (request: Request, envelope: WaveformEnvelope)?
    private var pixels: Int { max(1, Int(ceil(width * max(1, displayScale)))) }
    private var request: Request? {
        guard let source, !source.isolatesAllMusic,
              let range = axis.mediaRange(x: origin, to: origin + width, rate: rate) else { return nil }
        let binSeconds = (overview.range.upperBound - overview.range.lowerBound) / Double(max(1, overview.peaks.count))
        let secondsPerPixel = (axis.frame(x: origin + width) - axis.frame(x: origin)) / rate.framesPerSecond / Double(pixels)
        // A zoomed window can read its own samples while a long recording's overview is scanning.
        guard overview.peaks.isEmpty ? zoomed : binSeconds > secondsPerPixel * 1.01 else { return nil }
        let bins = max(1, Int(ceil((range.upperBound - range.lowerBound) / secondsPerPixel)))
        return Request(source: source, range: range, bins: bins)
    }

    var body: some View {
        let key = request
        let envelope = detail?.request == key ? (detail?.envelope ?? overview) : overview
        Canvas { context, size in
            let top = min(26, size.height * 0.26)
            let bottom = max(top + 2, size.height - 20)
            let mid = (top + bottom) / 2
            let start = min(width, max(0, axis.x(frame: 0) - origin))
            if start > 0 {
                context.fill(Path(CGRect(x: 0, y: 0, width: start, height: size.height)), with: .color(CueTheme.accent.opacity(0.05)))
            }
            context.fill(Path(CGRect(x: 0, y: mid, width: width, height: 1 / max(1, displayScale))),
                         with: .color(CueTheme.trace.opacity(0.28)))
            drawGrid(context, height: size.height)
            drawEnvelope(envelope, context: context, mid: mid, amplitude: (bottom - top) / 2)
            for cue in cues {
                let x = axis.x(frame: cue.frame) - origin
                guard x >= -5, x <= width + 5 else { continue }
                let tint = tagColors[cue.tagID] ?? (cue.customTagID == nil ? cue.kind.color : CueTheme.trace)
                var marker = Path()
                marker.move(to: CGPoint(x: x, y: 18))
                marker.addLine(to: CGPoint(x: x, y: bottom))
                context.stroke(marker, with: .color(tint.opacity(0.65)), lineWidth: 1)
                context.fill(Path(ellipseIn: CGRect(x: x - 3.5, y: 12, width: 7, height: 7)), with: .color(tint))
            }
        }
        .task(id: key) {
            guard let key else { detail = nil; return }
            do {
                try await Task.sleep(for: .milliseconds(80))
                let value = try await WaveformAnalyzer.envelope(url: key.source.url, bins: key.bins, seconds: key.range,
                                                               stripe: key.source.stripe, isolatesAllMusic: key.source.isolatesAllMusic)
                try Task.checkCancellation()
                detail = (key, value)
            } catch is CancellationError {
                // Offscreen tiles stop reading immediately.
            } catch {
                // Preserve the existing overview if the source becomes unavailable while inspecting it.
                DebugLog.shared.record("waveform", "detail_failed", details: diagnosticErrorFields(error))
            }
        }
    }

    private func drawEnvelope(_ envelope: WaveformEnvelope, context: GraphicsContext, mid: CGFloat, amplitude: CGFloat) {
        guard !envelope.peaks.isEmpty else { return }
        let pixel = width / CGFloat(pixels)
        var path = Path()
        for index in 0..<pixels {
            let x = CGFloat(index) * pixel
            guard let range = axis.mediaRange(x: origin + x, to: origin + x + pixel, rate: rate),
                  let peak = envelope.peak(from: range.lowerBound, to: range.upperBound),
                  peak.minimum != 0 || peak.maximum != 0 else { continue }
            let upper = mid - amplitude * CGFloat(min(1, max(-1, peak.maximum)))
            let lower = mid - amplitude * CGFloat(min(1, max(-1, peak.minimum)))
            path.addRect(CGRect(x: x, y: upper, width: pixel, height: max(pixel, lower - upper)))
        }
        context.fill(path, with: .color(CueTheme.trace))
    }

    private func drawGrid(_ context: GraphicsContext, height: CGFloat) {
        let fps = Int64(rate.nominalFPS)
        let wanted = axis.frame(x: 84) - axis.frame(x: 0)
        let steps: [Int64] = [1, 2, 5, 10, fps, fps * 2, fps * 5, fps * 10, fps * 30, fps * 60,
                              fps * 120, fps * 300, fps * 600, fps * 1800, fps * 3600, fps * 21600, fps * 86400]
        let step = steps.first(where: { Double($0) >= wanted }) ?? fps * 86400
        // Draw neighboring labels too, so a tick label that straddles two tiles isn't cut off.
        let first = Int64(floor(axis.frame(x: origin - 45) / Double(step))) * step
        let last = Int64(ceil(axis.frame(x: origin + width + 45) / Double(step))) * step
        for frame in stride(from: first, through: last, by: Int(step)) where frame >= -axis.preRoll && frame <= axis.duration {
            let x = axis.x(frame: frame) - origin
            var line = Path()
            line.move(to: CGPoint(x: x, y: 3))
            line.addLine(to: CGPoint(x: x, y: height - 17))
            context.stroke(line, with: .color(CueTheme.trace.opacity(0.12)), lineWidth: 1)
            let label = Text(Timecode.formatPosition(frame, rate: rate))
                .font(.system(size: 9, design: .monospaced)).foregroundColor(CueTheme.muted)
            let anchor: UnitPoint = frame == -axis.preRoll ? .leading : (frame == axis.duration ? .trailing : .center)
            context.draw(label, at: CGPoint(x: x, y: height - 9), anchor: anchor)
        }
    }
}
