import SwiftUI

enum WorkspaceLayout: Equatable {
    case compact
    case studio
    case tablet
    case book(firstWidth: CGFloat, gap: CGFloat)
    case tabletop(firstHeight: CGFloat, gap: CGFloat)

    var diagnosticName: String {
        switch self {
        case .compact: return "compact"
        case .studio: return "studio"
        case .tablet: return "tablet"
        case .book: return "book"
        case .tabletop: return "tabletop"
        }
    }

    /// Reserve enough room for the timeline and cue list before pinning the track library.
    static func trackSidebarWidth(window: CGSize, isPad: Bool, regularWidth: Bool) -> CGFloat? {
        guard isPad, regularWidth, window.width >= 1020, window.height >= 460 else { return nil }
        return min(264, max(224, window.width * 0.19))
    }

    init(size: CGSize, regularWidth: Bool, division: CGRect?, isPad: Bool = false) {
        let bounds = CGRect(origin: .zero, size: size)
        if let fold = division, fold.intersects(bounds) {
            if fold.height > fold.width, fold.minX > 0, fold.maxX < size.width {
                self = .book(firstWidth: fold.minX, gap: fold.width)
                return
            }
            if fold.width > fold.height, fold.minY > 0, fold.maxY < size.height {
                self = .tabletop(firstHeight: fold.minY, gap: fold.height)
                return
            }
        }
        if isPad {
            self = regularWidth && size.width >= 730 && size.height >= 460 ? .tablet : .compact
        } else {
            self = regularWidth && size.width >= 570 && size.height >= 460 ? .studio : .compact
        }
    }
}

enum WorkspaceHingePose { case closed, partiallyOpen, fullyOpen }

enum WorkspaceTransportPlacement: String {
    case right, bottom

    init(hinge: WorkspaceHingePose?, orientation: UIInterfaceOrientation, isPhone: Bool) {
        self = isPhone && hinge == .fullyOpen && orientation.isPortrait ? .bottom : .right
    }
}

/// Keep buttons and content clear of a vertical fold when its outer pane becomes very narrow.
struct WorkspaceRightRailSpace {
    let width: CGFloat
    let leftClearance: CGFloat
    let rightClearance: CGFloat

    init(windowWidth: CGFloat, division: CGRect?) {
        let standardWidth: CGFloat = 56
        guard let fold = division, fold.height > fold.width, fold.minX > 0, fold.maxX < windowWidth,
              windowWidth - fold.maxX < standardWidth + 160 else {
            width = standardWidth
            leftClearance = 0
            rightClearance = 0
            return
        }
        let rightPane = windowWidth - fold.maxX
        if rightPane >= 44 {
            width = min(rightPane, standardWidth)
            leftClearance = fold.width + rightPane - width
            rightClearance = 0
        } else {
            // Put the rail at the right edge of the last pane that can hold a full touch target.
            width = standardWidth
            leftClearance = 0
            rightClearance = windowWidth - fold.minX
        }
    }
}

struct WorkspaceTransportDock<Content: View, Transport: View>: View {
    @Environment(\.layoutDirection) private var direction
    let placement: WorkspaceTransportPlacement
    @ViewBuilder let content: () -> Content
    @ViewBuilder let transport: () -> Transport

    var body: some View {
        let layout = placement == .right ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        layout {
            content().environment(\.layoutDirection, direction)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            transport().environment(\.layoutDirection, direction)
        }
        // Right is a physical location, including in right-to-left locales.
        .environment(\.layoutDirection, .leftToRight)
    }
}

/// Reads the scene containing this workspace, including when multiple app windows are open.
struct WorkspaceOrientationReader: UIViewControllerRepresentable {
    @Binding var orientation: UIInterfaceOrientation

    func makeUIViewController(context: Context) -> Reader { Reader() }
    func updateUIViewController(_ reader: Reader, context: Context) {
        reader.changed = { if orientation != $0 { orientation = $0 } }
    }

    final class Reader: UIViewController {
        var changed: ((UIInterfaceOrientation) -> Void)?

        func report() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let orientation = viewIfLoaded?.window?.windowScene?.effectiveGeometry.interfaceOrientation else { return }
                changed?(orientation)
            }
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            report()
        }
        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            report()
        }
        override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
            super.viewWillTransition(to: size, with: coordinator)
            coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.report() }
        }
    }
}
