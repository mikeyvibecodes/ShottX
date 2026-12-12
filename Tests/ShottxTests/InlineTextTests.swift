import AppKit
import ImageIO
import XCTest

@testable import Shottx

@MainActor
final class InlineTextTests: XCTestCase {
    private var editor: Editor!
    private var canvas: Canvas { editor.canvas }
    private var doc: Document { editor.doc }
    private let anchor = CGPoint(x: 54, y: 48)

    override func setUp() async throws {
        _ = NSApplication.shared
        let box = CGRect(x: 0, y: 0, width: 480, height: 300)
        let image = try XCTUnwrap(
            Raster.render(size: box.size) { ctx in
                ctx.setFillColor(gray: 1, alpha: 1)
                ctx.fill(box)
                ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
                ctx.fill(CGRect(origin: anchor, size: CGSize(width: 10, height: 10)))
            })
        editor = Editor(doc: Document(image))
        canvas.snap = false
        canvas.fit(actual: true)
    }

    override func tearDown() async throws {
        guard let editor else { return }
        InlineText.cancel(in: editor)
        editor.window.delegate = nil
        editor.window.close()
        self.editor = nil
    }

    private func mouse(_ type: NSEvent.EventType, at point: CGPoint, clicks: Int = 1) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.mouseEvent(
                with: type, location: canvas.convert(canvas.screen(point), to: nil), modifierFlags: [],
                timestamp: 0, windowNumber: editor.window.windowNumber, context: nil, eventNumber: 0,
                clickCount: clicks, pressure: 1))
    }

    private func key(
        _ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = [], isARepeat: Bool = false
    ) throws {
        let input = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: editor.window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: isARepeat, keyCode: code))
        if flags.contains(.command) {
            XCTAssertTrue(input.performKeyEquivalent(with: event))
        } else {
            input.keyDown(with: event)
        }
    }

    private func newText(_ string: String) throws -> NSTextView {
        canvas.choose(.text)
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: anchor))
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: anchor))
        XCTAssertNil(editor.window.attachedSheet)
        let input = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        XCTAssertTrue(input.isDescendant(of: canvas))
        XCTAssertTrue(input.isEditable && input.isSelectable)
        if !string.isEmpty { input.insertText(string, replacementRange: input.selectedRange()) }
        return input
    }

    private func gripPoint(_ overlay: InlineText) -> CGPoint {
        canvas.image(CGPoint(x: overlay.frame.minX + 9, y: overlay.frame.midY))
    }

    func testTypeSampleAndStyleBeforeCommittingOnce() throws {
        let input = try newText("Blue")
        let single = try XCTUnwrap(InlineText.draft(in: editor))
        try key(36, "\r", .shift)
        try key(48, "\t")
        XCTAssertEqual(input.string, "Blue\n#0000FF")
        XCTAssertTrue(
            InlineText.edit(in: editor) {
                $0.style = 1
                $0.weight = 8
                $0.opacity = 0.6
                $0.color = 0xff0000
            })
        let draft = try XCTUnwrap(InlineText.draft(in: editor))
        XCTAssertEqual(draft.rect.origin, anchor)
        XCTAssertEqual(draft.rect.size, Ink.textSize(draft))
        XCTAssertGreaterThan(draft.rect.height, single.rect.height)
        XCTAssertTrue(doc.page.marks.isEmpty)
        XCTAssertEqual(doc.revision, 0)
        XCTAssertTrue(editor.window.firstResponder === input)

        try key(36, "\r")
        XCTAssertTrue(editor.window.firstResponder === canvas)
        XCTAssertFalse(InlineText.isEditing(in: editor))
        XCTAssertEqual(doc.revision, 1)
        let committed = try XCTUnwrap(canvas.selection)
        XCTAssertEqual(committed.text, "Blue\n#0000FF")
        XCTAssertEqual(committed.rect, draft.rect)
        XCTAssertEqual(committed.style, 1)
        XCTAssertEqual(committed.weight, 8)
        XCTAssertEqual(committed.opacity, 0.6)
        XCTAssertEqual(committed.color, 0xff0000)
        doc.undo()
        XCTAssertTrue(doc.page.marks.isEmpty)
        doc.undo(true)
        XCTAssertEqual(doc.page.marks.first?.text, committed.text)
    }

    func testRotatedTextFollowsZoomAndUsesItsOriginInsteadOfDoubleClick() throws {
        _ = try newText("Before")
        try key(36, "\r")
        doc.rotate(clockwise: true)
        canvas.choose(.select)
        canvas.fit()
        let old = try XCTUnwrap(doc.page.marks.first)
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: old.rect.middle, clicks: 2))
        let input = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        XCTAssertEqual(InlineText.editedIndex(in: editor), 0)
        XCTAssertEqual(input.selectedRange(), NSRange(location: 0, length: old.text.utf16.count))
        input.insertText("A much longer annotation", replacementRange: input.selectedRange())
        canvas.scale(1.75, at: canvas.screen(old.rect.origin))
        let draft = try XCTUnwrap(InlineText.draft(in: editor))
        XCTAssertEqual(draft.rect.origin, old.rect.origin)
        XCTAssertEqual(draft.rect.size, Ink.textSize(draft))
        XCTAssertGreaterThan(draft.rect.height, draft.rect.width)
        let view = input.convert(input.bounds, to: canvas)
        let origin = canvas.screen(old.rect.origin)
        XCTAssertEqual(view.minX, origin.x, accuracy: 0.01)
        XCTAssertEqual(view.minY, origin.y, accuracy: 0.01)
        XCTAssertEqual(view.width, draft.rect.width * canvas.zoom, accuracy: 0.01)
        XCTAssertEqual(view.height, draft.rect.height * canvas.zoom, accuracy: 0.01)
        XCTAssertEqual(doc.page.marks.first?.text, old.text)

        try key(36, "\r", .command)
        XCTAssertEqual(doc.page.marks.first?.rect, draft.rect)
        XCTAssertEqual(doc.page.marks.first?.text, draft.text)
        doc.undo()
        XCTAssertEqual(doc.page.marks.first?.text, old.text)
        doc.undo(true)
        XCTAssertEqual(doc.page.marks.first?.rect, draft.rect)
    }

    private func pasteFittedText() throws {
        let clipboard = EditorClipboard(.withUniqueName())
        defer { clipboard.board.releaseGlobally() }
        clipboard.board.clearContents()
        XCTAssertTrue(
            clipboard.board.setString("A long single line fitted into a small selection", forType: .string))
        canvas.area = CGRect(x: 375, y: 120, width: 100, height: 40)
        canvas.paste(from: clipboard)
        let pasted = try XCTUnwrap(canvas.selection)
        XCTAssertEqual(pasted.rect.width, 100, accuracy: 0.01)
        XCTAssertLessThan(pasted.rect.width, Ink.textSize(pasted).width)
    }

    func testRecoloringFittedTextPreservesFrameAndExportAcrossRotationAndUndo() throws {
        try pasteFittedText()
        for turn in 0...1 {
            if turn == 1 { doc.rotate(clockwise: true) }
            canvas.fit(actual: true)
            let original = try XCTUnwrap(doc.page.marks.first)
            let crop = doc.page.crop
            let revision = doc.revision
            let layout = Ink.TextLayout(original)
            XCTAssertEqual(original.turns, turn)
            canvas.mouseDown(with: try mouse(.leftMouseDown, at: original.rect.middle, clicks: 2))
            let input = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
            XCTAssertEqual(InlineText.draft(in: editor)?.rect, original.rect)
            XCTAssertEqual(doc.page.crop, crop)
            canvas.scale(1.75, at: canvas.screen(original.rect.middle))
            XCTAssertEqual(input.bounds.width, layout.size.width, accuracy: 0.01)
            XCTAssertEqual(input.bounds.height, layout.size.height, accuracy: 0.01)
            let view = input.convert(input.bounds, to: canvas)
            XCTAssertEqual(view.width, original.rect.width * canvas.zoom, accuracy: 0.01)
            XCTAssertEqual(view.height, original.rect.height * canvas.zoom, accuracy: 0.01)

            let color = original.color ^ 0xffffff
            editor.applyStrokeChange(.color(color), from: editor.swatch)
            XCTAssertEqual(InlineText.draft(in: editor)?.rect, original.rect)
            XCTAssertEqual(doc.page.crop, crop)
            try key(36, "\r")
            XCTAssertEqual(doc.revision, revision + 1)
            XCTAssertEqual(doc.page.marks.first?.color, color)
            XCTAssertEqual(doc.page.marks.first?.rect, original.rect)
            XCTAssertEqual(doc.page.crop, crop)
            let png = try Export.png(XCTUnwrap(doc.rendered()))
            let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
            XCTAssertEqual(try XCTUnwrap(Raster.decode(source)).pixels.size, crop.size)

            doc.undo()
            XCTAssertEqual(doc.page.marks.first?.color, original.color)
            XCTAssertEqual(doc.page.marks.first?.rect, original.rect)
            XCTAssertEqual(doc.page.crop, crop)
            doc.undo(true)
            XCTAssertEqual(doc.page.marks.first?.color, color)
            XCTAssertEqual(doc.page.marks.first?.rect, original.rect)
            XCTAssertEqual(doc.page.crop, crop)
        }
    }

    func testFittedTextRetainsScaleWhenTypingAndChangingWeight() throws {
        try pasteFittedText()
        let original = try XCTUnwrap(canvas.selection)
        let scale = original.rect.width / Ink.textSize(original).width
        editor.text(at: original.rect.middle, index: 0)
        let input = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        editor.applyStrokeChange(.opacity(0.5), from: editor.alpha)
        XCTAssertEqual(InlineText.draft(in: editor)?.rect, original.rect)
        input.insertText("Short", replacementRange: input.selectedRange())
        editor.applyStrokeChange(.weight(8), from: editor.weight)
        try key(36, "\r")
        let edited = try XCTUnwrap(canvas.selection)
        let size = Ink.textSize(edited)
        XCTAssertEqual(edited.text, "Short")
        XCTAssertEqual(edited.opacity, 0.5)
        XCTAssertEqual(edited.weight, 8)
        XCTAssertEqual(edited.rect.origin, original.rect.origin)
        XCTAssertEqual(edited.rect.width, size.width * scale, accuracy: 0.01)
        XCTAssertEqual(edited.rect.height, size.height * scale, accuracy: 0.01)
    }

    func testRotatedResizedLabelCentersSelectionAndRecoversFrameAfterTypingUndo() throws {
        var label = Mark(tool: .text, a: anchor, b: anchor, text: "Original")
        let layout = Ink.TextLayout(label)
        label.b = anchor.shifted(layout.size.width + 40, layout.size.height + 16)
        canvas.addMark(label)
        doc.rotate(clockwise: true)
        canvas.fit()
        let original = try XCTUnwrap(doc.page.marks.first)
        editor.text(at: original.rect.middle, index: 0)
        let input = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        canvas.scale(1.75, at: canvas.screen(original.rect.middle))
        let manager = try XCTUnwrap(input.layoutManager)
        manager.ensureLayout(for: try XCTUnwrap(input.textContainer))
        let baseline = input.textContainerOrigin.y + manager.location(forGlyphAt: 0).y
        XCTAssertEqual(input.textContainerOrigin.x, layout.baseline.x + 20, accuracy: 1)
        XCTAssertEqual(baseline, layout.baseline.y + 8, accuracy: 1)

        input.insertText("New", replacementRange: input.selectedRange())
        input.breakUndoCoalescing()
        try key(6, "z", .command)
        XCTAssertEqual(input.string, original.text)
        editor.applyStrokeChange(.opacity(0.5), from: editor.alpha)
        try key(36, "\r")
        XCTAssertEqual(canvas.selection?.a, original.a)
        XCTAssertEqual(canvas.selection?.b, original.b)
        XCTAssertEqual(canvas.selection?.opacity, 0.5)
    }

    func testPreviewMatchesExportWithoutDoublePaintingTheGlyphs() throws {
        let input = try newText("Test 👋")
        let overlay = try XCTUnwrap(input.superview as? InlineText)
        for style in 0...2 {
            InlineText.edit(in: editor) {
                $0.style = style
                $0.opacity = 0.6
            }
            let mark = try XCTUnwrap(InlineText.draft(in: editor))
            let frame = input.convert(input.bounds, to: overlay)
            let preview = try XCTUnwrap(
                Raster.render(size: mark.rect.size) { context in
                    context.translateBy(x: -frame.minX, y: -frame.minY)
                    overlay.draw(overlay.bounds)
                    context.translateBy(x: frame.minX, y: frame.minY)
                    input.draw(input.bounds)
                })
            let rendered = try XCTUnwrap(
                Raster.render(size: mark.rect.size) { context in
                    context.translateBy(x: -mark.rect.minX, y: -mark.rect.minY)
                    doc.draw(mark, in: context, bounds: mark.rect)
                })
            XCTAssertTrue(CFEqual(preview.dataProvider?.data, rendered.dataProvider?.data), "Style \(style)")
        }
    }

    func testMultilineSelectionStaysAlignedWhenTheSizeChanges() throws {
        let input = try newText("First\n👋\nThird\nLast")
        let manager = try XCTUnwrap(input.layoutManager)
        let container = try XCTUnwrap(input.textContainer)
        for size in [1.0, 4, 8.5] {
            InlineText.edit(in: editor) { $0.weight = size }
            let layout = Ink.TextLayout(try XCTUnwrap(InlineText.draft(in: editor)))
            manager.ensureLayout(for: container)
            let index = (input.string as NSString).range(of: "Last").location
            let glyph = manager.glyphIndexForCharacter(at: index)
            let fragment = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let baseline = fragment.minY + manager.location(forGlyphAt: glyph).y + input.textContainerOrigin.y
            XCTAssertEqual(baseline, layout.baseline.y + 3 * layout.step, accuracy: 1)
        }
    }

    func testGripDragsInImagePixelsAndEscapePreservesOriginal() throws {
        _ = try newText("Move me")
        InlineText.commit(in: editor)
        let original = try XCTUnwrap(canvas.selection)
        editor.text(at: original.rect.middle, index: 0)
        let input = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        let overlay = try XCTUnwrap(input.superview as? InlineText)
        canvas.scale(2, at: canvas.screen(original.rect.middle))
        let start = gripPoint(overlay)
        let root = try XCTUnwrap(editor.window.contentView)
        XCTAssertTrue(root.hitTest(canvas.convert(canvas.screen(start), to: nil)) === overlay)
        XCTAssertTrue(root.hitTest(input.convert(input.bounds.middle, to: nil)) === input)
        overlay.mouseDown(with: try mouse(.leftMouseDown, at: start))
        overlay.mouseDragged(with: try mouse(.leftMouseDragged, at: start.shifted(14, -7)))
        XCTAssertEqual(InlineText.draft(in: editor)?.rect.origin, anchor.shifted(14, -7))
        canvas.scale(1.5, at: canvas.screen(start.shifted(14, -7)))
        overlay.mouseUp(with: try mouse(.leftMouseUp, at: start.shifted(18, -8)))
        XCTAssertEqual(InlineText.draft(in: editor)?.rect.origin, anchor.shifted(18, -8))
        XCTAssertTrue(editor.window.firstResponder === input)
        XCTAssertEqual(doc.page.marks.first?.rect, original.rect)
        try key(53, "\u{1b}")
        XCTAssertFalse(InlineText.isEditing(in: editor))
        XCTAssertTrue(editor.window.firstResponder === canvas)
        XCTAssertEqual(doc.revision, 1)
        XCTAssertEqual(doc.page.marks.first?.rect, original.rect)
    }

    func testGripIgnoresClickJitterAndTransparentSpaceBesideMultilineText() throws {
        let input = try newText("First\nSecond\nThird")
        let overlay = try XCTUnwrap(input.superview as? InlineText)
        let root = try XCTUnwrap(editor.window.contentView)
        let gap = CGPoint(x: overlay.frame.minX + 9, y: overlay.frame.minY + 8)
        XCTAssertTrue(root.hitTest(canvas.convert(gap, to: nil)) === canvas)

        canvas.scale(0.25)
        let start = gripPoint(overlay)
        overlay.mouseDown(with: try mouse(.leftMouseDown, at: start))
        overlay.mouseUp(with: try mouse(.leftMouseUp, at: start.shifted(4, 0)))
        XCTAssertEqual(InlineText.draft(in: editor)?.rect.origin, anchor)
        XCTAssertTrue(editor.window.firstResponder === input)
    }

    func testEscapeAndWindowResignationCancelOnlyTheActiveGripDrag() throws {
        let input = try newText("Keep typing")
        let overlay = try XCTUnwrap(input.superview as? InlineText)
        let start = gripPoint(overlay)
        let end = start.shifted(31, -9)
        for escape in [false, true] {
            overlay.mouseDown(with: try mouse(.leftMouseDown, at: start))
            overlay.mouseDragged(with: try mouse(.leftMouseDragged, at: end))
            XCTAssertEqual(InlineText.draft(in: editor)?.rect.origin, anchor.shifted(31, -9))
            if escape {
                try key(53, "\u{1b}")
                try key(53, "\u{1b}", isARepeat: true)
            } else {
                NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: editor.window)
            }
            overlay.mouseUp(with: try mouse(.leftMouseUp, at: end))
            XCTAssertEqual(InlineText.draft(in: editor)?.rect.origin, anchor)
            XCTAssertTrue(editor.window.firstResponder === input)
            XCTAssertEqual(doc.revision, 0)
        }
        try key(36, "\r")
        XCTAssertEqual(canvas.selection?.text, "Keep typing")
        XCTAssertEqual(canvas.selection?.rect.origin, anchor)
    }

    func testGripReleasePreservesLiveTypingAndStyleInOneEdit() throws {
        let input = try newText("Before")
        let overlay = try XCTUnwrap(input.superview as? InlineText)
        let start = gripPoint(overlay)
        let end = start.shifted(28, 13)
        overlay.mouseDown(with: try mouse(.leftMouseDown, at: start))
        overlay.mouseDragged(with: try mouse(.leftMouseDragged, at: end))
        input.insertText(" and after", replacementRange: input.selectedRange())
        editor.applyStrokeChange(.style(1), from: editor.style)
        overlay.mouseUp(with: try mouse(.leftMouseUp, at: end))
        let draft = try XCTUnwrap(InlineText.draft(in: editor))
        XCTAssertEqual(draft.rect.origin, anchor.shifted(28, 13))
        XCTAssertEqual(draft.text, "Before and after")
        XCTAssertEqual(draft.style, 1)
        XCTAssertEqual(draft.rect.size, Ink.textSize(draft))
        try key(36, "\r")
        XCTAssertEqual(canvas.selection?.rect, draft.rect)
        XCTAssertEqual(canvas.selection?.style, 1)
        doc.undo()
        XCTAssertTrue(doc.page.marks.isEmpty)
    }

    func testOriginalIsHiddenAndEscapeCancelsSliderBeforeText() throws {
        canvas.styles[.text] = 1
        _ = try newText("Original")
        InlineText.commit(in: editor)
        let old = try XCTUnwrap(canvas.selection)
        editor.text(at: old.rect.middle, index: 0)
        let input = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        input.insertText("Changed", replacementRange: input.selectedRange())
        let underneath = try XCTUnwrap(Raster.render(size: canvas.bounds.size) { _ in canvas.draw(canvas.bounds) })
        let pixel = PixelMap(underneath).color(at: canvas.screen(old.rect.middle))
        XCTAssertEqual(PixelMap.format(pixel, as: "HEX"), "#FFFFFF")
        editor.beginStrokeTracking(editor.weight)
        editor.weight.doubleValue = 11
        editor.changed(editor.weight)
        XCTAssertEqual(InlineText.draft(in: editor)?.weight, 11)
        try key(53, "\u{1b}")
        try key(53, "\u{1b}", isARepeat: true)
        editor.endStrokeTracking(editor.weight)
        XCTAssertEqual(InlineText.draft(in: editor)?.weight, old.weight)
        XCTAssertEqual(input.string, "Changed")
        XCTAssertTrue(editor.window.firstResponder === input)
        try key(53, "\u{1b}")
        XCTAssertEqual(canvas.selection?.text, "Original")
        XCTAssertEqual(doc.revision, 1)
        XCTAssertTrue(editor.window.firstResponder === canvas)
    }

    func testTypingUndoIsPrivateAndOutsideClickCommits() throws {
        let input = try newText("Editable")
        input.breakUndoCoalescing()
        try key(6, "z", .command)
        XCTAssertEqual(input.string, "")
        try key(6, "Z", [.command, .shift])
        XCTAssertEqual(input.string, "Editable")
        XCTAssertEqual(doc.revision, 0)
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: CGPoint(x: 380, y: 240)))
        XCTAssertEqual(doc.page.marks.map(\.text), ["Editable"])
        XCTAssertEqual(doc.revision, 1)
        XCTAssertNil(input.window)
    }

    func testBlankOrUnchangedInputDoesNotCreateHistory() throws {
        _ = try newText("  ")
        InlineText.commit(in: editor)
        XCTAssertEqual(doc.revision, 0)
        _ = try newText("Keep")
        InlineText.commit(in: editor)
        editor.text(at: anchor, index: 0)
        InlineText.commit(in: editor)
        editor.text(at: anchor, index: 0)
        let input = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        input.deleteBackward(nil)
        InlineText.commit(in: editor)
        XCTAssertEqual(doc.page.marks.map(\.text), ["Keep"])
        XCTAssertEqual(doc.revision, 1)
    }

    func testChangingDocumentOrRevisionRejectsStaleCommit() throws {
        let old = doc
        _ = try newText("Stale")
        editor.doc = Document(old.base)
        InlineText.commit(in: editor)
        XCTAssertTrue(old.page.marks.isEmpty)
        XCTAssertTrue(doc.page.marks.isEmpty)
        XCTAssertFalse(InlineText.isEditing(in: editor))

        _ = try newText("Original")
        InlineText.commit(in: editor)
        editor.text(at: anchor, index: 0)
        let input = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        input.insertText("Replacement", replacementRange: input.selectedRange())
        doc.undo()
        InlineText.commit(in: editor)
        XCTAssertFalse(InlineText.isEditing(in: editor))
        XCTAssertTrue(doc.page.marks.isEmpty)
        doc.undo(true)
        XCTAssertEqual(doc.page.marks.map(\.text), ["Original"])
    }
}
