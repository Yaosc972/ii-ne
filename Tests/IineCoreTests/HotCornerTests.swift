import CoreGraphics
import Foundation
import Testing
@testable import IineCore

struct HotCornerTests {
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private let bottomLeft = CGPoint(x: 2, y: 2)
    private let middle = CGPoint(x: 700, y: 450)

    private func makeTracker(
        enabled: Bool = true,
        corners: Set<ScreenCorner> = Set(ScreenCorner.allCases),
        dwell: TimeInterval = 0.5
    ) -> HotCornerTracker {
        HotCornerTracker(configuration: .init(
            enabled: enabled,
            corners: corners,
            dwell: dwell,
            zoneSize: 4
        ))
    }

    @Test func firesOnlyAfterDwellElapsesInsideCorner() {
        var tracker = makeTracker()
        #expect(tracker.update(cursor: bottomLeft, screens: [screen], at: 0) == nil)
        #expect(tracker.update(cursor: bottomLeft, screens: [screen], at: 0.49) == nil)
        #expect(tracker.update(cursor: bottomLeft, screens: [screen], at: 0.5) == .bottomLeft)
    }

    @Test func leavingTheCornerRearmsTheSameCorner() {
        var tracker = makeTracker()
        _ = tracker.update(cursor: bottomLeft, screens: [screen], at: 0)
        #expect(tracker.update(cursor: bottomLeft, screens: [screen], at: 1) == .bottomLeft)
        #expect(tracker.update(cursor: bottomLeft, screens: [screen], at: 2) == nil)
        #expect(tracker.update(cursor: middle, screens: [screen], at: 3) == nil)
        #expect(tracker.update(cursor: bottomLeft, screens: [screen], at: 4) == nil)
        #expect(tracker.update(cursor: bottomLeft, screens: [screen], at: 4.5) == .bottomLeft)
    }

    @Test func dwellTimerDoesNotRunOutsideCorners() {
        var tracker = makeTracker()
        _ = tracker.update(cursor: bottomLeft, screens: [screen], at: 0)
        _ = tracker.update(cursor: middle, screens: [screen], at: 0.3)
        #expect(tracker.update(cursor: bottomLeft, screens: [screen], at: 1) == nil)
        #expect(tracker.update(cursor: bottomLeft, screens: [screen], at: 1.5) == .bottomLeft)
    }

    @Test func disabledOrUnselectedCornersNeverFire() {
        var disabled = makeTracker(enabled: false)
        #expect(disabled.update(cursor: bottomLeft, screens: [screen], at: 0) == nil)
        #expect(disabled.update(cursor: bottomLeft, screens: [screen], at: 10) == nil)

        var topRightOnly = makeTracker(corners: [.topRight])
        #expect(topRightOnly.update(cursor: bottomLeft, screens: [screen], at: 0) == nil)
        #expect(topRightOnly.update(cursor: bottomLeft, screens: [screen], at: 10) == nil)
        let topRight = CGPoint(x: 1438, y: 898)
        #expect(topRightOnly.update(cursor: topRight, screens: [screen], at: 11) == nil)
        #expect(topRightOnly.update(cursor: topRight, screens: [screen], at: 11.5) == .topRight)
    }

    @Test func onlyExposedCornersFireAcrossOffsetDisplays() {
        var tracker = makeTracker()
        let screens = [CGRect(x: 0, y: 0, width: 1470, height: 956),
                       CGRect(x: 1470, y: -124, width: 1920, height: 1080)]
        for point in [CGPoint(x: 1469, y: 955), CGPoint(x: 1471, y: 955), CGPoint(x: 1469, y: 1)] {
            #expect(tracker.update(cursor: point, screens: screens, at: 0) == nil)
            #expect(tracker.update(cursor: point, screens: screens, at: 0.6) == nil)
        }
        let exposed = CGPoint(x: 1471, y: -123)
        #expect(tracker.update(cursor: exposed, screens: screens, at: 1) == nil)
        #expect(tracker.update(cursor: exposed, screens: screens, at: 1.5) == .bottomLeft)
    }
}
