import SwiftUI
import UIKit

enum CueTheme {
    static let background = Color(red: 0.055, green: 0.064, blue: 0.080)
    static let panel = Color(red: 0.090, green: 0.103, blue: 0.125)
    static let accent = Color(red: 1.0, green: 0.72, blue: 0.31)
    static let muted = Color(red: 0.55, green: 0.60, blue: 0.67)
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
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View {
        content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CueTheme.panel, in: RoundedRectangle(cornerRadius: 20))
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

struct KindPill: View {
    let kind: CueKind
    var body: some View {
        Label(kind.displayName, systemImage: kind.symbolName)
            .font(.caption.weight(.semibold))
            .foregroundStyle(kind.color)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(kind.color.opacity(0.12), in: Capsule())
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
