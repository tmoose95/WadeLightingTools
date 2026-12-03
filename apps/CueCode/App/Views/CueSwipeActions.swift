import SwiftUI

enum CueSwipeSide {
    case changeTag, delete
    var sign: CGFloat { self == .changeTag ? 1 : -1 }
}

struct CueSwipeActions: ViewModifier {
    @Environment(\.layoutDirection) private var direction
    @Binding var openCue: UUID?
    let cueID: UUID
    let canEdit: Bool
    let changeTag: () -> Void
    let delete: () -> Void
    @State private var revealed: CueSwipeSide?
    @State private var rowWidth: CGFloat = 0
    @GestureState private var drag: CGSize = .zero
    private let actionWidth: CGFloat = 82

    private var start: CGFloat { openCue == cueID ? (revealed?.sign ?? 0) * actionWidth : 0 }
    private var forward: CGFloat { direction == .rightToLeft ? -1 : 1 }

    private func offset(_ translation: CGSize) -> CGFloat {
        guard abs(translation.width) > 1.3 * abs(translation.height) else { return start }
        return start + forward * translation.width
    }

    func body(content: Content) -> some View {
        let shift = max(-rowWidth, min(rowWidth, offset(drag)))
        let side: CueSwipeSide = shift >= 0 ? .changeTag : .delete
        content
            .background(CueTheme.panel)
            .overlay {
                if openCue == cueID {
                    Color.clear.contentShape(Rectangle()).onTapGesture { close() }
                }
            }
            .offset(x: shift * forward)
            .background(alignment: side == .changeTag ? .leading : .trailing) {
                if canEdit && abs(shift) > 0 {
                    Button { perform(side) } label: {
                        VStack(spacing: 3) {
                            Image(systemName: side == .delete ? "trash" : "tag")
                            Text(side == .delete ? "Delete" : "Change Tag").font(.caption.weight(.semibold))
                        }
                        .fixedSize()
                        .frame(width: abs(shift))
                        .frame(maxHeight: .infinity)
                        .clipped()
                        .foregroundStyle(.white)
                        .background(side == .delete ? Color.red : Color.indigo)
                    }
                    .buttonStyle(.plain)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rowWidth = $0 }
            .simultaneousGesture(swipe, including: canEdit ? .all : .subviews)
            .accessibilityAction(named: "Change Tag") { if canEdit { perform(.changeTag) } }
            .accessibilityAction(named: "Delete Cue") { if canEdit { perform(.delete) } }
    }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 16)
            .updating($drag) { event, state, _ in state = event.translation }
            .onEnded { event in
                guard abs(event.translation.width) > 1.3 * abs(event.translation.height) else { return }
                let end = offset(event.translation)
                guard abs(end) > actionWidth * 0.45 else { close(); return }
                let side: CueSwipeSide = end > 0 ? .changeTag : .delete
                if rowWidth > 0 && abs(end) >= max(112, min(rowWidth * 0.65, 245)) {
                    perform(side)
                } else {
                    withAnimation(.snappy) {
                        revealed = side
                        openCue = cueID
                    }
                }
            }
    }

    private func close() {
        withAnimation(.snappy) {
            if openCue == cueID { openCue = nil }
            revealed = nil
        }
    }

    private func perform(_ side: CueSwipeSide) {
        close()
        switch side {
        case .changeTag: changeTag()
        case .delete: delete()
        }
    }
}
