import CoreGraphics
import XCTest

@testable import Shottx

final class SelectorTests: XCTestCase {
    private func display(x: CGFloat = 0, y: CGFloat = 0, scale: CGFloat) -> SelectorGeometry.Display {
        .init(frame: CGRect(x: x, y: y, width: 100, height: 100), scaleX: scale, scaleY: scale)
    }

    func testTwoDistinctSpacePressesSwitchToWindowThenRequestLegacy() {
        let displays = [display(x: -100, scale: 1), display(scale: 2)]
        var geometry = SelectorGeometry(displays: displays, position: CGPoint(x: -45, y: 50))
        let spanning = CGRect(x: -50, y: 20, width: 75, height: 50)
        let front = CGRect(x: 0, y: 25, width: 50, height: 60)
        var picker = Selector.Picker(mode: .area, canCycle: true, windows: [front, spanning])
        XCTAssertNil(picker.selection(in: geometry))
        XCTAssertNil(picker.space(pressed: true, isRepeat: false, geometry: &geometry))
        XCTAssertEqual(picker.selection(in: geometry), .window(1))
        XCTAssertEqual(geometry.cursor, CGPoint(x: -45, y: 50))
        XCTAssertFalse(geometry.moving)
        XCTAssertNil(picker.space(pressed: true, isRepeat: true, geometry: &geometry))
        XCTAssertNil(picker.space(pressed: true, isRepeat: false, geometry: &geometry))
        XCTAssertNil(picker.space(pressed: false, isRepeat: false, geometry: &geometry))
        geometry.move(to: CGPoint(x: 1.5, y: 50))
        XCTAssertEqual(picker.selection(in: geometry), .window(0))
        XCTAssertEqual(picker.space(pressed: true, isRepeat: false, geometry: &geometry), .legacy)
    }

    func testWindowIdentitySurvivesNudgingToAnExposedRetinaColumn() {
        let screen = display(x: -100, scale: 2)
        let front = screen.frame.offsetBy(dx: 1, dy: 0)
        let windows = [front, screen.frame, screen.frame]
        let picker = Selector.Picker(mode: .window, canCycle: false, windows: windows)
        var geometry = SelectorGeometry(displays: [screen], position: CGPoint(x: -99, y: 20))
        XCTAssertEqual(picker.selection(in: geometry), .window(0))
        geometry.nudge(-1, 0)
        XCTAssertEqual(picker.selection(in: geometry), .window(1))
    }

    func testLegacyRemainsReachableWithoutAnyWindows() {
        var geometry = SelectorGeometry(displays: [display(scale: 1)], position: .zero)
        var picker = Selector.Picker(mode: .area, canCycle: true, windows: [])
        XCTAssertNil(picker.space(pressed: true, isRepeat: false, geometry: &geometry))
        XCTAssertEqual(picker.mode, .window)
        XCTAssertNil(picker.selection(in: geometry))
        XCTAssertNil(picker.space(pressed: false, isRepeat: false, geometry: &geometry))
        XCTAssertEqual(picker.space(pressed: true, isRepeat: false, geometry: &geometry), .legacy)
    }

    func testSpaceAtAnchorMovesUntilReleaseWithoutSwitchingModes() {
        var geometry = SelectorGeometry(displays: [display(scale: 2)], position: CGPoint(x: 10, y: 20))
        var picker = Selector.Picker(mode: .area, canCycle: true, windows: [])
        geometry.anchor = geometry.cursor
        XCTAssertNil(picker.space(pressed: true, isRepeat: false, geometry: &geometry))
        geometry.nudge(1, 0)
        XCTAssertEqual(geometry.anchor, CGPoint(x: 10.5, y: 20))
        XCTAssertNil(picker.space(pressed: false, isRepeat: false, geometry: &geometry))
        geometry.move(to: CGPoint(x: 20.5, y: 30))
        XCTAssertNil(picker.space(pressed: true, isRepeat: false, geometry: &geometry))
        geometry.move(to: CGPoint(x: 24.5, y: 32))
        XCTAssertEqual(picker.selection(in: geometry), .area(CGRect(x: 14.5, y: 22, width: 10, height: 10)))
        XCTAssertNil(picker.space(pressed: false, isRepeat: false, geometry: &geometry))
        XCTAssertFalse(geometry.moving)
    }

