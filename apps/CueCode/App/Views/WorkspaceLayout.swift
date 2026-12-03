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

extension UIEdgeInsets {
    init(workspaceInsets insets: EdgeInsets, layoutDirection: LayoutDirection) {
        self.init(top: insets.top, left: layoutDirection == .rightToLeft ? insets.trailing : insets.leading,
                  bottom: insets.bottom, right: layoutDirection == .rightToLeft ? insets.leading : insets.trailing)
    }
}

/// All inputs use physical coordinates in the individual workspace (excluding any pinned sidebar).
struct WorkspaceRailGeometry {
    let railFrame: CGRect
    let controlsFrame: CGRect
    let contentFrame: CGRect
    let controlsDivision: CGRect?
    let contentDivision: CGRect?

    init(size: CGSize, safeInsets: UIEdgeInsets, division: CGRect?, occlusions: [CGRect],
         statusFrame: CGRect? = nil, hasSideStatusColumn: Bool = false) {
        let bounds = CGRect(origin: .zero, size: size)
        let occupied = occlusions.map { $0.intersection(bounds) }.filter { !$0.isEmpty && !$0.isNull }
        let status = statusFrame?.intersection(bounds)
        func isUpperRight(_ rect: CGRect) -> Bool {
            !rect.isEmpty && rect.width <= 150 && rect.height <= 180 && rect.minX > bounds.midX
                && rect.maxX >= size.width - 84 && rect.minY < min(156, size.height / 2)
        }
        let cornerRegions = occupied.filter(isUpperRight)
        // The scene's status frame can enclose the clock alongside the circular Control Center button.
        // Only an individual corner occlusion supplies the button's horizontal center.
        let pod = cornerRegions.filter { $0.width <= 68 && $0.height <= 96 }.max { $0.midX < $1.midX }
        let hasCornerBounds = !cornerRegions.isEmpty || status.map(isUpperRight) == true
        let fallbackDistance: CGFloat = hasSideStatusColumn || safeInsets.right >= 70 ? 48 : 36
        let distance = min(max(22, pod.map { size.width - $0.midX } ?? fallbackDistance), min(96, size.width / 2))
        var width = min(size.width, distance * 2)
        var rightEdge = size.width
        var contentRight = size.width - width
        if let fold = division, fold.height > fold.width, fold.minX > 0, fold.maxX < size.width {
            let outerPane = size.width - fold.maxX
            if outerPane < 44 {
                rightEdge = fold.minX
                width = min(width, rightEdge)
                contentRight = rightEdge - width
            } else if outerPane < width + 160 {
                width = min(width, outerPane)
                contentRight = fold.minX
            }
        }
        let column = CGRect(x: rightEdge - width, y: 0, width: width, height: size.height)
        railFrame = CGRect(x: column.minX, y: 0, width: size.width - column.minX, height: size.height)

        let safeTop = min(size.height, max(0, safeInsets.top))
        let safeBottom = max(safeTop, size.height - max(0, safeInsets.bottom))
        var top = safeTop
        var bottom = safeBottom
        if let status, !status.isNull, status.height < size.height / 2, status.intersects(column) {
            top = max(top, status.maxY)
        }
        if !hasCornerBounds, safeInsets.right >= 44 {
            // Some OS versions expose the entire side inset but omit the individual corner control.
            // Allow for the taller status stack on the cover, including its gesture target.
            top = max(top, min(size.width < 570 ? 160 : 112, safeInsets.right * 2))
        } else if !hasCornerBounds && hasSideStatusColumn {
            top = max(top, min(84, size.height / 3))
        }
        for region in occupied where region.intersects(column) {
            if region.midY <= bounds.midY { top = max(top, region.maxY) }
            else { bottom = min(bottom, region.minY) }
        }
        top = min(top, safeBottom)
        controlsFrame = CGRect(x: railFrame.minX, y: top, width: width, height: max(0, bottom - top))
        let left = max(0, safeInsets.left)
        contentFrame = CGRect(x: left, y: safeTop, width: max(0, contentRight - left), height: safeBottom - safeTop)

        func localDivision(in frame: CGRect) -> CGRect? {
            guard let division, frame.intersects(division) else { return nil }
            return frame.intersection(division).offsetBy(dx: -frame.minX, dy: -frame.minY)
        }
        controlsDivision = localDivision(in: controlsFrame)
        contentDivision = localDivision(in: contentFrame)
    }
}

struct WorkspaceSideDock<Content: View, Transport: View>: View {
    @Environment(\.layoutDirection) private var direction
    let geometry: WorkspaceRailGeometry
    @ViewBuilder let content: () -> Content
    @ViewBuilder let transport: () -> Transport

    var body: some View {
        ZStack(alignment: .topLeading) {
            content()
                .environment(\.layoutDirection, direction)
                .frame(width: geometry.contentFrame.width, height: geometry.contentFrame.height)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("workspaceContentArea")
                .position(x: geometry.contentFrame.midX, y: geometry.contentFrame.midY)
            ZStack(alignment: .topLeading) {
                CueTheme.panel.allowsHitTesting(false).accessibilityHidden(true)
                transport()
                    .environment(\.layoutDirection, direction)
                    .frame(width: geometry.controlsFrame.width, height: geometry.controlsFrame.height)
                    .position(x: geometry.controlsFrame.midX - geometry.railFrame.minX,
                              y: geometry.controlsFrame.midY - geometry.railFrame.minY)
            }
            .frame(width: geometry.railFrame.width, height: geometry.railFrame.height)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("transportRight")
            .position(x: geometry.railFrame.midX, y: geometry.railFrame.midY)
        }
        .environment(\.layoutDirection, .leftToRight)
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
    @Binding var statusFrame: CGRect?

    func makeUIViewController(context: Context) -> Reader { Reader() }
    func updateUIViewController(_ reader: Reader, context: Context) {
        reader.changed = { newOrientation, frame in
            if orientation != newOrientation { orientation = newOrientation }
            if statusFrame != frame { statusFrame = frame }
        }
    }

    final class Reader: UIViewController {
        var changed: ((UIInterfaceOrientation, CGRect?) -> Void)?

        func report() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let view = viewIfLoaded, let scene = view.window?.windowScene else { return }
                let status = scene.statusBarManager.flatMap { manager -> CGRect? in
                    guard !manager.isStatusBarHidden, !manager.statusBarFrame.isEmpty else { return nil }
                    return view.convert(manager.statusBarFrame, from: scene.coordinateSpace)
                }
                changed?(scene.effectiveGeometry.interfaceOrientation, status)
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
