import SwiftUI
import UIKit

enum CueTheme {
    static let background = Color(red: 0.048, green: 0.095, blue: 0.140)
    static let panel = Color(red: 0.086, green: 0.147, blue: 0.198)
    static let accent = Color(red: 1.0, green: 0.75, blue: 0.38)
    static let trace = Color(red: 0.39, green: 0.87, blue: 0.82)
    static let muted = Color(red: 0.66, green: 0.74, blue: 0.79)
    static let line = Color.white.opacity(0.10)
    static let backdrop = LinearGradient(
        colors: [Color(red: 0.11, green: 0.22, blue: 0.29), background],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )
}

extension CueKind {
    var color: Color {
        switch self {
        case .lighting: return CueTheme.accent
        case .video: return Color(red: 0.40, green: 0.77, blue: 1.0)
        case .audio: return Color(red: 0.45, green: 0.86, blue: 0.65)
        case .stage: return Color(red: 0.78, green: 0.62, blue: 1.0)
        case .note: return Color(red: 0.75, green: 0.79, blue: 0.85)
        }
    }
}

struct Panel<Content: View>: View {
    private let content: Content
    private let inset: CGFloat
    init(inset: CGFloat = 14, @ViewBuilder content: () -> Content) {
        self.inset = inset
        self.content = content()
    }
    var body: some View {
        content
            .padding(inset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CueTheme.panel, in: RoundedRectangle(cornerRadius: 17))
            .overlay { RoundedRectangle(cornerRadius: 17).strokeBorder(CueTheme.line) }
    }
}

struct SectionHeading: View {
    let title: String
    var subtitle: String? = nil
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.headline)
            Spacer(minLength: 8)
            if let subtitle {
                Text(subtitle)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(CueTheme.muted)
            }
        }
    }
}

extension CueTag {
    var color: Color { paletteColor.color }
}

struct TagPill: View {
    let tag: CueTag
    var body: some View {
        Label(tag.displayName, systemImage: tag.symbolName)
            .font(.caption.weight(.semibold))
            .foregroundStyle(tag.color)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(tag.color.opacity(0.12), in: Capsule())
    }
}

struct ExportItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

extension CueTagColor {
    var color: Color {
        switch self {
        case .amber: CueTheme.accent
        case .blue: CueKind.video.color
        case .green: CueKind.audio.color
        case .purple: CueKind.stage.color
        case .gray: CueKind.note.color
        case .teal: CueTheme.trace
        case .red: .red
        case .pink: .pink
        case .orange: .orange
        }
    }
}
