import AppKit
import XCTest

@testable import Shottx

@MainActor
final class GestureOutputTests: XCTestCase {
    private var editor: Editor!
    private var canvas: Canvas { editor.canvas }
    private var doc: Document { editor.doc }
    private let blank = CGRect(x: 24, y: 24, width: 40, height: 40)
    private let target = CGRect(x: 160, y: 24, width: 40, height: 40)
    private let actions = ["wholeCopy", "save", "saveAs", "pin", "read", "ocr", "upload", "print"]
    private var outputs: [(action: String, image: CGImage)] = []

    override func setUp() async throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 240, height: 160)
        let image = try XCTUnwrap(
            Raster.render(size: bounds.size) { ctx in
                ctx.setFillColor(gray: 1, alpha: 1)
                ctx.fill(bounds)
                ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
                ctx.fill(target.insetBy(dx: 16, dy: 16))
            })
        editor = Editor(doc: Document(image))
        editor.output = { [weak self] action, image, _, _, _ in self?.outputs.append((action, image)) }
        canvas.snap = false
        canvas.fit(actual: true)
        XCTAssertFalse(editor.window.isVisible)
    }

    override func tearDown() async throws {
        guard let editor else { return }
        InlineText.cancel(in: editor)
        editor.contrastJob?.cancel()
        editor.window.delegate = nil
        editor.window.close()
        self.editor = nil
    }

    private func mouse(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.mouseEvent(
                with: type, location: canvas.convert(canvas.screen(point), to: nil), modifierFlags: [],
                timestamp: 0, windowNumber: editor.window.windowNumber, context: nil, eventNumber: 0,
                clickCount: 1, pressure: 1))
    }

    private func color(_ image: CGImage, at point: CGPoint) -> String {
        PixelMap.format(PixelMap(image).color(at: point), as: "HEX")
    }

    private func beginMovingCover() throws {
        // Simulate a completed erase of the blank patch without starting recognition.
        let patch = try XCTUnwrap(doc.rendered(blank))
        doc.page.marks = [Mark(tool: .blur, a: blank.origin, b: blank.endPoint, style: 1, asset: doc.add(patch))]
        canvas.choose(.select)
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: blank.middle))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, at: target.middle))
        XCTAssertTrue(canvas.isDragging)
        XCTAssertEqual(canvas.selection?.rect, blank)
        let preview = try XCTUnwrap(Raster.render(size: canvas.bounds.size) { _ in canvas.draw(canvas.bounds) })
        XCTAssertEqual(color(preview, at: canvas.screen(target.middle)), "#FFFFFF")
        XCTAssertEqual(color(try XCTUnwrap(doc.rendered()), at: target.middle), "#FF0000")
    }

    func testMovingCoverBlocksOutputUntilReleaseAndUndoRestoresRedSquare() throws {
        try beginMovingCover()
        for action in actions { editor.run(action) }
        XCTAssertNil(editor.imageForDrag())
        XCTAssertEqual(outputs.map { color($0.image, at: target.middle) }, [])
        XCTAssertTrue(canvas.isDragging)
        XCTAssertFalse(doc.canUndo)

        canvas.mouseUp(with: try mouse(.leftMouseUp, at: target.middle))
        XCTAssertEqual(canvas.selection?.rect, target)
        XCTAssertEqual(doc.revision, 1)
        XCTAssertTrue(outputs.isEmpty)
        for action in actions { editor.run(action) }
        XCTAssertEqual(outputs.map(\.action), ["copy", "save", "saveAs", "pin", "read", "ocr", "upload", "print"])
        for (action, image) in outputs {
            XCTAssertEqual(image.pixels, doc.page.crop, action)
            XCTAssertEqual(color(image, at: target.middle), "#FFFFFF", action)
        }
        XCTAssertEqual(color(try XCTUnwrap(editor.imageForDrag()), at: target.middle), "#FFFFFF")

        editor.run("undo")
        XCTAssertFalse(doc.canUndo)
        XCTAssertEqual(doc.page.marks.first?.rect, blank)
        XCTAssertEqual(color(try XCTUnwrap(doc.rendered()), at: target.middle), "#FF0000")
    }

    func testMarqueeBlocksToolbarAndResponderCopyCutAndDragUntilRelease() throws {
        let clipboard = EditorClipboard(.withUniqueName())
        defer { clipboard.board.releaseGlobally() }
        let count = clipboard.board.changeCount
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: target.origin))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, at: target.endPoint))
        XCTAssertEqual(canvas.area, target)
        guard canvas.selection == nil else { return XCTFail("Expected a marquee") }
        editor.run("copy")
        canvas.copy(nil)
        XCTAssertNil(canvas.cut(to: clipboard) { XCTFail("Unexpected cut error: \($0)") })
        XCTAssertEqual(clipboard.board.changeCount, count)
        XCTAssertNil(editor.imageForDrag())
        XCTAssertTrue(outputs.isEmpty)
        XCTAssertTrue(canvas.isDragging)

        canvas.mouseUp(with: try mouse(.leftMouseUp, at: target.endPoint))
        canvas.copy(nil)
        XCTAssertEqual(outputs.map(\.action), ["copy"])
        let image = try XCTUnwrap(outputs.first?.image)
        XCTAssertEqual(image.pixels.size, target.size)
        XCTAssertEqual(color(image, at: image.pixels.middle), "#FF0000")
        XCTAssertEqual(editor.imageForDrag()?.pixels, image.pixels)
        XCTAssertFalse(doc.canUndo)
    }

    func testEarlierCutCannotRemovePixelsUnderANewGesture() async throws {
        let clipboard = EditorClipboard(.withUniqueName())
        defer { clipboard.board.releaseGlobally() }
        canvas.area = target
        let cut = try XCTUnwrap(canvas.cut(to: clipboard) { XCTFail("Unexpected cut error: \($0)") })
        // The same marquee and revision still match until the first drag event.
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: target.middle))
        XCTAssertTrue(canvas.isDragging)
        await cut.value
        XCTAssertTrue(canvas.isDragging)
        XCTAssertEqual(canvas.area, target)
        XCTAssertFalse(doc.canUndo)
        XCTAssertEqual(color(try XCTUnwrap(doc.rendered()), at: target.middle), "#FF0000")
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: target.middle))
    }

    func testStrokePreviewSurvivesOutputCommandsAndCommitsExactlyOnce() throws {
        let frame = CGRect(x: 140, y: 36, width: 72, height: 60)
        doc.page.marks = [Mark(tool: .rect, a: frame.origin, b: frame.endPoint, color: 0)]
        canvas.selected = 0
        canvas.refresh()
        let slider = editor.weight
        editor.beginStrokeTracking(slider)
        slider.doubleValue = 12
        editor.changed(slider)
        let preview = try XCTUnwrap(Raster.render(size: canvas.bounds.size) { _ in canvas.draw(canvas.bounds) })
        XCTAssertEqual(color(preview, at: canvas.screen(target.middle)), "#000000")
        XCTAssertEqual(color(try XCTUnwrap(doc.rendered()), at: target.middle), "#FF0000")

        // No comparison overlay, so even a regression cannot display a save panel.
        var notice = ""
        editor.notify = { notice = $0 }
        editor.run("gif")
        XCTAssertEqual(notice, "Finish dragging, then try again.")
        for action in actions { editor.run(action) }
        XCTAssertNil(editor.imageForDrag())
        let clipboard = EditorClipboard(.withUniqueName())
        defer { clipboard.board.releaseGlobally() }
        let count = clipboard.board.changeCount
        XCTAssertFalse(canvas.writeMark(try XCTUnwrap(canvas.selection), to: clipboard))
        canvas.cut(to: clipboard) { XCTFail("Unexpected cut error: \($0)") }
        XCTAssertEqual(clipboard.board.changeCount, count)
        XCTAssertTrue(outputs.isEmpty)
        XCTAssertEqual(editor.strokePreview?.mark.weight, 12)
        XCTAssertEqual(canvas.selection?.weight, 4)
        XCTAssertFalse(doc.canUndo)

        editor.endStrokeTracking(slider)
        XCTAssertEqual(doc.revision, 1)
        editor.run("save")
        XCTAssertEqual(outputs.map(\.action), ["save"])
        XCTAssertEqual(color(try XCTUnwrap(outputs.first?.image), at: target.middle), "#000000")
        editor.run("undo")
        XCTAssertFalse(doc.canUndo)
        XCTAssertEqual(doc.page.marks.first?.weight, 4)
    }

    func testEscapeCancelsTheGestureWithoutExportingOrAcceptingLateMouseUp() throws {
        try beginMovingCover()
        editor.run("escape")
        XCTAssertFalse(canvas.isDragging)
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: target.middle))
        XCTAssertEqual(doc.page.marks.first?.rect, blank)

        canvas.selected = 0
        editor.beginStrokeTracking(editor.weight)
        editor.weight.doubleValue = 10
        editor.changed(editor.weight)
        XCTAssertEqual(editor.strokePreview?.mark.weight, 10)
        editor.run("escape")
        XCTAssertNil(editor.strokePreview)
        editor.endStrokeTracking(editor.weight)
        XCTAssertEqual(canvas.selection?.weight, 4)
        XCTAssertTrue(outputs.isEmpty)
        XCTAssertFalse(doc.canUndo)
    }

    func testInlineTextWaitsForSliderThenCommitsBeforeCopy() throws {
        editor.text(at: blank.origin)
        let input = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        input.insertText("Test", replacementRange: input.selectedRange())
        editor.beginStrokeTracking(editor.weight)
        editor.weight.doubleValue = 8
        editor.changed(editor.weight)
        editor.run("wholeCopy")
        XCTAssertNil(editor.imageForDrag())
        XCTAssertTrue(outputs.isEmpty)
        XCTAssertEqual(InlineText.draft(in: editor)?.weight, 8)
        XCTAssertTrue(editor.window.firstResponder === input)
        XCTAssertFalse(doc.canUndo)

        editor.endStrokeTracking(editor.weight)
        editor.run("wholeCopy")
        XCTAssertFalse(InlineText.isEditing(in: editor))
        XCTAssertEqual(doc.page.marks.first?.text, "Test")
        XCTAssertEqual(doc.page.marks.first?.weight, 8)
        XCTAssertEqual(outputs.map(\.action), ["copy"])
        let image = try XCTUnwrap(outputs.first?.image)
        XCTAssertFalse(CFEqual(image.dataProvider?.data, doc.base.dataProvider?.data))
        XCTAssertTrue(CFEqual(image.dataProvider?.data, try XCTUnwrap(doc.rendered()).dataProvider?.data))
        editor.run("undo")
        XCTAssertFalse(doc.canUndo)
        XCTAssertTrue(doc.page.marks.isEmpty)
    }
}
