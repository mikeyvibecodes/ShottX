import AppKit
import XCTest

@testable import Shottx

@MainActor
final class CanvasSequenceTests: XCTestCase {
    private var editor: Editor!
    private var canvas: Canvas { editor.canvas }
    private var doc: Document { editor.doc }
    private let box = CGRect(x: 40, y: 48, width: 100, height: 64)

    override func setUp() async throws {
        _ = NSApplication.shared
        let image = try XCTUnwrap(Raster.render(size: CGSize(width: 320, height: 240)) { _ in })
        editor = Editor(doc: Document(image))
        canvas.frame = CGRect(x: 0, y: 0, width: 400, height: 320)
        canvas.snap = false
        canvas.fit()
    }

    override func tearDown() async throws {
        guard let editor else { return }
        editor.contrastJob?.cancel()
        editor.window.delegate = nil
        editor.window.close()
        self.editor = nil
    }

    // Deliver image-space samples directly to the hidden editor.
    private func mouse(_ type: NSEvent.EventType, _ point: CGPoint, _ flags: NSEvent.ModifierFlags = []) throws {
        let event = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: type, location: canvas.convert(canvas.screen(point), to: nil), modifierFlags: flags,
                timestamp: 0, windowNumber: editor.window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        switch type {
        case .leftMouseDown: canvas.mouseDown(with: event)
        case .leftMouseDragged: canvas.mouseDragged(with: event)
        case .leftMouseUp: canvas.mouseUp(with: event)
        default: XCTFail("Unexpected mouse event \(type)")
        }
    }

    private func drag(_ start: CGPoint, to end: CGPoint) throws {
        try mouse(.leftMouseDown, start)
        try mouse(.leftMouseDragged, end)
        try mouse(.leftMouseUp, end)
    }

    private func click(_ point: CGPoint) throws {
        try mouse(.leftMouseDown, point)
        try mouse(.leftMouseUp, point)
    }

