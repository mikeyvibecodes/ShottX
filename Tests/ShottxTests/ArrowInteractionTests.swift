import AppKit
import XCTest

@testable import Shottx

@MainActor
final class ArrowInteractionTests: XCTestCase {
    private var editor: Editor!
    private var canvas: Canvas { editor.canvas }
    private var doc: Document { editor.doc }
    private let a = CGPoint(x: 60, y: 140), b = CGPoint(x: 260, y: 140)
    private let box = CGRect(x: 50, y: 40, width: 200, height: 140)

    override func setUp() async throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 240)
        let image = try XCTUnwrap(
            Raster.render(size: bounds.size) { context in
                context.setFillColor(CGColor(gray: 0, alpha: 1))
                context.fill(bounds)
            })
        editor = Editor(doc: Document(image))
        canvas.frame = CGRect(x: 0, y: 0, width: 400, height: 320)
        canvas.snap = false
        canvas.fit()
        canvas.choose(.arrow)
    }

    override func tearDown() async throws {
        guard let editor else { return }
        editor.contrastJob?.cancel()
        editor.window.delegate = nil
        editor.window.close()
        self.editor = nil
    }

    private func mouse(
        _ type: NSEvent.EventType, _ point: CGPoint, _ flags: NSEvent.ModifierFlags = []
    ) throws {
        let event = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: type, location: canvas.convert(canvas.screen(point), to: nil), modifierFlags: flags,
                timestamp: 0, windowNumber: editor.window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        switch type {
        case .leftMouseDown: canvas.mouseDown(with: event)
        case .leftMouseDragged: canvas.mouseDragged(with: event)
        case .leftMouseUp: canvas.mouseUp(with: event)
        case .mouseMoved: canvas.mouseMoved(with: event)
        default: XCTFail("Unexpected mouse event \(type)")
        }
    }

    private func drag(_ from: CGPoint, to end: CGPoint, _ flags: NSEvent.ModifierFlags = []) throws {
        try mouse(.leftMouseDown, from, flags)
        try mouse(.leftMouseDragged, end, flags)
        try mouse(.leftMouseUp, end, flags)
    }

    private func preview() throws -> PixelMap {
        PixelMap(try XCTUnwrap(Raster.render(size: canvas.bounds.size) { _ in canvas.draw(canvas.bounds) }))
    }

    func testThreeWhiteGripsAndNeighborHoverArePreviewOnly() throws {
        let control = CGPoint(x: 120, y: 20), grip = CGPoint(x: 140, y: 80)
        let arrow = Mark(tool: .arrow, a: a, b: b, color: 0xff0000, style: 1, bend: control)
        let label = Mark(tool: .text, a: CGPoint(x: 80, y: 180), b: CGPoint(x: 160, y: 210), text: "Note")
        doc.page.marks = [arrow, label]
        canvas.selected = 0
        try mouse(.mouseMoved, label.rect.middle)
        let view = try preview()
        let exported = PixelMap(try XCTUnwrap(doc.rendered()))
        for p in [a, grip, b] {
            XCTAssertEqual(canvas.cursor(at: canvas.screen(p), flags: []), .pointingHand)
            XCTAssertEqual(PixelMap.format(view.color(at: canvas.screen(p)), as: "HEX"), "#FFFFFF")
            XCTAssertEqual(exported.color(at: p).greenComponent, 0)
        }
        XCTAssertEqual(canvas.cursor(at: canvas.screen(control), flags: []), .crosshair)
        XCTAssertEqual(view.color(at: canvas.screen(control)).redComponent, 0)
        XCTAssertGreaterThan(exported.color(at: grip).redComponent, 0.5)
        let rim = CGPoint(x: label.rect.midX, y: label.rect.minY - 3)
        XCTAssertGreaterThan(view.color(at: canvas.screen(rim)).blueComponent, 0.4)
        XCTAssertEqual(exported.color(at: rim).blueComponent, 0)
        try mouse(.mouseMoved, grip)
        XCTAssertEqual(try preview().color(at: canvas.screen(rim)).blueComponent, 0)
        XCTAssertEqual(canvas.selected, 0)
        XCTAssertEqual(doc.revision, 0)
    }

    func testBothEndsKeepTheOtherEndAndExplicitControlFixedAtReducedZoom() throws {
        let control = CGPoint(x: 140, y: 40)
        doc.page.marks = [Mark(tool: .arrow, a: a, b: b, bend: control)]
        canvas.selected = 0
        canvas.scale(0.5)
        canvas.snap = true
        // Grab six view points outside the tail and keep the original grab offset.
        let press = a.shifted(-12, 0), release = press.shifted(98, -21)
        try drag(press, to: release)
        XCTAssertEqual(canvas.selection?.a, doc.base.pixels.middle)
        XCTAssertEqual(canvas.selection?.b, b)
        XCTAssertEqual(canvas.selection?.bend, control)
        XCTAssertEqual(doc.revision, 1)
        doc.undo()
        try drag(press, to: release, .control)
        XCTAssertEqual(canvas.selection?.a, a.shifted(98, -21))
        let tip = b.shifted(24, 18)
        try drag(b, to: tip)
        XCTAssertEqual(canvas.selection?.a, a.shifted(98, -21))
        XCTAssertEqual(canvas.selection?.b, tip)
        XCTAssertEqual(canvas.selection?.bend, control)
        XCTAssertEqual(doc.page.marks.count, 1)
    }

    func testTailShiftConstrainsFromTipAndOptionCopiesTheWholeArrow() throws {
        doc.page.marks = [Mark(tool: .arrow, a: a, b: b)]
        canvas.selected = 0
        try drag(a, to: b.shifted(-80, -60), .shift)
        let tail = try XCTUnwrap(canvas.selection?.a)
        XCTAssertEqual(b.x - tail.x, b.y - tail.y, accuracy: 0.001)
        XCTAssertEqual(b.distance(tail), 100, accuracy: 0.001)
        XCTAssertEqual(canvas.selection?.b, b)
        doc.undo()
        XCTAssertEqual(canvas.cursor(at: canvas.screen(a), flags: .option), .dragCopy)
        try drag(a, to: a.shifted(15, 10), .option)
        XCTAssertEqual(doc.page.marks.map(\.a), [a, a.shifted(15, 10)])
        XCTAssertEqual(doc.page.marks.map(\.b), [b, b.shifted(15, 10)])
        doc.undo()
        XCTAssertEqual(doc.page.marks.count, 1)
    }

    func testNearestGripWinsWhenAllThreeHitAreasOverlap() throws {
        canvas.scale(0.5)
        let tip = a.shifted(16, 0), mid = a.shifted(8, 0)
        doc.page.marks = [Mark(tool: .arrow, a: a, b: tip)]
        canvas.selected = 0
        try drag(mid, to: mid.shifted(0, 20))
        XCTAssertEqual(canvas.selection?.bend, mid.shifted(0, 40))
        doc.undo()
        try drag(a, to: a.shifted(-20, 0))
        XCTAssertEqual(canvas.selection?.a, a.shifted(-20, 0))
        XCTAssertEqual(canvas.selection?.b, tip)
        doc.undo()
        try drag(tip, to: tip.shifted(20, 0))
        XCTAssertEqual(canvas.selection?.a, a)
        XCTAssertEqual(canvas.selection?.b, tip.shifted(20, 0))
    }

    func testDefaultBendAndRepeatedDragsTrackPointerAndExtendOnlyToTheCurve() throws {
        let arrow = Mark(tool: .arrow, a: a, b: b, style: 4)
        doc.page.marks = [arrow]
        canvas.selected = 0
        let grip = CGPoint(x: 160, y: 100), moved = CGPoint(x: 180, y: 92)
        XCTAssertEqual(arrow.footprint.minY, grip.y - 6, accuracy: 0.001)
        XCTAssertEqual(canvas.cursor(at: canvas.screen(grip), flags: []), .pointingHand)
        try mouse(.leftMouseDown, grip)
        try mouse(.leftMouseDragged, moved)
        XCTAssertNil(canvas.selection?.bend)
        XCTAssertEqual(doc.revision, 0)
        XCTAssertEqual(try preview().color(at: canvas.screen(moved)).greenComponent, 1)
        try mouse(.leftMouseUp, moved)
        XCTAssertEqual(canvas.selection?.bend, CGPoint(x: 200, y: 44))
        let inside = CGPoint(x: 150, y: 40)
        try drag(moved, to: inside)
        XCTAssertEqual(canvas.selection?.bend, CGPoint(x: 140, y: -60))
        XCTAssertEqual(canvas.crop, doc.base.pixels)
        try drag(inside, to: CGPoint(x: 150, y: -10))
        XCTAssertEqual(canvas.crop.minY, -16, accuracy: 0.001)
        XCTAssertEqual(canvas.selection?.a, a)
        XCTAssertEqual(canvas.selection?.b, b)
        doc.undo()
        XCTAssertEqual(canvas.crop, doc.base.pixels)
        XCTAssertEqual(canvas.selection?.bend, CGPoint(x: 140, y: -60))
    }

    func testArrowsAndLinesStartInHollowShapesAndClearOvalCorners() throws {
        for tool in [Tool.arrow, .line] {
            for shape in [Tool.oval, .rect] {
                let outline = Mark(tool: shape, a: box.origin, b: box.endPoint)
                let starts = shape == .oval ? [box.middle, box.origin.shifted(3, 3)] : [box.middle]
                for start in starts {
                    canvas.choose(tool)
                    doc.page.marks = [outline]
                    XCTAssertEqual(canvas.cursor(at: canvas.screen(start), flags: []), .crosshair)
                    try drag(start, to: start.shifted(42, 24))
                    XCTAssertEqual(doc.page.marks.map(\.tool), [shape, tool])
                    XCTAssertEqual(doc.page.marks.first?.rect, box)
                    XCTAssertEqual(canvas.selection?.a, start)
                    XCTAssertEqual(canvas.selection?.b, start.shifted(42, 24))
                    doc.undo()
                    XCTAssertEqual(doc.page.marks.map(\.rect), [box])
                }
            }
        }
    }

    func testOutlineInkVisibleGripsExplicitSelectionAndSolidFillsStillRespond() throws {
        for shape in [Tool.oval, .rect] {
            let outline = Mark(tool: shape, a: box.origin, b: box.endPoint)
            doc.page.marks = [outline]
            let center = canvas.screen(box.middle)
            for tool in [Tool.select, .text, shape] {
                canvas.choose(tool)
                XCTAssertEqual(canvas.cursor(at: center, flags: []), .openHand)
            }
            canvas.choose(.arrow)
            XCTAssertEqual(canvas.cursor(at: center, flags: .option), .dragCopy)
            let ink = CGPoint(x: box.midX, y: box.minY + 2)
            XCTAssertEqual(canvas.cursor(at: canvas.screen(ink), flags: []), .openHand)
            canvas.selected = 0
            try drag(box.origin, to: box.origin.shifted(10, 10))
            XCTAssertEqual(doc.page.marks.count, 1)
            XCTAssertEqual(canvas.selection?.a, box.origin.shifted(10, 10))
            doc.undo()
            canvas.clear()
            doc.page.marks[0].style = shape == .oval ? 1 : 2
            XCTAssertEqual(canvas.cursor(at: center, flags: []), .openHand)
        }
    }

    func testSmallHollowOpeningStillPassesThroughToAnUnderlyingLabel() throws {
        canvas.scale(0.25)
        let frame = CGRect(x: 120, y: 80, width: 40, height: 40)
        let oval = Mark(tool: .oval, a: frame.origin, b: frame.endPoint)
        doc.page.marks = [oval]
        let center = canvas.screen(frame.middle)
        XCTAssertEqual(canvas.cursor(at: center, flags: []), .crosshair)
        let label = Mark(tool: .text, a: frame.origin, b: frame.endPoint, text: "1")
        doc.page.marks = [label, oval]
        XCTAssertEqual(canvas.cursor(at: center, flags: []), .openHand)
        try drag(frame.middle, to: frame.middle.shifted(16, 0))
        XCTAssertEqual(canvas.selection?.tool, .text)
        XCTAssertEqual(doc.page.marks.first?.rect, frame)
    }
}
