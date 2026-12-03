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

    func testDuoRailFillsRightEdgeAndCentersControlsBelowTheSystemColumn() {
        // Upright simulator captures measured the clock/Wi-Fi column 48–49pt from the right.
        for (size, clockTop) in [(CGSize(width: 951, height: 669), CGFloat(28)),
                                 (CGSize(width: 466, height: 678), CGFloat(82))] {
            let insets = UIEdgeInsets(top: 0, left: 0, bottom: 34, right: 84)
            let system = CGRect(x: size.width - 72, y: clockTop, width: 48, height: 68)
            let layout = WorkspaceRailGeometry(size: size, safeInsets: insets, division: nil, occlusions: [system])
            XCTAssertEqual(layout.railFrame.maxX, size.width, accuracy: 1)
            XCTAssertEqual(layout.railFrame.minY, 0, accuracy: 1)
            XCTAssertEqual(layout.railFrame.maxY, size.height, accuracy: 1)
            XCTAssertEqual(layout.controlsFrame.midX, system.midX, accuracy: 2)
            XCTAssertGreaterThanOrEqual(layout.controlsFrame.width, 44)
            XCTAssertGreaterThanOrEqual(layout.controlsFrame.minY, system.maxY)
            XCTAssertLessThanOrEqual(layout.controlsFrame.maxY, size.height - insets.bottom)
            XCTAssertLessThanOrEqual(layout.contentFrame.maxX, layout.railFrame.minX + 1)
            XCTAssertGreaterThanOrEqual(layout.contentFrame.maxX, size.width - insets.right - 20,
                                        "The old safe inset must not be added to the rail width a second time.")
        }
    }

    func testRightRailUsesAvailableScreenOnIPadWithNoHorizontalGutter() {
        let size = CGSize(width: 1024, height: 768)
        let insets = UIEdgeInsets(top: 28, left: 0, bottom: 24, right: 0)
        let layout = WorkspaceRailGeometry(size: size, safeInsets: insets, division: nil, occlusions: [])
        XCTAssertEqual(layout.railFrame.maxX, size.width, accuracy: 1)
        XCTAssertEqual(layout.railFrame.height, size.height, accuracy: 1)
        XCTAssertEqual(layout.contentFrame.maxX, layout.railFrame.minX, accuracy: 1)
        XCTAssertTrue(layout.railFrame.contains(layout.controlsFrame))
        XCTAssertGreaterThanOrEqual(layout.controlsFrame.width, 44)
        XCTAssertGreaterThanOrEqual(layout.controlsFrame.minY, insets.top)
        XCTAssertLessThanOrEqual(layout.controlsFrame.maxY, size.height - insets.bottom)
    }

    func testDuoCentersOnTheSignalPodWhenTheSystemReportsAnAggregateClockAndSignalStack() {
        // Window/pod centerlines come from upright captures. These representative system
        // rectangles reproduce the observed 84pt side strip and 144pt tabletop header.
        let poses: [(size: CGSize, stackWidth: CGFloat, stackHeight: CGFloat, podX: CGFloat)] = [
            (CGSize(width: 466, height: 678), 84, 160, 418),
            (CGSize(width: 951, height: 669), 84, 112, 903),
            (CGSize(width: 669, height: 951), 144, 80, 621)
        ]
        for pose in poses {
            let stack = CGRect(x: pose.size.width - pose.stackWidth, y: 0,
                               width: pose.stackWidth, height: pose.stackHeight)
            let insets = UIEdgeInsets(top: 0, left: 0, bottom: 34, right: pose.stackWidth == 84 ? 84 : 0)
            for occupied in [[], [stack]] as [[CGRect]] {
                let layout = WorkspaceRailGeometry(size: pose.size, safeInsets: insets, division: nil,
                                                   occlusions: occupied, statusFrame: stack, hasSideStatusColumn: true)
                XCTAssertEqual(layout.controlsFrame.midX, pose.podX, accuracy: 1,
                               "The aggregate status frame includes the clock and extends beyond the signal pod.")
                XCTAssertGreaterThanOrEqual(layout.controlsFrame.minY, stack.maxY)
            }
        }
    }

    func testASeparateSignalPodOverridesTheDuoFallbackWithoutLosingTheClockStackExclusion() {
        let window = CGSize(width: 466, height: 678)
        let stack = CGRect(x: 382, y: 0, width: 84, height: 160)
        // The pod is left of both the aggregate midpoint and the default 48pt centerline.
        let pod = CGRect(x: 388, y: 100, width: 48, height: 44)
        let layout = WorkspaceRailGeometry(size: window, safeInsets: .zero, division: nil,
                                           occlusions: [stack, pod], statusFrame: stack, hasSideStatusColumn: true)
        XCTAssertEqual(layout.controlsFrame.midX, pod.midX, accuracy: 1)
        XCTAssertGreaterThanOrEqual(layout.controlsFrame.minY, stack.maxY)
    }

    func testMirroredLogicalInsetsProduceTheSamePhysicalRightRailInRTL() {
        let rtl = UIEdgeInsets(workspaceInsets: EdgeInsets(top: 25, leading: 84, bottom: 32, trailing: 11),
                               layoutDirection: .rightToLeft)
        let ltr = UIEdgeInsets(workspaceInsets: EdgeInsets(top: 25, leading: 11, bottom: 32, trailing: 84),
                               layoutDirection: .leftToRight)
        XCTAssertEqual(rtl, UIEdgeInsets(top: 25, left: 11, bottom: 32, right: 84))
        XCTAssertEqual(rtl, ltr)
        let size = CGSize(width: 951, height: 669)
        let first = WorkspaceRailGeometry(size: size, safeInsets: ltr, division: nil, occlusions: [])
        let second = WorkspaceRailGeometry(size: size, safeInsets: rtl, division: nil, occlusions: [])
        XCTAssertEqual(first.controlsFrame, second.controlsFrame)
        XCTAssertEqual(first.railFrame, second.railFrame)
        XCTAssertGreaterThan(first.controlsFrame.midX, size.width - rtl.right)
        XCTAssertGreaterThanOrEqual(first.contentFrame.minX, rtl.left)
    }

    func testFullWindowDivisionsMapIntoTheirContentAndTransportPanes() throws {
        let size = CGSize(width: 951, height: 669)
        let insets = UIEdgeInsets(top: 26, left: 7, bottom: 34, right: 84)
        let bookFold = CGRect(x: 375, y: 0, width: 26, height: size.height)
        let book = WorkspaceRailGeometry(size: size, safeInsets: insets, division: bookFold, occlusions: [])
        let bookContent = try XCTUnwrap(book.contentDivision)
        XCTAssertEqual(bookContent.minX + book.contentFrame.minX, bookFold.minX, accuracy: 1)
        XCTAssertEqual(bookContent.width, bookFold.width, accuracy: 1)
        XCTAssertNil(book.controlsDivision)
        XCTAssertGreaterThanOrEqual(book.controlsFrame.minX, bookFold.maxX)

        let tableFold = CGRect(x: 0, y: 287, width: size.width, height: 26)
        let table = WorkspaceRailGeometry(size: size, safeInsets: insets, division: tableFold, occlusions: [])
        let tableContent = try XCTUnwrap(table.contentDivision)
        let tableRail = try XCTUnwrap(table.controlsDivision)
        XCTAssertEqual(tableContent.minY + table.contentFrame.minY, tableFold.minY, accuracy: 1)
        XCTAssertEqual(tableRail.minY + table.controlsFrame.minY, tableFold.minY, accuracy: 1)
        XCTAssertEqual(tableContent.height, tableFold.height, accuracy: 1)
        XCTAssertEqual(tableRail.height, tableFold.height, accuracy: 1)
    }

    func testOffCenterHingeProtectsTheRailAndItsTouchTargets() {
        let size = CGSize(width: 600, height: 560)
        for rightPane in [CGFloat(30), 43, 44, 50, 100, 250] {
            let fold = CGRect(x: size.width - rightPane - 20, y: 0, width: 20, height: size.height)
            let layout = WorkspaceRailGeometry(size: size, safeInsets: .zero, division: fold, occlusions: [])
            let controls = layout.controlsFrame
            XCTAssertEqual(layout.railFrame.maxX, size.width, accuracy: 1)
            XCTAssertGreaterThanOrEqual(controls.width, 44)
            XCTAssertTrue(CGRect(origin: .zero, size: size).contains(controls))
            if rightPane < 44 {
                XCTAssertLessThanOrEqual(controls.maxX, fold.minX)
            } else {
                XCTAssertGreaterThanOrEqual(controls.minX, fold.maxX)
            }
        }
    }

    func testTallDuoWithNoReportedCornerStillClearsTheTopSystemControls() {
        let size = CGSize(width: 669, height: 951)
        let insets = UIEdgeInsets(top: 20, left: 0, bottom: 34, right: 0)
        let layout = WorkspaceRailGeometry(size: size, safeInsets: insets, division: nil,
                                           occlusions: [], hasSideStatusColumn: true)
        XCTAssertEqual(layout.controlsFrame.midX, size.width - 48, accuracy: 5)
        XCTAssertGreaterThanOrEqual(layout.controlsFrame.minY, 60)
        XCTAssertLessThanOrEqual(layout.controlsFrame.maxY, size.height - 34)
    }

    func testDuoFallbackKeepsTheRailBelowControlCenterWhenOnlySafeInsetsAreAvailable() {
        for (size, statusBottom) in [(CGSize(width: 466, height: 678), CGFloat(148)),
                                     (CGSize(width: 951, height: 669), CGFloat(89))] {
            let insets = UIEdgeInsets(top: 0, left: 0, bottom: 34, right: 84)
            let layout = WorkspaceRailGeometry(size: size, safeInsets: insets, division: nil, occlusions: [])
            XCTAssertEqual(layout.controlsFrame.midX, size.width - 48, accuracy: 5)
            XCTAssertGreaterThanOrEqual(layout.controlsFrame.minY, statusBottom)
            XCTAssertLessThanOrEqual(layout.controlsFrame.maxY, size.height - insets.bottom)
            XCTAssertGreaterThanOrEqual(layout.controlsFrame.height, 44)
        }
    }

    func testAggregateStatusBarAndLowerRightOcclusionConstrainTheHitArea() {
        let size = CGSize(width: 820, height: 640)
        let status = CGRect(x: 0, y: 0, width: size.width, height: 38)
        let obstruction = CGRect(x: size.width - 90, y: 563, width: 90, height: 67)
        let layout = WorkspaceRailGeometry(size: size, safeInsets: .zero, division: nil,
                                           occlusions: [obstruction], statusFrame: status)
        XCTAssertGreaterThanOrEqual(layout.controlsFrame.minY, status.maxY)
        XCTAssertLessThanOrEqual(layout.controlsFrame.maxY, obstruction.minY)
        XCTAssertGreaterThan(layout.controlsFrame.minX, size.width * 0.8)
        XCTAssertTrue(layout.railFrame.contains(layout.controlsFrame))
        XCTAssertGreaterThanOrEqual(layout.controlsFrame.height, 44)
        XCTAssertEqual(layout.railFrame.maxY, size.height, accuracy: 1)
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
                let expected = WorkspaceRailGeometry(size: size, safeInsets: .zero, division: nil, occlusions: [])
                XCTAssertEqual(frames.transport.width, expected.controlsFrame.width, accuracy: 1)
                XCTAssertEqual(frames.content.width, expected.contentFrame.width, accuracy: 1)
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

    @MainActor
    func testDuoSideDockPlacesContentAndTouchAreaAtMeasuredPhysicalCoordinatesInBothDirections() throws {
        let size = CGSize(width: 466, height: 678)
        let corner = CGRect(x: 394, y: 80, width: 48, height: 72)
        let geometry = WorkspaceRailGeometry(size: size, safeInsets: UIEdgeInsets(top: 5, left: 9, bottom: 34, right: 84),
                                             division: nil, occlusions: [corner])
        for direction in [LayoutDirection.leftToRight, .rightToLeft] {
            let frames = try dockFrames(placement: .right, size: size, direction: direction,
                                        typeSize: .accessibility3, sideGeometry: geometry)
            XCTAssertEqual(frames.transport.midX, corner.midX, accuracy: 1)
            XCTAssertGreaterThanOrEqual(frames.transport.minY, corner.maxY - 1)
            XCTAssertLessThanOrEqual(frames.transport.maxY, size.height - 34 + 1)
            XCTAssertEqual(frames.content.minX, 9, accuracy: 1)
            XCTAssertEqual(frames.content.maxX, frames.transport.minX, accuracy: 1)
        }
    }

    /// Measure UIKit views embedded in the actual transport container in physical window coordinates.
    @MainActor
    private func dockFrames(placement: WorkspaceTransportPlacement, size: CGSize,
                            direction: LayoutDirection, typeSize: DynamicTypeSize,
                            sideGeometry: WorkspaceRailGeometry? = nil) throws -> (content: CGRect, transport: CGRect) {
        let content = UIView(), transport = UIView()
        let dock = Group {
            if placement == .right {
                let geometry = sideGeometry ?? WorkspaceRailGeometry(size: size, safeInsets: .zero, division: nil, occlusions: [])
                WorkspaceSideDock(geometry: geometry) {
                    Color.blue.background(DockProbe(view: content))
                } transport: {
                    Color.orange.background(DockProbe(view: transport))
                }
            } else {
                WorkspaceTransportDock(placement: .bottom) {
                    Color.blue.background(DockProbe(view: content))
                } transport: {
                    Color.orange.frame(height: 54).background(DockProbe(view: transport))
                }
            }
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
        let waveform = WaveformView(overview: .empty, durationFrames: 950, preRollFrames: 50,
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

    func testWaveformAxisKeepsFrameLocationsAndVisiblePCMWindowsAlignedAt128x() throws {
        // 3s pre-roll, 120s of music, physical display pixels one third of a point wide.
        let overview = WaveformAxis(duration: 3_000, preRoll: 75, width: 640)
        let zoomed = WaveformAxis(duration: 3_000, preRoll: 75, width: 640 * 128)
        let pixel: CGFloat = 1.0 / 3
        for axis in [overview, zoomed] {
            for frame: Int64 in [-75, -1, 0, 1, 1_281, 2_999, 3_000] {
                XCTAssertEqual(axis.seekFrame(x: axis.x(frame: frame)), frame)
            }
            let zero = axis.x(frame: 0)
            XCTAssertNil(axis.mediaRange(x: 0, to: zero - pixel, rate: .fps25))
            let crossing = try XCTUnwrap(axis.mediaRange(x: zero - pixel, to: zero + pixel, rate: .fps25))
            XCTAssertEqual(crossing.lowerBound, 0)
            XCTAssertGreaterThan(crossing.upperBound, 0)
            let end = try XCTUnwrap(axis.mediaRange(x: axis.width - pixel, to: axis.width + pixel, rate: .fps25))
            XCTAssertEqual(end.upperBound, 120, accuracy: 0.000_000_1)
            XCTAssertNil(axis.mediaRange(x: axis.width, to: axis.width + pixel, rate: .fps25))
        }
        func pixelRange(_ axis: WaveformAxis) throws -> Range<Double> {
            let x = axis.x(frame: 1_281)
            return try XCTUnwrap(axis.mediaRange(x: x, to: x + pixel, rate: .fps25))
        }
        let coarse = try pixelRange(overview), fine = try pixelRange(zoomed)
        XCTAssertEqual(fine.lowerBound, 1_281.0 / 25.0, accuracy: 0.000_000_1)
        XCTAssertEqual(fine.upperBound - fine.lowerBound,
                       (coarse.upperBound - coarse.lowerBound) / 128, accuracy: 0.000_000_1)
        let seam: CGFloat = 512 * 50 // An interior tile boundary far from the start of the file.
        let left = try XCTUnwrap(zoomed.mediaRange(x: seam - pixel, to: seam, rate: .fps25))
        let right = try XCTUnwrap(zoomed.mediaRange(x: seam, to: seam + pixel, rate: .fps25))
        XCTAssertEqual(left.upperBound, right.lowerBound)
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
