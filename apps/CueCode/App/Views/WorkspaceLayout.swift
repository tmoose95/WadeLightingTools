import SwiftUI

enum WorkspaceLayout: Equatable {
    case compact
    case studio
    case book(firstWidth: CGFloat, gap: CGFloat)
    case tabletop(firstHeight: CGFloat, gap: CGFloat)

    var diagnosticName: String {
        switch self {
        case .compact: return "compact"
        case .studio: return "studio"
        case .book: return "book"
        case .tabletop: return "tabletop"
        }
    }

    init(size: CGSize, regularWidth: Bool, division: CGRect?) {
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
        self = regularWidth && size.width >= 570 && size.height >= 460 ? .studio : .compact
    }
}