    private func key(_ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws {
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: editor.window.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        canvas.keyDown(with: event)
    }

    func testReturningLowerShapeToStartPreservesRedoButClickStillRaises() throws {
        try key("r", 15)
        try drag(box.origin, to: box.endPoint)
        try key("o", 31)
        try drag(CGPoint(x: 200, y: 40), to: CGPoint(x: 280, y: 100))
        try drag(CGPoint(x: 200, y: 140), to: CGPoint(x: 280, y: 200))
        editor.run("undo")
        try key("v", 9)
        let revision = doc.revision
        try mouse(.leftMouseDown, box.middle)
        try mouse(.leftMouseDragged, box.middle.shifted(70, 50))
        try mouse(.leftMouseUp, box.middle)
        XCTAssertEqual(canvas.selected, 0)
        XCTAssertEqual(doc.page.marks.map(\.tool), [.rect, .oval])
        XCTAssertEqual(doc.revision, revision)
        XCTAssertTrue(doc.canRedo)

        editor.run("redo")
        try click(box.middle)
        XCTAssertEqual(doc.page.marks.map(\.tool), [.oval, .oval, .rect])
        editor.run("undo")
        XCTAssertEqual(doc.page.marks.map(\.tool), [.rect, .oval, .oval])
    }

    func testCommandReturnCyclesNewRectangleStyleButPreservesOptionDrag() throws {
        try key("r", 15)
        try mouse(.leftMouseDown, box.origin)
        try mouse(.leftMouseDragged, box.endPoint)
        try key("\r", 36, .command)
        try key("\r", 36, .command)
        XCTAssertEqual(canvas.draft?.style, 2)
        XCTAssertTrue(doc.page.marks.isEmpty)
        try mouse(.leftMouseUp, box.endPoint)

        let revision = doc.revision
        let copy = box.offsetBy(dx: 120, dy: 40)
        try mouse(.leftMouseDown, box.middle, .option)
        try mouse(.leftMouseDragged, copy.middle, .option)
        try key("\r", 36, .command)
        XCTAssertEqual(doc.revision, revision)
        XCTAssertEqual(canvas.selection?.style, 2)
        XCTAssertEqual(editor.style.indexOfSelectedItem, 2)
        XCTAssertEqual(canvas.styles[.rect], 2)
        try mouse(.leftMouseUp, copy.middle, .option)
        XCTAssertEqual(doc.revision, revision + 1)
        XCTAssertEqual(doc.page.marks.map(\.rect), [box, copy])
        XCTAssertEqual(doc.page.marks.map(\.style), [2, 2])
        editor.run("undo")
        XCTAssertEqual(doc.page.marks.map(\.rect), [box])
        XCTAssertEqual(doc.page.marks.first?.style, 2)
    }

    func testArrowKeyDuringResizeCannotCommitBeforeToolChangeOrRelease() throws {
        try key("r", 15)
        try drag(box.origin, to: box.endPoint)
        try drag(CGPoint(x: 190, y: 40), to: CGPoint(x: 270, y: 110))
        editor.run("undo")
        try key("v", 9)
        try click(box.middle)
        let revision = doc.revision
        try mouse(.leftMouseDown, box.endPoint)
        let end = box.endPoint.shifted(30, 15)
        try mouse(.leftMouseDragged, end)
        try key("\u{f703}", 124, .command)
        XCTAssertTrue(canvas.isDragging)
        XCTAssertEqual(canvas.selection?.rect, box)
        editor.run("tool.oval")
        try mouse(.leftMouseUp, end)
        XCTAssertNil(canvas.selection)
        XCTAssertEqual(canvas.tool, .oval)
        XCTAssertEqual(doc.revision, revision)
        XCTAssertTrue(doc.canRedo)
        editor.run("redo")
        XCTAssertEqual(doc.page.marks.count, 2)
        XCTAssertEqual(doc.page.marks.first?.rect, box)
    }

    func testKeyboardResizeAfterReverseDrawKeepsTopLeftAndStopsAtOnePixel() throws {
        try key("r", 15)
        let corner = box.origin.shifted(10, 40)
        try drag(corner, to: box.origin)
        try key("\u{f702}", 123, [.command, .shift])
        let thin = CGRect(origin: box.origin, size: CGSize(width: 1, height: 40))
        XCTAssertEqual(canvas.selection?.rect, thin)
        try key("\u{f703}", 124, .command)
        let wider = CGRect(origin: box.origin, size: CGSize(width: 2, height: 40))
        XCTAssertEqual(canvas.selection?.rect, wider)
        editor.run("undo")
        try key("v", 9)
        try click(thin.middle)
        let revision = doc.revision
        try key("\u{f702}", 123, .command)
        XCTAssertEqual(canvas.selection?.rect, thin)
        XCTAssertEqual(doc.revision, revision)
        XCTAssertTrue(doc.canRedo)
        editor.run("redo")
        XCTAssertEqual(doc.page.marks.first?.rect, wider)
    }

    func testKeyboardResizeCannotCollapseLineAndDiscardRedo() throws {
        try key("l", 37)
        let end = box.origin.shifted(10, 0)
        try drag(box.origin, to: end)
        try key("\u{f703}", 124, .command)
        editor.run("undo")
        try key("v", 9)
        try click(box.origin.shifted(5, 0))
        let revision = doc.revision
        try key("\u{f702}", 123, [.command, .shift])
        XCTAssertEqual(canvas.selection?.b, end)
        XCTAssertEqual(doc.revision, revision)
        XCTAssertTrue(doc.canRedo)
        editor.run("redo")
        XCTAssertEqual(doc.page.marks.first?.b, end.shifted(1, 0))
    }

    func testWindowResizeCancelsMarqueeAdjustmentBeforeRecenteringAndCrop() throws {
        try drag(box.origin, to: box.endPoint)
        let center = canvas.image(canvas.bounds.middle)
        try mouse(.leftMouseDown, box.endPoint)
        let end = box.endPoint.shifted(25, 10)
        try mouse(.leftMouseDragged, end)
        XCTAssertEqual(canvas.area, CGRect(between: box.origin, end))
        canvas.setFrameSize(CGSize(width: 480, height: 360))
        XCTAssertFalse(canvas.isDragging)
        XCTAssertEqual(canvas.image(canvas.bounds.middle), center)
        try mouse(.leftMouseDragged, end)
        try mouse(.leftMouseUp, end)
        XCTAssertEqual(canvas.area, box)
        try key("\r", 36)
        XCTAssertEqual(canvas.crop, box)
        editor.run("undo")
        XCTAssertEqual(canvas.crop, doc.base.pixels)
        XCTAssertFalse(doc.canUndo)
    }
}
