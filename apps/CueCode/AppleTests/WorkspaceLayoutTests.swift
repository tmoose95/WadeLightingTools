import XCTest
@testable import CueCode

final class WorkspaceLayoutTests: XCTestCase {
    func testOuterDisplayAndUnfoldedStudioUseTheAvailableWindow() {
        let size = CGSize(width: 678, height: 600)
        XCTAssertEqual(WorkspaceLayout(size: size, regularWidth: true, division: nil), .studio)
        XCTAssertEqual(WorkspaceLayout(size: size, regularWidth: false, division: nil), .compact)
        XCTAssertEqual(WorkspaceLayout(size: CGSize(width: 365, height: 720),
                                       regularWidth: true, division: nil), .compact)
        let outside = CGRect(x: 780, y: 0, width: 20, height: size.height)
        XCTAssertEqual(WorkspaceLayout(size: size, regularWidth: true, division: outside), .studio)
    }

    func testHalfFoldUsesTheActualOffCenterDivisionInEitherOrientation() {
        let size = CGSize(width: 900, height: 660)
        let book = CGRect(x: 375, y: 0, width: 43, height: size.height)
        XCTAssertEqual(WorkspaceLayout(size: size, regularWidth: true, division: book),
                       .book(firstWidth: 375, gap: 43))
        let tabletop = CGRect(x: 0, y: 287, width: size.width, height: 26)
        XCTAssertEqual(WorkspaceLayout(size: size, regularWidth: true, division: tabletop),
                       .tabletop(firstHeight: 287, gap: 26))
    }
}
