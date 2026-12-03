import SwiftUI

enum CueSwipeSide {
    case leading, trailing
}

struct CueSwipeActions: ViewModifier {
    @Environment(\.layoutDirection) private var direction
    @Binding var openCue: UUID?
    let cueID: UUID
    let canEdit: Bool
    let changeTag: () -> Void
    let rename: () -> Void
    let delete: () -> Void
    @State private var revealed: CueSwipeSide?
    @State private var rowWidth: CGFloat = 0
    @GestureState private var drag: CGSize = .zero
    private let actionWidth: CGFloat = 82

    private var leadingWidth: CGFloat { min(rowWidth, actionWidth * 2) }
    private var start: CGFloat {
        guard openCue == cueID, let revealed else { return 0 }
        return revealed == .leading ? leadingWidth : -min(rowWidth, actionWidth)
    }
    private var forward: CGFloat { direction == .rightToLeft ? -1 : 1 }

    private func offset(_ translation: CGSize) -> CGFloat {
        guard abs(translation.width) > 1.3 * abs(translation.height) else { return start }
        return start + forward * translation.width
    }

    func body(content: Content) -> some View {
        let shift = max(-rowWidth, min(leadingWidth, offset(drag)))
        content
            .background(CueTheme.panel)
            .overlay {
                if openCue == cueID {
                    Color.clear.contentShape(Rectangle()).onTapGesture { close() }
                }
            }
            .offset(x: shift * forward)
            .background(alignment: shift >= 0 ? .leading : .trailing) {
                if canEdit && shift > 0 {
                    HStack(spacing: 0) {
                        actionButton("Change Tag", symbol: "tag", color: .indigo,
                                     identifier: "cueSwipeChangeTag", action: changeTag)
                        actionButton("Rename Cue", symbol: "pencil", color: .blue,
                                     identifier: "cueSwipeRename", action: rename)
                    }
                    .frame(width: leadingWidth)
                    .frame(width: shift, alignment: .leading)
                    .clipped()
                } else if canEdit && shift < 0 {
                    actionButton("Delete", symbol: "trash", color: .red,
                                 identifier: "cueSwipeDelete", action: delete)
                        .frame(width: -shift)
                        .clipped()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rowWidth = $0 }
            .simultaneousGesture(swipe, including: canEdit ? .all : .subviews)
            .accessibilityAction(named: "Change Tag") { perform(changeTag) }
            .accessibilityAction(named: "Rename Cue") { perform(rename) }
            .accessibilityAction(named: "Delete Cue") { perform(delete) }
    }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 16)
            .updating($drag) { event, state, _ in state = event.translation }
            .onEnded { event in
                guard abs(event.translation.width) > 1.3 * abs(event.translation.height) else { return }
                let end = offset(event.translation)
                guard abs(end) > actionWidth * 0.45 else { close(); return }
                let side: CueSwipeSide = end > 0 ? .leading : .trailing
                if side == .trailing && rowWidth > 0 && abs(end) >= max(112, min(rowWidth * 0.65, 245)) {
                    perform(delete)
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

    private func actionButton(_ title: LocalizedStringKey, symbol: String, color: Color,
                              identifier: String, action: @escaping () -> Void) -> some View {
        Button { perform(action) } label: {
            VStack(spacing: 3) {
                Image(systemName: symbol)
                Text(title).font(.caption.weight(.semibold))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(.white)
            .background(color)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }

    private func perform(_ action: () -> Void) {
        guard canEdit else { return }
        close()
        action()
    }
}
