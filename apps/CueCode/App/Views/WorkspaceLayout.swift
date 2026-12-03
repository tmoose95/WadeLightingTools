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
