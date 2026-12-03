import XCTest
import UIKit
import SwiftUI
@testable import CueCode

final class WorkspaceLayoutTests: XCTestCase {
    private let orientations: [UIInterfaceOrientation] = [.portrait, .portraitUpsideDown, .landscapeLeft, .landscapeRight, .unknown]
    private let hingePoses: [WorkspaceHingePose?] = [nil, .closed, .partiallyOpen, .fullyOpen]

    func testFullyOpenDuoUsesBottomOnlyInActualScenePortrait() {
        for orientation in [UIInterfaceOrientation.portrait, .portraitUpsideDown] {
            XCTAssertEqual(WorkspaceTransportPlacement(hinge: .fullyOpen, orientation: orientation, isPhone: true), .bottom)
        }
        for orientation in [UIInterfaceOrientation.landscapeLeft, .landscapeRight, .unknown] {
            XCTAssertEqual(WorkspaceTransportPlacement(hinge: .fullyOpen, orientation: orientation, isPhone: true), .right)
        }
    }

    func testClosedPartiallyOpenAndNonfoldingPhonesKeepTransportOnRight() {
        for hinge in [nil, .closed, .partiallyOpen] as [WorkspaceHingePose?] {
            for orientation in orientations {
                XCTAssertEqual(WorkspaceTransportPlacement(hinge: hinge, orientation: orientation, isPhone: true), .right,
                               "Phone hinge \(String(describing: hinge)), orientation \(orientation.rawValue)")
            }
        }
    }

    func testIPadUsesRightEvenWhenPortraitOrReportingAHinge() {
        for hinge in hingePoses {
            for orientation in orientations {
                XCTAssertEqual(WorkspaceTransportPlacement(hinge: hinge, orientation: orientation, isPhone: false), .right,
                               "Tablet hinge \(String(describing: hinge)), orientation \(orientation.rawValue)")
            }
        }
    }

    func testOffCenterHingeProtectsTheRailAndItsTouchTargets() {
        let windowWidth: CGFloat = 600
        for rightPane in [CGFloat(30), 43, 44, 50, 100, 250] {
            let fold = CGRect(x: windowWidth - rightPane - 20, y: 0, width: 20, height: 560)
            let rail = WorkspaceRightRailSpace(windowWidth: windowWidth, division: fold)
            let rightEdge = windowWidth - rail.rightClearance
            XCTAssertGreaterThanOrEqual(rail.width, 44)
            if rightPane < 44 {
                XCTAssertEqual(rightEdge, fold.minX)
                XCTAssertEqual(rail.width, 56)
            } else {
                XCTAssertEqual(rightEdge, windowWidth)
                XCTAssertGreaterThanOrEqual(rightEdge - rail.width, fold.maxX)
                XCTAssertEqual(rail.width, min(56, rightPane))
                if rightPane < 216 { XCTAssertEqual(rightEdge - rail.width - rail.leftClearance, fold.minX) }
            }
        }
        let tabletop = CGRect(x: 0, y: 360, width: windowWidth, height: 18)
        let space = WorkspaceRightRailSpace(windowWidth: windowWidth, division: tabletop)
        XCTAssertEqual(space.width, 56)
        XCTAssertEqual(space.leftClearance + space.rightClearance, 0)
    }

    @MainActor
    func testRightDockIsPhysicallyRightInRTLAndShortOrSidebarWindows() throws {
        let tablet = CGSize(width: 1366, height: 1024)
        let sidebar = try XCTUnwrap(WorkspaceLayout.trackSidebarWidth(window: tablet, isPad: true, regularWidth: true))
        let detail = CGSize(width: tablet.width - sidebar - 1, height: tablet.height)
        for size in [detail, CGSize(width: 440, height: 280)] {
            for direction in [LayoutDirection.leftToRight, .rightToLeft] {
                let placement = WorkspaceTransportPlacement(hinge: nil, orientation: .landscapeLeft, isPhone: false)
                let frames = try dockFrames(placement: placement, size: size, direction: direction, typeSize: .accessibility3)
                XCTAssertGreaterThanOrEqual(frames.transport.minX, frames.content.maxX - 1)
                XCTAssertEqual(frames.transport.maxX, size.width, accuracy: 1)
                XCTAssertEqual(frames.transport.width, 56, accuracy: 1)
                XCTAssertGreaterThan(frames.transport.height, 0)
            }
        }
    }

