import AppKit
import XCTest

@testable import Shottx

@MainActor
final class CaptionProtectionTests: XCTestCase {
    private var editor: Editor!
    private var canvas: Canvas { editor.canvas }
    private var doc: Document { editor.doc }
    private var warnings: [String] = []
    private let origin = CGPoint(x: 20, y: 30)

    private func label(_ text: String) -> Mark {
        var mark = Mark(tool: .text, a: origin, b: origin, weight: 6, text: text)
        let size = Ink.textSize(mark)
        mark.b = origin.shifted(size.width, size.height)
        return mark
    }

    override func setUp() async throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 480, height: 160)
        let image = try XCTUnwrap(Raster.render(size: bounds.size) { $0.clear(bounds) })
        editor = Editor(doc: Document(image))
        editor.warning = { [weak self] in self?.warnings.append($0) }
        doc.page.marks = [label("Public Secret")]
        canvas.selected = 0
        canvas.fit(actual: true)
    }

    override func tearDown() async throws {
        guard let editor else { return }
        InlineText.cancel(in: editor)
        editor.window.delegate = nil
        editor.window.close()
        self.editor = nil
    }

    private func assertCannotRefit(file: StaticString = #filePath, line: UInt = #line) throws {
        let before = try XCTUnwrap(canvas.selection)
        let revision = doc.revision, crop = canvas.crop, weight = canvas.weight, style = canvas.styles[before.tool]
        let count = warnings.count
        editor.beginStrokeTracking(editor.weight)
        for value in [2.0, 1.0] {
            editor.weight.doubleValue = value
            editor.changed(editor.weight)
            XCTAssertNil(editor.strokePreview, file: file, line: line)
        }
        editor.endStrokeTracking(editor.weight)
        XCTAssertEqual(warnings.count, count + 1, file: file, line: line)
        editor.nextStyle()
        XCTAssertEqual(warnings.count, count + 2, file: file, line: line)
        XCTAssertEqual(editor.weight.doubleValue, before.weight, file: file, line: line)
        XCTAssertEqual(editor.style.indexOfSelectedItem, before.style, file: file, line: line)
        XCTAssertEqual(canvas.weight, weight, file: file, line: line)
        XCTAssertEqual(canvas.styles[before.tool], style, file: file, line: line)
        XCTAssertEqual(canvas.selection?.rect, before.rect, file: file, line: line)
        XCTAssertEqual(canvas.crop, crop, file: file, line: line)
        XCTAssertEqual(doc.revision, revision, file: file, line: line)
    }

    func testDoubleClickAndReturnCannotSelectCroppedTextUntilUncrop() throws {
        let visible = label("Public").rect
        doc.crop(to: visible)
        canvas.fit(actual: true)
        let event = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown, location: canvas.convert(canvas.screen(visible.middle), to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: editor.window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 2, pressure: 1))
        canvas.mouseDown(with: event)
        XCTAssertEqual(canvas.selected, 0)
        XCTAssertTrue(editor.window.firstResponder === canvas)
        XCTAssertFalse(InlineText.isEditing(in: editor))
        XCTAssertTrue(try XCTUnwrap(warnings.last).contains("Uncrop"))

        // Expanding the page for another drawing leaves the original crop mask in place.
        doc.page.extend(doc.base.pixels)
        let enter = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: editor.window.windowNumber, context: nil, characters: "\r",
                charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        canvas.keyDown(with: enter)
        XCTAssertFalse(InlineText.isEditing(in: editor))
        XCTAssertEqual(warnings.count, 2)
        try assertCannotRefit()
        editor.run("uncrop")
        editor.text(at: visible.middle, index: 0)
        let input = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        XCTAssertEqual(input.string, "Public Secret")
        XCTAssertEqual(input.selectedRange().length, input.string.utf16.count)
    }

    func testPageBoundaryAloneCanClipALabel() throws {
        doc.page.crop = label("Public").rect
        let mark = try XCTUnwrap(canvas.selection)
        XCTAssertNil(mark.mask)
        InlineText.begin(in: editor, mark: mark, at: canvas.crop.middle, index: 0)
        XCTAssertFalse(InlineText.isEditing(in: editor))
        try assertCannotRefit()
    }

    func testRedactionAndOpaqueShapesPreventEditingAndPreview() throws {
        let mark = label("Public Secret")
        let edge = CGPoint(x: label("Public").rect.maxX, y: origin.y)
        for (tool, style) in [(Tool.blur, 0), (.rect, 2), (.oval, 1)] {
            doc.page.marks = [mark, Mark(tool: tool, a: edge, b: mark.b, style: style)]
            editor.text(at: label("Public").rect.middle, index: 0)
            XCTAssertFalse(InlineText.isEditing(in: editor))
            XCTAssertTrue(try XCTUnwrap(warnings.last).contains("covers"))
            try assertCannotRefit()
        }
        XCTAssertFalse(doc.canUndo)
    }

    func testThickOutlinesProtectTextWhenTheOpeningDisappears() throws {
        let mark = label("Public Secret")
        let center = mark.rect.middle
        let clipboard = EditorClipboard(.withUniqueName())
        defer { clipboard.board.releaseGlobally() }
        for tool in [Tool.rect, .oval] {
            let cover = Mark(
                tool: tool, a: center.shifted(-30, -14), b: center.shifted(30, 14), color: 0, weight: 14)
            doc.page.marks = [mark, cover]
            let image = try XCTUnwrap(doc.rendered())
            XCTAssertEqual(PixelMap.format(PixelMap(image).color(at: center), as: "HEX"), "#000000")
            XCTAssertFalse(canvas.writeMark(mark, to: clipboard))
            editor.text(at: origin, index: 0)
            XCTAssertFalse(InlineText.isEditing(in: editor))
            XCTAssertNil(clipboard.image)
        }
    }

    func testVisibleLabelInsideCropCanStillBeEditedAndRestyled() throws {
        let mark = label("Public Secret")
        let cover = Mark(tool: .rect, a: origin, b: mark.b, style: 2)
        var masked = cover
        masked.mask = .zero
        doc.page.marks = [
            cover, mark, masked, Mark(tool: .rect, a: origin, b: mark.b),
            Mark(tool: .oval, a: origin, b: mark.b, opacity: 0.5, style: 1),
        ]
        doc.crop(to: mark.rect.insetBy(dx: -10, dy: -10))
        canvas.selected = 1
        canvas.fit(actual: true)
        editor.text(at: mark.rect.middle, index: 1)
        let input = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        input.insertText("Public", replacementRange: input.selectedRange())
        InlineText.commit(in: editor)
        editor.applyStrokeChange(.weight(3), from: editor.weight)
        editor.nextStyle()
        XCTAssertEqual(canvas.selection?.text, "Public")
        XCTAssertEqual(canvas.selection?.weight, 3)
        XCTAssertEqual(canvas.selection?.style, 1)
        XCTAssertTrue(warnings.isEmpty)
    }

    func testClippedCounterCannotChangeThroughDigitsGripOrKeyboardResize() throws {
        let end = origin.shifted(44, 44)
        let counter = Mark(tool: .counter, a: origin, b: end, text: "23")
        doc.page.marks = [counter]
        doc.crop(to: CGRect(x: 40, y: 0, width: 160, height: 160))
        canvas.fit(actual: true)
        let revision = doc.revision
        for (text, code, flags) in [("7", UInt16(26), NSEvent.ModifierFlags()), ("", 123, .command)] {
            let event = try XCTUnwrap(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 1,
                    windowNumber: editor.window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            canvas.keyDown(with: event)
        }
        func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            try XCTUnwrap(
                NSEvent.mouseEvent(
                    with: type, location: canvas.convert(canvas.screen(point), to: nil), modifierFlags: [],
                    timestamp: 2, windowNumber: editor.window.windowNumber, context: nil, eventNumber: 0,
                    clickCount: 1, pressure: 1))
        }
        canvas.mouseDown(with: try mouse(.leftMouseDown, end))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, end.shifted(-12, -12)))
        canvas.mouseUp(with: try mouse(.leftMouseUp, end.shifted(-12, -12)))
        XCTAssertEqual(warnings.count, 3)
        XCTAssertEqual(canvas.selection?.text, "23")
        XCTAssertEqual(canvas.selection?.rect, counter.rect)
        XCTAssertEqual(doc.revision, revision)
        XCTAssertFalse(canvas.isDragging)
    }

    func testCoveredCounterDoesNotOpenInspector() throws {
        let end = origin.shifted(44, 44)
        doc.page.marks = [
            Mark(tool: .counter, a: origin, b: end, text: "23"),
            Mark(tool: .blur, a: origin.shifted(22, 0), b: end),
        ]
        canvas.refresh()
        editor.text(at: origin, index: 0)
        XCTAssertNil(editor.window.attachedSheet)
        XCTAssertEqual(warnings.count, 1)
        try assertCannotRefit()
    }
}
