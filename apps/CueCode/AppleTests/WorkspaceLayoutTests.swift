import XCTest
@testable import CueCode

final class WorkspaceLayoutTests: XCTestCase {
    @MainActor
    func testMarkerLaneSeeksToExactNearestCueAtDifferentZooms() {
        let waveform = WaveformView(samples: [], durationFrames: 950, preRollFrames: 50,
                                    positionFrame: 99,
                                    cues: [Cue(frame: -15), Cue(frame: 454), Cue(frame: 460)],
                                    rate: .fps25, zoom: 1, isLoading: false, message: nil,
                                    seek: { _ in })
        XCTAssertEqual(waveform.frame(at: CGPoint(x: 510, y: 16), canvasWidth: 1000), 460)
        XCTAssertEqual(waveform.frame(at: CGPoint(x: 1004, y: 16), canvasWidth: 2000), 454)
        XCTAssertEqual(waveform.frame(at: CGPoint(x: 18, y: 10), canvasWidth: 1000), -15)
        XCTAssertEqual(waveform.frame(at: CGPoint(x: 500, y: 60), canvasWidth: 1000), 450)
        XCTAssertEqual(waveform.frame(at: CGPoint(x: 750, y: 16), canvasWidth: 1000), 700)
    }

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
