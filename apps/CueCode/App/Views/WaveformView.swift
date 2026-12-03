import SwiftUI

struct WaveformView: View {
    let samples: [Float]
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

    private var totalFrames: Int64 { max(1, durationFrames + preRollFrames) }

    var body: some View {
        GeometryReader { geometry in
            ScrollView(.horizontal) {
                Canvas { context, size in
                    let waveTop: CGFloat = 26
                    let waveHeight = max(12, size.height - 52)
                    let middle = waveTop + waveHeight / 2
                    let xStart = size.width * CGFloat(preRollFrames) / CGFloat(totalFrames)
                    let audioWidth = size.width - xStart
                    if preRollFrames > 0 {
                        context.fill(Path(CGRect(x: 0, y: 0, width: xStart, height: size.height)),
                                     with: .color(CueTheme.accent.opacity(0.045)))
                    }
                    var line = Path()
                    line.move(to: CGPoint(x: 0, y: middle))
                    line.addLine(to: CGPoint(x: size.width, y: middle))
                    context.stroke(line, with: .color(.white.opacity(0.08)), lineWidth: 1)

                    let divisions = max(1, Int(size.width / 80) - 1)
                    var grid = Path()
                    for index in 0...divisions {
                        let x = size.width * CGFloat(index) / CGFloat(divisions)
                        grid.move(to: CGPoint(x: x, y: 4))
                        grid.addLine(to: CGPoint(x: x, y: size.height - 19))
                    }
                    context.stroke(grid, with: .color(CueTheme.trace.opacity(0.12)), lineWidth: 1)
                    if !samples.isEmpty {
                        let spacing = audioWidth / CGFloat(samples.count)
                        var bars = Path()
                        for (index, sample) in samples.enumerated() {
                            let height = max(1, CGFloat(sqrt(min(1, max(0, sample)))) * waveHeight)
                            let x = xStart + CGFloat(index) * spacing
                            let rect = CGRect(x: x, y: middle - height / 2, width: max(0.5, spacing * 0.7), height: height)
                            bars.addRect(rect)
                        }
                        context.fill(bars, with: .linearGradient(Gradient(colors: [CueTheme.trace, .white.opacity(0.90), CueTheme.trace]),
                            startPoint: CGPoint(x: 0, y: waveTop), endPoint: CGPoint(x: 0, y: waveTop + waveHeight)))
                    }
                    for index in 0...divisions {
                        let fraction = CGFloat(index) / CGFloat(divisions)
                        let x = fraction * size.width
                        let frame = Int64(Double(totalFrames) * Double(fraction)) - preRollFrames
                        let label = Text(Timecode.formatPosition(frame, rate: rate))
                            .font(.system(size: 9, design: .monospaced)).foregroundColor(CueTheme.muted)
                        let anchor: UnitPoint = index == 0 ? .leading : (index == divisions ? .trailing : .center)
                        context.draw(label, at: CGPoint(x: x, y: size.height - 10), anchor: anchor)
                    }
                    for cue in cues {
                        let tint = tagColors[cue.tagID] ?? (cue.customTagID == nil ? cue.kind.color : CueTheme.trace)
                        let x = size.width * CGFloat(cue.frame + preRollFrames) / CGFloat(totalFrames)
                        var marker = Path()
                        marker.move(to: CGPoint(x: x, y: 20))
                        marker.addLine(to: CGPoint(x: x, y: size.height - 23))
                        context.stroke(marker, with: .color(tint.opacity(0.6)), lineWidth: 1)
                        context.fill(Path(ellipseIn: CGRect(x: x - 3, y: 11, width: 6, height: 6)),
                                     with: .color(tint))
                    }
                    let playheadX = size.width * CGFloat(positionFrame + preRollFrames) / CGFloat(totalFrames)
                    var head = Path()
                    head.move(to: CGPoint(x: playheadX, y: 0))
                    head.addLine(to: CGPoint(x: playheadX, y: size.height - 21))
                    context.stroke(head, with: .color(CueTheme.accent), lineWidth: 2)
                    var handle = Path()
                    handle.move(to: CGPoint(x: playheadX - 5, y: 0))
                    handle.addLine(to: CGPoint(x: playheadX + 5, y: 0))
                    handle.addLine(to: CGPoint(x: playheadX, y: 7))
                    handle.closeSubpath()
                    context.fill(handle, with: .color(CueTheme.accent))
                }
                .frame(width: geometry.size.width * zoom, height: geometry.size.height)
                .contentShape(Rectangle())
                .onTapGesture { location in
                    seek(frame(at: location, canvasWidth: geometry.size.width * zoom))
                }
            }
            .scrollIndicators(.hidden)
            .background(CueTheme.background, in: RoundedRectangle(cornerRadius: 9))
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay {
                if isLoading {
                    ProgressView("Reading waveform…").font(.caption)
                        .padding(10).background(CueTheme.panel.opacity(0.9), in: Capsule())
                } else if samples.isEmpty {
                    Text(message ?? "No audio waveform").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Track waveform")
        .accessibilityValue(Timecode.formatPosition(positionFrame, rate: rate))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: seek(min(durationFrames, positionFrame + Int64(rate.nominalFPS)))
            case .decrement: seek(max(-preRollFrames, positionFrame - Int64(rate.nominalFPS)))
            @unknown default: break
            }
        }
    }

    func frame(at point: CGPoint, canvasWidth: CGFloat) -> Int64 {
        guard canvasWidth > 0, canvasWidth.isFinite, point.x.isFinite else { return positionFrame }
        let fraction = min(1, max(0, point.x / canvasWidth))
        let elapsedFrame = Int64(Double(totalFrames) * fraction) - preRollFrames
        // In the marker lane, resolve a finger tap to the nearest actual cue.
        // Taps on the waveform itself still seek freely, even beside a cue.
        guard (0...32).contains(point.y) else { return elapsedFrame }
        var nearestFrame = elapsedFrame
        var nearestDistance: CGFloat = .infinity
        for cue in cues where cue.frame >= -preRollFrames && cue.frame <= durationFrames {
            let x = canvasWidth * CGFloat(cue.frame + preRollFrames) / CGFloat(totalFrames)
            let distance = abs(point.x - x)
            if distance <= 22 && distance < nearestDistance {
                nearestFrame = cue.frame
                nearestDistance = distance
            }
        }
        return nearestFrame
    }
}
