import SwiftUI

struct WaveformView: View {
    let samples: [Float]
    let durationFrames: Int64
    let preRollFrames: Int64
    let positionFrame: Int64
    let cues: [Cue]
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

                    if !samples.isEmpty {
                        let spacing = audioWidth / CGFloat(samples.count)
                        for (index, sample) in samples.enumerated() {
                            let height = max(1, CGFloat(min(1, max(0, sample))) * waveHeight)
                            let x = xStart + CGFloat(index) * spacing
                            let rect = CGRect(x: x, y: middle - height / 2, width: max(0.5, spacing * 0.7), height: height)
                            context.fill(Path(rect), with: .color(CueTheme.accent.opacity(0.75)))
                        }
                    }
                    let divisions = max(1, Int(size.width / 86) - 1)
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
                        let x = size.width * CGFloat(cue.frame + preRollFrames) / CGFloat(totalFrames)
                        var marker = Path()
                        marker.move(to: CGPoint(x: x, y: 20))
                        marker.addLine(to: CGPoint(x: x, y: size.height - 23))
                        context.stroke(marker, with: .color(cue.kind.color.opacity(0.6)), lineWidth: 1)
                        context.fill(Path(ellipseIn: CGRect(x: x - 3, y: 11, width: 6, height: 6)),
                                     with: .color(cue.kind.color))
                    }
                    let playheadX = size.width * CGFloat(positionFrame + preRollFrames) / CGFloat(totalFrames)
                    var head = Path()
                    head.move(to: CGPoint(x: playheadX, y: 0))
                    head.addLine(to: CGPoint(x: playheadX, y: size.height - 21))
                    context.stroke(head, with: .color(.white), lineWidth: 1.5)
                }
                .frame(width: geometry.size.width * zoom, height: geometry.size.height)
                .contentShape(Rectangle())
                .onTapGesture { location in
                    let fraction = min(1, max(0, location.x / (geometry.size.width * zoom)))
                    seek(Int64(Double(totalFrames) * fraction) - preRollFrames)
                }
            }
            .scrollIndicators(.hidden)
            .background(Color.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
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
}