    func testSpaceCannotSwitchDuringWindowClickOrInFixedPickers() {
        let screen = display(scale: 1)
        var geometry = SelectorGeometry(displays: [screen], position: CGPoint(x: 20, y: 20))
        var window = Selector.Picker(mode: .window, canCycle: true, windows: [screen.frame])
        geometry.anchor = geometry.cursor
        XCTAssertNil(window.space(pressed: true, isRepeat: false, geometry: &geometry))
        XCTAssertFalse(geometry.moving)
        XCTAssertEqual(window.selection(in: geometry), .window(0))

        geometry.anchor = nil
        for mode in [Selector.Picker.Mode.area, .window] {
            var fixed = Selector.Picker(mode: mode, canCycle: false, windows: [screen.frame])
            XCTAssertNil(fixed.space(pressed: true, isRepeat: false, geometry: &geometry))
            XCTAssertEqual(fixed.mode, mode)
            XCTAssertNil(fixed.space(pressed: false, isRepeat: false, geometry: &geometry))
        }
    }

    func testHoldingSpaceThroughTransitionCannotStealFirstLiveDrag() {
        var geometry = SelectorGeometry(displays: [display(scale: 2)], position: CGPoint(x: 6, y: 4))
        var live = Selector.Picker(mode: .area, canCycle: false, windows: [])
        for isRepeat in [false, true] {
            XCTAssertNil(live.space(pressed: true, isRepeat: isRepeat, geometry: &geometry))
            XCTAssertFalse(geometry.moving)
        }
        geometry.anchor = geometry.cursor
        XCTAssertNil(live.space(pressed: true, isRepeat: true, geometry: &geometry))
        geometry.move(to: CGPoint(x: 12, y: 13))
        XCTAssertEqual(live.selection(in: geometry), .area(CGRect(x: 6, y: 4, width: 6, height: 9)))
    }

    @MainActor
    func testMissingDisplaysCancelBothPickerAPIs() async {
        let picker = Selector.Picker(mode: .area, canCycle: true, windows: [])
        let result = await Selector.pick(frames: [], picker: picker, lens: false)
        let direct = await Selector.pick(frames: [], windows: [.zero])
        let live = await Selector.pickLive(screens: [])
        XCTAssertNil(result)
        XCTAssertNil(direct)
        XCTAssertNil(live)
    }

    func testHeldZoomIsIndependentOfLensAndReleasesByPhysicalKey() {
        var precision = Selector.Precision(lens: true)
        XCTAssertTrue(precision.showsLens)
        precision.key("z", code: 6, pressed: true, isRepeat: false)
        XCTAssertTrue(precision.zoomed)
        XCTAssertFalse(precision.showsLens)
        XCTAssertEqual(precision.divisor(slow: false), 10)
        XCTAssertEqual(precision.divisor(slow: true), 50)
        precision.key("l", code: 37, pressed: false, isRepeat: false)
        XCTAssertTrue(precision.zoomed)
        precision.key(nil, code: 6, pressed: false, isRepeat: false)
        XCTAssertFalse(precision.zoomed)
        XCTAssertTrue(precision.showsLens)
        XCTAssertEqual(precision.divisor(slow: true), 5)
        for repeatKey in [false, true] {
            precision.key("l", code: 37, pressed: true, isRepeat: repeatKey)
        }
        XCTAssertFalse(precision.showsLens)
        precision.key("z", code: 6, pressed: true, isRepeat: false)
        XCTAssertTrue(precision.zoomed)
        precision.key("z", code: 6, pressed: false, isRepeat: false)
        XCTAssertFalse(precision.showsLens)
        XCTAssertEqual(precision.divisor(slow: false), 1)
    }

