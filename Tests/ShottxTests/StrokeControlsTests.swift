import AppKit
import XCTest

@testable import Shottx

@MainActor
final class StrokeControlsTests: XCTestCase {
    private var editor: Editor!
    private var canvas: Canvas { editor.canvas }
    private var doc: Document { editor.doc }

    override func setUp() async throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 200)
        let image = try XCTUnwrap(
            Raster.render(size: bounds.size) { context in
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(bounds)
            })
        editor = Editor(doc: Document(image))
        doc.page.marks = [
            Mark(tool: .rect, a: CGPoint(x: 10, y: 20), b: CGPoint(x: 180, y: 120), color: 0),
            Mark(tool: .rect, a: CGPoint(x: 40, y: 20), b: CGPoint(x: 80, y: 40), color: 0x0000ff, style: 2),
        ]
        canvas.selected = 0
        canvas.fit()
    }

    override func tearDown() async throws {
        guard let editor else { return }
        InlineText.cancel(in: editor)
        editor.window.delegate = nil
        editor.window.close()
        self.editor = nil
    }

    private func slide(_ slider: NSSlider, to value: Double) {
        slider.doubleValue = value
        XCTAssertTrue(slider.sendAction(slider.action, to: slider.target))
    }

    private func pixel(_ x: CGFloat, _ y: CGFloat) throws -> String {
        let image = try XCTUnwrap(Raster.render(size: canvas.bounds.size) { _ in canvas.draw(canvas.bounds) })
        return PixelMap.format(PixelMap(image).color(at: canvas.screen(CGPoint(x: x, y: y))), as: "HEX")
    }

    func testFractionalDragPaintsInLayerOrderBeforeMouseUpAndCommitsOnce() throws {
        XCTAssertTrue(editor.weight.isContinuous)
        var saves = 0
        doc.onCommit = { saves += 1 }
        let crop = doc.page.crop
        let footer = editor.footer.frame
        editor.beginStrokeTracking(editor.weight)
        slide(editor.weight, to: 5.25)
        XCTAssertEqual(try pixel(110, 28), "#FFFFFF")
        slide(editor.weight, to: 12.75)
        XCTAssertEqual(editor.strokePreview?.mark.weight, 12.75)
        XCTAssertEqual(try pixel(110, 28), "#000000")
        XCTAssertEqual(try pixel(60, 28), "#0000FF")
        canvas.refresh()
        XCTAssertEqual(editor.weight.doubleValue, 12.75)
        XCTAssertEqual(editor.footer.frame, footer)
        XCTAssertEqual(canvas.selected, 0)
        XCTAssertEqual(doc.page.marks[0].weight, 4)
        XCTAssertEqual(doc.page.crop, crop)
        XCTAssertEqual(saves, 0)
        slide(editor.weight, to: 6.25)
        editor.endStrokeTracking(editor.weight)
        XCTAssertNil(editor.strokePreview)
        XCTAssertEqual(canvas.selection?.weight, 6.25)
        XCTAssertEqual(canvas.weight, 6.25)
        XCTAssertEqual(doc.page.crop, crop)
        XCTAssertEqual(saves, 1)
        doc.undo()
        XCTAssertEqual(canvas.selection?.weight, 4)
        doc.undo(true)
        XCTAssertEqual(canvas.selection?.weight, 6.25)
    }

    func testOpacityAndColorHaveIndependentGestures() throws {
        XCTAssertTrue(editor.alpha.isContinuous)
        XCTAssertTrue(editor.swatch.isContinuous)
        editor.beginStrokeTracking(editor.alpha)
        slide(editor.alpha, to: 10)
        slide(editor.alpha, to: 50)
        XCTAssertEqual(editor.strokePreview?.mark.opacity, 0.5)
        XCTAssertTrue(["#7F7F7F", "#808080"].contains(try pixel(110, 22)))
        XCTAssertEqual(canvas.selection?.opacity, 1)
        XCTAssertEqual(doc.revision, 0)
        editor.endStrokeTracking(editor.alpha)
        editor.beginStrokeTracking(editor.swatch)
        for color in [NSColor.red, .green] {
            editor.swatch.color = color
            editor.changed(editor.swatch)
        }
        XCTAssertEqual(editor.strokePreview?.mark.color, 0x00ff00)
        XCTAssertTrue(["#7FFF7F", "#80FF80"].contains(try pixel(110, 22)))
        XCTAssertEqual(canvas.selection?.color, 0)
        XCTAssertEqual(doc.revision, 1)
        editor.endStrokeTracking(editor.swatch)
        XCTAssertEqual(doc.revision, 2)
        XCTAssertEqual(canvas.selection?.color, 0x00ff00)
        doc.undo()
        XCTAssertEqual(canvas.selection?.color, 0)
        XCTAssertEqual(canvas.selection?.opacity, 0.5)
        doc.undo()
        XCTAssertEqual(canvas.selection?.opacity, 1)
    }

    func testCancelAndRoundTripDiscardLateSamplesAndPreserveRedo() {
        slide(editor.weight, to: 9)
        editor.run("undo")
        canvas.selected = 0
        canvas.refresh()
        let revision = doc.revision
        editor.beginStrokeTracking(editor.weight)
        slide(editor.weight, to: 14)
        XCTAssertTrue(editor.cancelStrokeTracking())
        slide(editor.weight, to: 7)
        editor.endStrokeTracking(editor.weight)
        XCTAssertNil(editor.strokePreview)
        XCTAssertEqual(editor.weight.doubleValue, 4)
        XCTAssertEqual(canvas.selected, 0)
        editor.beginStrokeTracking(editor.weight)
        slide(editor.weight, to: 12)
        slide(editor.weight, to: 4)
        editor.endStrokeTracking(editor.weight)
        XCTAssertEqual(doc.revision, revision)
        doc.undo(true)
        XCTAssertEqual(canvas.selection?.weight, 9)
    }

    func testSelectionRevisionAndDocumentSwitchRejectLateActions() {
        editor.beginStrokeTracking(editor.weight)
        slide(editor.weight, to: 12)
        canvas.selected = 1
        canvas.refresh()
        slide(editor.weight, to: 6)
        editor.endStrokeTracking(editor.weight)
        XCTAssertEqual(doc.revision, 0)
        XCTAssertEqual(canvas.selected, 1)
        editor.beginStrokeTracking(editor.weight)
        slide(editor.weight, to: 7)
        canvas.edit { $0.color = 0x123456 }
        editor.endStrokeTracking(editor.weight)
        XCTAssertEqual(doc.revision, 1)
        XCTAssertEqual(canvas.selection?.color, 0x123456)
        XCTAssertEqual(canvas.selection?.weight, 4)
        let old = doc
        editor.beginStrokeTracking(editor.weight)
        slide(editor.weight, to: 15)
        editor.doc = Document(page: old.page, assets: old.assets)
        slide(editor.weight, to: 8)
        editor.endStrokeTracking(editor.weight)
        XCTAssertEqual(old.revision, 1)
        XCTAssertEqual(doc.revision, 0)
        XCTAssertEqual(canvas.selection?.weight, 4)
    }

    func testToolDefaultsAndDiscreteActionsRespectBlurOpacity() {
        canvas.choose(.line)
        editor.beginStrokeTracking(editor.weight)
        slide(editor.weight, to: 8.5)
        editor.endStrokeTracking(editor.weight)
        XCTAssertEqual(canvas.make(.line, .zero, .zero).weight, 8.5)
        XCTAssertEqual(doc.revision, 0)
        canvas.selected = 0
        canvas.refresh()
        slide(editor.weight, to: 6)
        XCTAssertEqual(doc.revision, 1)
        XCTAssertEqual(canvas.selection?.weight, 6)
        canvas.choose(.blur)
        slide(editor.alpha, to: 20)
        XCTAssertEqual(canvas.opacity, 1)
        XCTAssertEqual(doc.revision, 1)
    }

    func testResizingRotatedTextKeepsItsOriginAndOnlyExtendsTheFinalCrop() throws {
        let origin = CGPoint(x: 266, y: 20)
        var mark = Mark(tool: .text, a: origin, b: origin, text: "Size", turns: 1)
        let size = Ink.textSize(mark)
        mark.a = origin.shifted(size.width, 0)
        mark.b = origin.shifted(0, size.height)
        doc.page.marks[0] = mark
        canvas.refresh()
        let crop = canvas.crop
        editor.beginStrokeTracking(editor.weight)
        slide(editor.weight, to: 16)
        let preview = try XCTUnwrap(editor.strokePreview?.mark)
        XCTAssertEqual(preview.rect.origin, mark.rect.origin)
        XCTAssertEqual(preview.rect.size, Ink.textSize(preview))
        XCTAssertEqual(canvas.crop, crop)
        slide(editor.weight, to: 3)
        editor.endStrokeTracking(editor.weight)
        XCTAssertEqual(canvas.selection?.rect.origin, mark.rect.origin)
        XCTAssertEqual(canvas.crop, crop)
        doc.undo()
        XCTAssertEqual(canvas.selection?.a, mark.a)
        XCTAssertEqual(canvas.selection?.b, mark.b)
    }

    private func pasteRotatedCaption() throws -> Mark {
        let clipboard = EditorClipboard(.withUniqueName())
        defer { clipboard.board.releaseGlobally() }
        clipboard.board.clearContents()
        let caption = "A long caption pasted into a narrow selection before rotating the image"
        XCTAssertTrue(clipboard.board.setString(caption, forType: .string))
        canvas.choose(.select)
        canvas.area = CGRect(x: 176, y: 80, width: 80, height: 36)
        canvas.paste(from: clipboard)
        doc.rotate(clockwise: true)
        canvas.fit(actual: true)
        let mark = try XCTUnwrap(canvas.selection)
        XCTAssertEqual(mark.text, caption)
        XCTAssertEqual(mark.turns, 1)
        XCTAssertEqual(mark.rect.height, 80, accuracy: 0.01)
        XCTAssertLessThan(mark.rect.height, Ink.textSize(mark).height)
        return mark
    }

    private func assertFitted(
        _ mark: Mark, like original: Mark, file: StaticString = #filePath, line: UInt = #line
    ) {
        // The paste was width-limited before the quarter turn.
        let scale = original.rect.height / Ink.textSize(original).height
        let size = Ink.textSize(mark)
        XCTAssertEqual(mark.turns, original.turns, file: file, line: line)
        XCTAssertEqual(mark.rect.origin, original.rect.origin, file: file, line: line)
        XCTAssertEqual(mark.rect.width, size.width * scale, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(mark.rect.height, size.height * scale, accuracy: 0.001, file: file, line: line)
    }

    private func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) throws {
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: editor.window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        try XCTUnwrap(editor.window.firstResponder).keyDown(with: event)
    }

    func testFittedCaptionKeepsScaleAcrossInlineCommitKeyboardStylesAndSliders() throws {
        let original = try pasteRotatedCaption()
        let crop = canvas.crop, revision = doc.revision
        editor.text(at: original.rect.middle, index: canvas.selected)
        let input = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        slide(editor.weight, to: 6.25)
        editor.nextStyle()
        let boxed = try XCTUnwrap(InlineText.draft(in: editor))
        XCTAssertEqual(boxed.weight, 6.25)
        XCTAssertEqual(boxed.style, 1)
        assertFitted(boxed, like: original)
        slide(editor.alpha, to: 60)
        XCTAssertEqual(InlineText.draft(in: editor)?.rect, boxed.rect)
        XCTAssertTrue(editor.window.firstResponder === input)
        XCTAssertEqual(doc.revision, revision)
        try key(36, "\r")
        XCTAssertTrue(editor.window.firstResponder === canvas)
        XCTAssertEqual(doc.revision, revision + 1)
        XCTAssertEqual(canvas.selection?.rect, boxed.rect)
        XCTAssertEqual(canvas.selection?.opacity, 0.6)
        XCTAssertEqual(canvas.crop, crop)

        try key(36, "\r", .command)
        let outlined = try XCTUnwrap(canvas.selection)
        XCTAssertEqual(outlined.style, 2)
        assertFitted(outlined, like: original)
        XCTAssertNil(editor.strokeTracking)
        slide(editor.alpha, to: 35)
        XCTAssertEqual(canvas.selection?.opacity, 0.35)
        XCTAssertEqual(canvas.selection?.rect, outlined.rect)
        XCTAssertEqual(doc.revision, revision + 3)

        editor.beginStrokeTracking(editor.weight)
        slide(editor.weight, to: 16)
        let overshoot = try XCTUnwrap(editor.strokePreview?.mark)
        assertFitted(overshoot, like: original)
        XCTAssertFalse(crop.contains(overshoot.footprint))
        slide(editor.weight, to: 5.5)
        let preview = try XCTUnwrap(editor.strokePreview?.mark)
        assertFitted(preview, like: original)
        XCTAssertEqual(canvas.selection?.rect, outlined.rect)
        XCTAssertEqual(doc.revision, revision + 3)
        XCTAssertEqual(canvas.crop, crop)
        editor.endStrokeTracking(editor.weight)
        XCTAssertEqual(doc.revision, revision + 4)
        XCTAssertEqual(canvas.selection?.rect, preview.rect)
        XCTAssertEqual(canvas.selection?.weight, 5.5)
        XCTAssertEqual(canvas.crop, crop)

        doc.undo()
        XCTAssertEqual(canvas.selection?.rect, outlined.rect)
        XCTAssertEqual(canvas.selection?.opacity, 0.35)
        doc.undo()
        XCTAssertEqual(canvas.selection?.opacity, 0.6)
        doc.undo()
        XCTAssertEqual(canvas.selection?.rect, boxed.rect)
        XCTAssertEqual(canvas.selection?.style, 1)
        doc.undo()
        XCTAssertEqual(canvas.selection?.a, original.a)
        XCTAssertEqual(canvas.selection?.b, original.b)
        XCTAssertEqual(canvas.crop, crop)
    }

    func testFittedCaptionExtendsCropOnlyOnReleaseAndEscapePreservesRedo() throws {
        let original = try pasteRotatedCaption()
        let crop = canvas.crop
        editor.beginStrokeTracking(editor.weight)
        slide(editor.weight, to: 16)
        slide(editor.weight, to: 14)
        let preview = try XCTUnwrap(editor.strokePreview?.mark)
        assertFitted(preview, like: original)
        XCTAssertEqual(canvas.crop, crop)
        editor.endStrokeTracking(editor.weight)
        let extended = crop.union(preview.footprint)
        XCTAssertNotEqual(extended, crop)
        XCTAssertEqual(canvas.crop, extended)
        XCTAssertEqual(canvas.selection?.rect, preview.rect)
        doc.undo()
        canvas.refresh()
        let revision = doc.revision
        XCTAssertEqual(canvas.crop, crop)

        editor.beginStrokeTracking(editor.weight)
        slide(editor.weight, to: 16)
        try key(53, "\u{1b}")
        slide(editor.weight, to: 12)
        editor.endStrokeTracking(editor.weight)
        XCTAssertEqual(editor.weight.doubleValue, original.weight)
        XCTAssertEqual(canvas.selection?.a, original.a)
        XCTAssertEqual(canvas.selection?.b, original.b)
        XCTAssertEqual(doc.revision, revision)
        XCTAssertEqual(canvas.crop, crop)
        doc.undo(true)
        XCTAssertEqual(canvas.selection?.rect, preview.rect)
        XCTAssertEqual(canvas.crop, extended)
    }

    func testInlineSizingPreservesFocusAndOnlyCommitsWithText() throws {
        let point = CGPoint(x: 30, y: 40)
        let mark = Mark(tool: .text, a: point, b: point, text: "Sample")
        InlineText.begin(in: editor, mark: mark, at: point, index: nil)
        let input = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        let footer = editor.footer.frame
        editor.beginStrokeTracking(editor.weight)
        slide(editor.weight, to: 8)
        XCTAssertTrue(editor.cancelStrokeTracking())
        editor.endStrokeTracking(editor.weight)
        XCTAssertEqual(InlineText.draft(in: editor)?.weight, mark.weight)
        XCTAssertTrue(editor.window.firstResponder === input)
        editor.beginStrokeTracking(editor.weight)
        slide(editor.weight, to: 11.5)
        let draft = try XCTUnwrap(InlineText.draft(in: editor))
        XCTAssertEqual(draft.rect.size, Ink.textSize(draft))
        XCTAssertEqual(draft.weight, 11.5)
        XCTAssertTrue(editor.window.firstResponder === input)
        XCTAssertEqual(editor.footer.frame, footer)
        editor.endStrokeTracking(editor.weight)
        XCTAssertTrue(editor.window.firstResponder === input)
        XCTAssertEqual(doc.revision, 0)
        InlineText.commit(in: editor)
        XCTAssertEqual(doc.revision, 1)
        XCTAssertEqual(canvas.selection?.weight, 11.5)
    }
}