    @MainActor
    func testWideFullyOpenDuoInScenePortraitKeepsBottomDock() throws {
        let wideWindow = CGSize(width: 678, height: 600)
        for orientation in [UIInterfaceOrientation.portrait, .portraitUpsideDown] {
            let placement = WorkspaceTransportPlacement(hinge: .fullyOpen, orientation: orientation, isPhone: true)
            let frames = try dockFrames(placement: placement, size: wideWindow, direction: .rightToLeft, typeSize: .large)
            XCTAssertGreaterThanOrEqual(frames.transport.minY, frames.content.maxY - 1)
            XCTAssertEqual(frames.transport.maxY, wideWindow.height, accuracy: 1)
            XCTAssertEqual(frames.transport.height, 54, accuracy: 1)
            XCTAssertGreaterThan(frames.transport.width, frames.transport.height)
        }
    }

    /// Measure UIKit views embedded in the actual transport container in physical window coordinates.
    @MainActor
    private func dockFrames(placement: WorkspaceTransportPlacement, size: CGSize,
                            direction: LayoutDirection, typeSize: DynamicTypeSize) throws -> (content: CGRect, transport: CGRect) {
        let content = UIView(), transport = UIView()
        let dock = WorkspaceTransportDock(placement: placement) {
            Color.blue.background(DockProbe(view: content))
        } transport: {
            Color.orange
                .frame(width: placement == .right ? 56 : nil, height: placement == .bottom ? 54 : nil)
                .background(DockProbe(view: transport))
        }
        .frame(width: size.width, height: size.height)
        .ignoresSafeArea()
        .environment(\.layoutDirection, direction)
        .environment(\.dynamicTypeSize, typeSize)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let container = UIViewController()
        window.windowLevel = .init(rawValue: UIWindow.Level.normal.rawValue - 1)
        window.rootViewController = container
        window.isHidden = false
        defer { window.isHidden = true }
        let host = UIHostingController(rootView: dock)
        host.safeAreaRegions = []
        container.addChild(host)
        host.view.frame = CGRect(origin: .zero, size: size)
        container.view.addSubview(host.view)
        host.didMove(toParent: container)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        XCTAssertTrue(content.isDescendant(of: host.view))
        XCTAssertTrue(transport.isDescendant(of: host.view))
        let expectedDirection = direction == .rightToLeft ? "rtl" : "ltr"
        XCTAssertEqual(content.accessibilityValue, expectedDirection)
        XCTAssertEqual(transport.accessibilityValue, expectedDirection)
        return (content.convert(content.bounds, to: host.view), transport.convert(transport.bounds, to: host.view))
    }

    func testIPadWorkspaceKeepsTrackTimelineAndCuePanesWithinTheAvailableWindow() throws {
        for window in [CGSize(width: 1366, height: 1024), CGSize(width: 1024, height: 1366)] {
            let sidebar = try XCTUnwrap(WorkspaceLayout.trackSidebarWidth(window: window, isPad: true, regularWidth: true))
            XCTAssertTrue((224...264).contains(sidebar))
            let detail = CGSize(width: window.width - sidebar - 1, height: window.height)
            XCTAssertEqual(WorkspaceLayout(size: detail, regularWidth: true, division: nil, isPad: true), .tablet)
            XCTAssertNil(WorkspaceLayout.trackSidebarWidth(window: window, isPad: false, regularWidth: true))
        }
        let portrait = CGSize(width: 820, height: 1180)
        XCTAssertNil(WorkspaceLayout.trackSidebarWidth(window: portrait, isPad: true, regularWidth: true))
        XCTAssertEqual(WorkspaceLayout(size: portrait, regularWidth: true, division: nil, isPad: true), .tablet)
        for size in [CGSize(width: 504, height: 1000), CGSize(width: 900, height: 420)] {
            XCTAssertNil(WorkspaceLayout.trackSidebarWidth(window: size, isPad: true, regularWidth: true))
            XCTAssertEqual(WorkspaceLayout(size: size, regularWidth: true, division: nil, isPad: true), .compact)
        }
        XCTAssertEqual(WorkspaceLayout(size: portrait, regularWidth: false, division: nil, isPad: true), .compact)
    }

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

private struct DockProbe: UIViewRepresentable {
    let view: UIView

    func makeUIView(context: Context) -> UIView { view }

    func updateUIView(_ uiView: UIView, context: Context) {
        uiView.accessibilityValue = context.environment.layoutDirection == .rightToLeft ? "rtl" : "ltr"
    }
}