    func testZoomTapKeepsNextClickAbsoluteAndRelativeMotionAccumulatesSubpixels() {
        var precision = Selector.Precision(lens: false)
        var geometry = SelectorGeometry(displays: [display(scale: 2)], position: .zero)
        precision.key("z", code: 6, pressed: true, isRepeat: false)
        precision.key("z", code: 6, pressed: false, isRepeat: false)
        XCTAssertEqual(precision.mouse, .absolute)
        let click = CGPoint(x: 18, y: 22)
        precision.update(point: click, delta: .zero, motion: false, slow: false, geometry: &geometry)
        XCTAssertEqual(geometry.cursor, click)
        geometry.anchor = geometry.cursor
        precision.key("z", code: 6, pressed: true, isRepeat: false)
        for _ in 0..<5 {
            precision.update(
                point: .zero, delta: CGVector(dx: 1, dy: 1), motion: true, slow: false, geometry: &geometry)
        }
        XCTAssertEqual(geometry.selection, CGRect(x: 18, y: 21.5, width: 0.5, height: 0.5))
        XCTAssertEqual(precision.mouse, .relative)
        precision.key("z", code: 6, pressed: false, isRepeat: false)
        geometry.alignMouse()
        precision.mouse = .aligned
        precision.update(point: click, delta: .zero, motion: false, slow: false, geometry: &geometry)
        XCTAssertEqual(geometry.cursor, CGPoint(x: 18.5, y: 21.5))
        precision.update(point: click, delta: .zero, motion: true, slow: false, geometry: &geometry)
        XCTAssertEqual(geometry.cursor, click)
    }

    func testFullscreenZoomFollowsSourcePixelAndClampsAtAllEdges() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        XCTAssertEqual(SelectorLayout.zoom(in: bounds, focus: nil), .identity)
        for x: CGFloat in [0, 1, 541.5, 799, 800] {
            for y: CGFloat in [0, 1, 80, 599, 600] {
                let p = CGPoint(x: x, y: y)
                let transform = SelectorLayout.zoom(in: bounds, focus: p)
                XCTAssertTrue(bounds.applying(transform).contains(bounds))
                let projected = p.applying(transform)
                XCTAssertEqual(projected.x, min(x * 10, max(400, x * 10 - 7200)))
                XCTAssertEqual(projected.y, min(y * 10, max(300, y * 10 - 5400)))
                let source = CGRect(origin: p, size: CGSize(width: 0.5, height: 0.5))
                XCTAssertEqual(
                    source.applying(transform), CGRect(origin: projected, size: CGSize(width: 5, height: 5)))
            }
        }
    }

    func testReadoutAndLensClearPointerAndDisplayEdges() throws {
        let bounds = CGRect(x: -800, y: -150, width: 800, height: 600)
        for height: CGFloat in [28, 46, 170, 188] {
            let size = CGSize(width: 148, height: height)
            for x in [bounds.minX, bounds.midX, bounds.maxX - 1, bounds.maxX] {
                for y in [bounds.minY, bounds.midY, bounds.maxY - 1, bounds.maxY] {
                    let point = CGPoint(x: x, y: y)
                    let card = try XCTUnwrap(
                        SelectorLayout.card(in: bounds, cursor: point, size: size, avoiding: .null))
                    XCTAssertTrue(bounds.insetBy(dx: 6, dy: 6).contains(card))
                    XCTAssertFalse(card.intersects(CGRect(origin: point, size: .zero).insetBy(dx: -20, dy: -20)))
                }
            }
        }
    }

    func testCardUsesFreeDesktopWhenDraggedIntoCornerAndFallsBackOnShortDisplays() throws {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let size = CGSize(width: 148, height: 170)
        for x: CGFloat in [0, 800] {
            for y: CGFloat in [0, 600] {
                let point = CGPoint(x: x, y: y)
                let rect = CGRect(x: min(x, 400), y: min(y, 300), width: 400, height: 300)
                let card = try XCTUnwrap(SelectorLayout.card(in: bounds, cursor: point, size: size, avoiding: rect))
                XCTAssertTrue(bounds.contains(card))
                XCTAssertFalse(rect.intersects(card))
            }
        }
        let short = CGRect(x: 0, y: 0, width: 250, height: 140)
        let center = CGPoint(x: 125, y: 70)
        XCTAssertNil(SelectorLayout.card(in: short, cursor: center, size: size, avoiding: short))
        let readout = CGSize(width: 148, height: 28)
        XCTAssertNotNil(SelectorLayout.card(in: short, cursor: center, size: readout, avoiding: short))
    }

    func testSampleUsesLastRealPixelAndInsideOfReversedSelection() {
        let screen = display(x: -100, y: -50, scale: 2)
        XCTAssertEqual(screen.sample(at: CGPoint(x: -100, y: 50), selection: nil), .zero)
        XCTAssertEqual(screen.sample(at: CGPoint(x: 0, y: -50), selection: nil), CGPoint(x: 199, y: 199))
        let one = CGRect(x: -20, y: 31, width: 0.5, height: 0.5)
        for x in [one.minX, one.maxX] {
            for y in [one.minY, one.maxY] {
                XCTAssertEqual(screen.sample(at: CGPoint(x: x, y: y), selection: one), CGPoint(x: 160, y: 37))
            }
        }
    }

    func testSnappedSamplesRemainExactOnOffsetFractionalScaleDisplay() {
        let screen = display(x: -1428, y: -805, scale: 1.5)
        for i in 0..<150 {
            let pixel = CGFloat(i)
            let point = CGPoint(x: screen.frame.minX + pixel / 1.5, y: screen.frame.maxY - pixel / 1.5)
            XCTAssertEqual(screen.sample(at: screen.snap(point), selection: nil), CGPoint(x: pixel, y: pixel))
        }
    }

    func testSquareTracksTheConstrainedCornerAndNudgesEitherAxisByOnePixel() {
        var geometry = SelectorGeometry(displays: [display(scale: 2)], position: CGPoint(x: 40, y: 40))
        geometry.anchor = geometry.cursor
        geometry.move(to: CGPoint(x: 44, y: 20))
        geometry.square = true
        XCTAssertEqual(geometry.crosshair, CGPoint(x: 60, y: 20))
        geometry.square = false
        XCTAssertEqual(geometry.crosshair, CGPoint(x: 44, y: 20))
        geometry.square = true
        geometry.nudge(-1, 0)
        XCTAssertEqual(geometry.crosshair, CGPoint(x: 59.5, y: 20.5))
        geometry.nudge(0, 1)
        XCTAssertEqual(geometry.crosshair, CGPoint(x: 59, y: 21))
        XCTAssertEqual(geometry.selection, CGRect(x: 40, y: 21, width: 19, height: 19))
    }

    func testSpaceLocksSquareBeforeShiftIsReleasedAndRealignsAtTheSeam() {
        let displays = [display(x: -100, scale: 1), display(scale: 2)]
        var geometry = SelectorGeometry(displays: displays, position: CGPoint(x: -20, y: 20))
        geometry.anchor = geometry.cursor
        geometry.square = true
        geometry.move(to: CGPoint(x: -18, y: 40))
        XCTAssertEqual(geometry.crosshair, CGPoint(x: 0, y: 40))
        XCTAssertEqual(geometry.currentDisplay, 0)
        geometry.moving = true
        geometry.square = false
        XCTAssertEqual(geometry.selection, CGRect(x: -20, y: 20, width: 20, height: 20))
        geometry.move(to: CGPoint(x: -17, y: 38))
        XCTAssertEqual(geometry.currentDisplay, 1)
        geometry.alignMouse()
        geometry.moving = false
        XCTAssertEqual(geometry.position, CGPoint(x: 1, y: 38))
        XCTAssertEqual(geometry.selection, CGRect(x: -19, y: 18, width: 20, height: 20))
    }

    func testGapDoesNotCreateAnInvisibleSelectionOrOffscreenPointer() {
        let screens = [display(scale: 2), display(x: 100, y: 75, scale: 1)]
        var geometry = SelectorGeometry(displays: screens, position: CGPoint(x: 90, y: 10))
        geometry.anchor = geometry.cursor
        geometry.square = true
        geometry.move(to: CGPoint(x: 90, y: 40))
        XCTAssertEqual(geometry.selection, CGRect(x: 90, y: 10, width: 30, height: 30))
        XCTAssertEqual(geometry.crosshair, CGPoint(x: 100, y: 40))
        geometry.moving = true
        XCTAssertFalse(geometry.canAlignMouse)
        geometry.nudge(0, 1)
        XCTAssertEqual(geometry.selection, CGRect(x: 90, y: 10.5, width: 30, height: 30))
        geometry.move(to: CGPoint(x: 100, y: 10))
        XCTAssertEqual(geometry.selection, CGRect(x: 90, y: 10.5, width: 30, height: 30))
        XCTAssertFalse(geometry.isCapturable(CGRect(x: 120, y: 10, width: 30, height: 30)))
        XCTAssertTrue(geometry.isCapturable(CGRect(x: 90, y: 10, width: 30, height: 30)))
    }

    func testHorizontalNudgesVisitEveryPixelOnBothSidesOfSeam() {
        let displays = [display(x: -100, scale: 1), display(scale: 2)]
        var picker = SelectorGeometry(displays: displays, position: CGPoint(x: 0.5, y: 20))
        for x: CGFloat in [0, -1, -2] {
            picker.nudge(-1, 0)
            XCTAssertEqual(picker.cursor, CGPoint(x: x, y: 20))
        }
        // Live selection leaves the physical mouse in place after a nudge.
        XCTAssertEqual(picker.position, CGPoint(x: 0.5, y: 20))
        for x: CGFloat in [-1, 0, 0.5, 1] {
            picker.nudge(1, 0)
            picker.alignMouse()
            XCTAssertEqual(picker.position, CGPoint(x: x, y: 20))
        }
    }

    func testVerticalNudgesUseTheDensityInTheDirectionOfTravel() {
        for lowerScale: CGFloat in [1, 2] {
            let upperScale = 3 - lowerScale
            let displays = [display(scale: upperScale), display(y: -100, scale: lowerScale)]
            let seam = CGPoint(x: 25, y: 0)
            var picker = SelectorGeometry(displays: displays, position: seam)
            picker.nudge(0, -1)
            XCTAssertEqual(picker.cursor, CGPoint(x: 25, y: -1 / lowerScale))
            picker.nudge(0, 1)
            XCTAssertEqual(picker.cursor, seam)
            picker.nudge(0, 1)
            XCTAssertEqual(picker.cursor, CGPoint(x: 25, y: 1 / upperScale))
        }
    }

    func testNudgesClampAtStaggeredAndOuterEdges() {
        let displays = [display(x: -100, y: -50, scale: 1), display(scale: 2)]
        var picker = SelectorGeometry(displays: displays, position: CGPoint(x: 0, y: 80))
        picker.nudge(-1, 0)
        XCTAssertEqual(picker.cursor, CGPoint(x: 0, y: 80))
        picker.nudge(1, 0)
        XCTAssertEqual(picker.cursor, CGPoint(x: 0.5, y: 80))
        picker.move(to: CGPoint(x: 100, y: 100))
        picker.nudge(0, 1)
        XCTAssertEqual(picker.cursor, CGPoint(x: 100, y: 100))
    }

    func testReadoutUsesOnlyParticipatingDisplaysAndRoundsBothEdgesOutward() {
        let displays = [display(x: -100, scale: 1), display(scale: 2), display(y: 100, scale: 3)]
        var picker = SelectorGeometry(displays: displays, position: CGPoint(x: -1, y: 5))
        let spanning = CGRect(x: -1.25, y: 4.25, width: 2.5, height: 1.5)
        XCTAssertEqual(picker.pixelSize(spanning), CGSize(width: 6, height: 4))
        picker.move(to: CGPoint(x: 1, y: 5))
        XCTAssertEqual(picker.pixelSize(spanning), CGSize(width: 6, height: 4))

        // Touching the Retina display along one edge contributes no pixels.
        let left = CGRect(x: -2.5, y: 3.5, width: 2.5, height: 2)
        XCTAssertEqual(picker.pixelSize(left), CGSize(width: 3, height: 3))
        XCTAssertEqual(picker.pixelSize(CGRect(x: 0.25, y: 0.25, width: 0, height: 0)), .zero)
    }

    func testSpaceDragTranslatesTheConstrainedSquareAcrossSuccessiveEvents() {
        var picker = SelectorGeometry(displays: [display(scale: 1)], position: CGPoint(x: 90, y: 20))
        picker.anchor = picker.cursor
        picker.square = true
        picker.move(to: CGPoint(x: 95, y: 60))
        XCTAssertEqual(picker.selection, CGRect(x: 90, y: 20, width: 10, height: 10))

        picker.moving = true
        picker.move(to: CGPoint(x: 92, y: 64))
        XCTAssertEqual(picker.selection, CGRect(x: 87, y: 24, width: 10, height: 10))
        XCTAssertEqual(picker.cursor, CGPoint(x: 97, y: 34))
        picker.move(to: CGPoint(x: 87, y: 63))
        XCTAssertEqual(picker.selection, CGRect(x: 82, y: 23, width: 10, height: 10))
        picker.moving = false
        picker.square = false
        XCTAssertEqual(picker.selection, CGRect(x: 82, y: 23, width: 10, height: 10))
    }

    func testKeyboardMovePreservesReversedSquareAtBottomEdge() {
        var picker = SelectorGeometry(displays: [display(scale: 2)], position: CGPoint(x: 60, y: 5))
        picker.anchor = picker.cursor
        picker.square = true
        picker.move(to: CGPoint(x: 20, y: 2))
        picker.moving = true
        picker.nudge(0, 1)
        XCTAssertEqual(picker.selection, CGRect(x: 55, y: 0.5, width: 5, height: 5))
        XCTAssertEqual(picker.cursor, CGPoint(x: 55, y: 0.5))
        picker.nudge(0, -1)
        picker.nudge(0, -1)
        XCTAssertEqual(picker.selection, CGRect(x: 55, y: 0, width: 5, height: 5))
    }

    func testMovingFractionalSquareOntoStandardDisplayDoesNotResnapItsCorners() {
        let displays = [display(x: -100, scale: 1), display(scale: 2)]
        var picker = SelectorGeometry(displays: displays, position: CGPoint(x: 2, y: 97.5))
        picker.anchor = picker.cursor
        picker.square = true
        picker.move(to: CGPoint(x: -20, y: 99))
        XCTAssertEqual(picker.selection, CGRect(x: -0.5, y: 97.5, width: 2.5, height: 2.5))
        picker.moving = true
        picker.move(to: CGPoint(x: -25, y: 98))
        XCTAssertEqual(picker.selection, CGRect(x: -5.5, y: 96.5, width: 2.5, height: 2.5))
        picker.nudge(0, -1)
        XCTAssertEqual(picker.selection, CGRect(x: -5.5, y: 95.5, width: 2.5, height: 2.5))
        picker.nudge(1, 0)
        XCTAssertEqual(picker.selection, CGRect(x: -4.5, y: 95.5, width: 2.5, height: 2.5))
    }

    @MainActor
    func testScrollingPickerDisplaysActualLimitBeforeCapture() {
        var picker = Selector.Picker(mode: .area, canCycle: false, windows: [])
        let wide = CGSize(width: 2_000, height: 500)
        XCTAssertNil(picker.maximumRows(for: wide))
        picker.scrollLimit = 400_000
        XCTAssertEqual(picker.maximumRows(for: wide), 45_000)
        XCTAssertEqual(picker.maximumRows(for: CGSize(width: 200, height: 50)), 400_000)
        XCTAssertNil(picker.maximumRows(for: .zero))
    }
}
