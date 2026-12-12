import AppKit
import XCTest

@testable import Shottx

@MainActor
final class DirectManipulationTests: XCTestCase {
    private var editor: Editor!
    private var canvas: Canvas { editor.canvas }
    private var doc: Document { editor.doc }
    private let box = CGRect(x: 50, y: 40, width: 80, height: 32)
    private var label: Mark { Mark(tool: .text, a: box.origin, b: box.endPoint, text: "Note") }

    override func setUp() async throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 240)
        let image = try XCTUnwrap(Raster.render(size: bounds.size) { $0.clear(bounds) })
        editor = Editor(doc: Document(image))
        canvas.frame = CGRect(x: 0, y: 0, width: 400, height: 320)
        canvas.snap = false
        canvas.fit()
        canvas.choose(.text)
        doc.page.marks = [label]
    }

    override func tearDown() async throws {
        guard let editor else { return }
        InlineText.cancel(in: editor)
        editor.contrastJob?.cancel()
        editor.window.delegate = nil
        editor.window.close()
        self.editor = nil
    }

    private func mouse(
        _ type: NSEvent.EventType, _ point: CGPoint, _ flags: NSEvent.ModifierFlags = [], clicks: Int = 1
    ) throws {
        let event = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: type, location: canvas.convert(canvas.screen(point), to: nil), modifierFlags: flags,
                timestamp: 0, windowNumber: editor.window.windowNumber, context: nil,
                eventNumber: 0, clickCount: clicks, pressure: 1))
        switch type {
        case .leftMouseDown: canvas.mouseDown(with: event)
        case .leftMouseDragged: canvas.mouseDragged(with: event)
        case .leftMouseUp: canvas.mouseUp(with: event)
        default: XCTFail("Unexpected mouse event \(type)")
        }
    }

    private func drag(_ start: CGPoint, by dx: CGFloat, _ dy: CGFloat, _ flags: NSEvent.ModifierFlags = []) throws {
        try mouse(.leftMouseDown, start, flags)
        try mouse(.leftMouseDragged, start.shifted(dx, dy), flags)
        try mouse(.leftMouseUp, start.shifted(dx, dy), flags)
    }

    private func beginTyping(at point: CGPoint, reopening: Bool) throws -> NSTextView {
        for count in 1...(reopening ? 2 : 1) {
            try mouse(.leftMouseDown, point, clicks: count)
            try mouse(.leftMouseUp, point, clicks: count)
        }
        let input = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        XCTAssertTrue(input.isDescendant(of: canvas))
        return input
    }

    private func finishTyping(_ input: NSTextView, escape: Bool) throws {
        let key = escape ? "\u{1b}" : "\r"
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: editor.window.windowNumber, context: nil, characters: key,
                charactersIgnoringModifiers: key, isARepeat: false, keyCode: escape ? 53 : 36))
        input.keyDown(with: event)
        XCTAssertFalse(InlineText.isEditing(in: editor))
    }

    func testOptionDropCommitsNewAndReopenedTextBeforePlacingOverlay() throws {
        let patch = CGRect(x: 0, y: 0, width: 20, height: 20)
        let image = try XCTUnwrap(
            Raster.render(size: patch.size) { context in
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(patch)
            })
        for reopening in [false, true] {
            canvas.choose(.text)
            let revision = doc.revision
            let original = try XCTUnwrap(doc.rendered())
            let point = reopening ? box.middle : CGPoint(x: 300, y: 175)
            let input = try beginTyping(at: point, reopening: reopening)
            input.insertText("Caption", replacementRange: input.selectedRange())
            let draft = try XCTUnwrap(InlineText.draft(in: editor))
            let expected = reopening ? ["Caption"] : ["Note", "Caption"]
            canvas.overlay(image)

            XCTAssertNil(input.window)
            XCTAssertEqual(doc.revision, revision + 2)
            XCTAssertEqual(doc.page.marks.dropFirst().map(\.text), expected)
            XCTAssertEqual(doc.page.marks.last?.rect, draft.rect)
            XCTAssertEqual(doc.page.crop, original.pixels.union(draft.rect.integral))
            XCTAssertEqual(canvas.selection?.tool, .overlay)
            let origin = CGPoint(x: floor(canvas.crop.midX - patch.midX), y: floor(canvas.crop.midY - patch.midY))
            XCTAssertEqual(canvas.selection?.a, origin)
            let composite = try XCTUnwrap(doc.rendered())
            let withoutText = try XCTUnwrap(doc.rendered(excluding: doc.page.marks.count - 1))
            XCTAssertFalse(CFEqual(composite.dataProvider?.data, withoutText.dataProvider?.data))

            editor.run("undo")
            XCTAssertEqual(doc.page.marks.map(\.text), expected)
            let caption = try XCTUnwrap(doc.rendered())
            XCTAssertFalse(CFEqual(composite.dataProvider?.data, caption.dataProvider?.data))
            editor.run("undo")
            XCTAssertEqual(doc.page.marks.map(\.text), ["Note"])
            XCTAssertEqual(doc.page.crop, original.pixels)
            let restored = try XCTUnwrap(doc.rendered())
            XCTAssertTrue(CFEqual(original.dataProvider?.data, restored.dataProvider?.data))
        }
    }

    func testCopyButtonDescribesBlankNewAndReopenedTextBeforeCommit() throws {
        let copy = try XCTUnwrap(editor.quick.first { $0.identifier?.rawValue == "copy" })
        let clipboard = EditorClipboard(.withUniqueName())
        editor.clipboard = clipboard
        defer { clipboard.board.releaseGlobally() }
        var output: CGImage?
        editor.output = { command, image, _, _, _ in
            XCTAssertEqual(command, "copy")
            output = image
        }
        let point = CGPoint(x: 55, y: 145)
        let blank = try beginTyping(at: point, reopening: false)
        blank.insertText("  ", replacementRange: blank.selectedRange())
        XCTAssertEqual(copy.toolTip, "Copy entire image  ⇧⌘C")
        XCTAssertEqual(copy.accessibilityLabel(), "Copy entire image  ⇧⌘C")
        InlineText.commit(in: editor)
        guard canvas.selection == nil else { return XCTFail("Blank text left an annotation selected") }
        editor.run("copy")
        let png = try Export.png(XCTUnwrap(output))
        clipboard.board.clearContents()
        XCTAssertTrue(clipboard.board.setData(png, forType: .png))
        XCTAssertEqual(readPasteboard(clipboard.board)?.pixels, doc.page.crop)
        XCTAssertEqual(doc.revision, 0)

        for reopening in [false, true] {
            let input = try beginTyping(at: reopening ? box.middle : point, reopening: reopening)
            if !reopening { input.insertText("New", replacementRange: input.selectedRange()) }
            XCTAssertEqual(copy.toolTip, "Copy entire image  ⇧⌘C")
            XCTAssertEqual(copy.accessibilityLabel(), "Copy entire image  ⇧⌘C")
            let draft = try XCTUnwrap(InlineText.draft(in: editor))
            output = nil
            copy.performClick(nil)
            XCTAssertEqual(output?.pixels, doc.page.crop)
            let selected = try XCTUnwrap(canvas.selection)
            XCTAssertEqual(selected.text, reopening ? "Note" : "New")
            canvas.copy(nil)
            XCTAssertEqual(readPasteboard(clipboard.board)?.pixels.size, draft.rect.integral.size)
            XCTAssertEqual(copy.toolTip, "Copy entire image  ⇧⌘C")
        }

        output = nil
        let input = try beginTyping(at: box.middle, reopening: true)
        input.insertText("Changed", replacementRange: input.selectedRange())
        copy.performClick(nil)
        let whole = try XCTUnwrap(output)
        XCTAssertEqual(whole.pixels, doc.page.crop)
        XCTAssertEqual(doc.page.marks.first?.text, "Changed")
        let rendered = try XCTUnwrap(doc.rendered())
        XCTAssertTrue(CFEqual(whole.dataProvider?.data, rendered.dataProvider?.data))
    }

    func testDoubleClickOnLowerTextPreservesLayersAndRedoUntilAnActualEdit() throws {
        var boxed = label
        boxed.style = 1
        boxed.b = box.endPoint.shifted(40, 0)
        let arrow = Mark(tool: .arrow, a: CGPoint(x: 265, y: 96), b: CGPoint(x: 150, y: 56), color: 0x0000ff)
        doc.page.marks = [boxed, arrow]
        canvas.addMark(Mark(tool: .rect, a: CGPoint(x: 180, y: 130), b: CGPoint(x: 220, y: 180)))
        editor.run("undo")
        canvas.choose(.text)
        canvas.scale(0.25)
        let point = CGPoint(x: 66, y: box.midY)
        let revision = doc.revision
        let original = try XCTUnwrap(doc.rendered())
        XCTAssertTrue(doc.canRedo)
        for escape in [true, false] {
            let input = try beginTyping(at: point, reopening: true)
            XCTAssertEqual(InlineText.editedIndex(in: editor), 0)
            if escape { input.insertText("Discard", replacementRange: input.selectedRange()) }
            try finishTyping(input, escape: escape)
            XCTAssertEqual(doc.page.marks.map(\.tool), [.text, .arrow])
            XCTAssertEqual(doc.revision, revision)
            XCTAssertTrue(doc.canRedo)
            let rendered = try XCTUnwrap(doc.rendered())
            XCTAssertTrue(CFEqual(original.dataProvider?.data, rendered.dataProvider?.data))
        }
        let input = try beginTyping(at: point, reopening: true)
        input.insertText("Edited", replacementRange: input.selectedRange())
        try finishTyping(input, escape: false)
        XCTAssertEqual(doc.revision, revision + 1)
        XCTAssertFalse(doc.canRedo)
        XCTAssertEqual(doc.page.marks.first?.text, "Edited")
        editor.run("undo")
        XCTAssertEqual(doc.page.marks.map(\.tool), [.text, .arrow])
        let restored = try XCTUnwrap(doc.rendered())
        XCTAssertTrue(CFEqual(original.dataProvider?.data, restored.dataProvider?.data))
    }

    func testTextToolPicksUpLabelOnFirstPressAndCommitsOnlyOnRelease() throws {
        let press = box.origin.shifted(11, 8), end = press.shifted(25, -12)
        XCTAssertEqual(canvas.cursor(at: canvas.screen(press), flags: []), .openHand)
        try mouse(.leftMouseDown, press)
        XCTAssertEqual(canvas.selected, 0)
        XCTAssertFalse(InlineText.isEditing(in: editor))
        XCTAssertEqual(canvas.cursor(at: canvas.screen(end), flags: []), .closedHand)
        try mouse(.leftMouseDragged, end)
        XCTAssertEqual(doc.page.marks.map(\.rect), [box])
        XCTAssertEqual(doc.revision, 0)
        try mouse(.leftMouseUp, end)
        XCTAssertEqual(doc.page.marks.map(\.rect), [box.offsetBy(dx: 25, dy: -12)])
        XCTAssertEqual(canvas.selection?.text, label.text)
        XCTAssertEqual(canvas.tool, .text)
        XCTAssertEqual(doc.revision, 1)
        doc.undo()
        XCTAssertEqual(doc.page.marks.map(\.rect), [box])
    }

    func testClickSelectsDoubleClickEditsSameMarkAndBlankCanvasStartsFreshText() throws {
        try drag(box.middle, by: 1, 0)
        XCTAssertEqual(canvas.selected, 0)
        XCTAssertFalse(InlineText.isEditing(in: editor))
        try mouse(.leftMouseDown, box.middle, clicks: 2)
        try mouse(.leftMouseUp, box.middle, clicks: 2)
        XCTAssertEqual(InlineText.editedIndex(in: editor), 0)
        XCTAssertEqual(InlineText.draft(in: editor)?.text, label.text)
        XCTAssertNil(canvas.moving)
        InlineText.cancel(in: editor)
        let blank = box.endPoint.shifted(50, 40)
        XCTAssertEqual(canvas.cursor(at: canvas.screen(blank), flags: []), .iBeam)
        try mouse(.leftMouseDown, blank)
        XCTAssertTrue(InlineText.isEditing(in: editor))
        XCTAssertNil(InlineText.editedIndex(in: editor))
        XCTAssertEqual(InlineText.draft(in: editor)?.a, blank)
        XCTAssertEqual(doc.page.marks.count, 1)
        XCTAssertEqual(doc.revision, 0)
    }

    func testGrabMarginStaysInViewPointsAndDoesNotStealAnAdjacentLabel() throws {
        canvas.scale(0.25)
        let left = CGPoint(x: box.minX, y: box.midY)
        let edge = canvas.screen(left)
        XCTAssertEqual(canvas.cursor(at: edge.shifted(-7, 0), flags: []), .openHand)
        XCTAssertEqual(canvas.cursor(at: edge.shifted(-10, 0), flags: []), .iBeam)
        try drag(left.shifted(-28, 0), by: 12, 16)
        XCTAssertEqual(canvas.selection?.rect, box.offsetBy(dx: 12, dy: 16))
        doc.undo()
        var neighbor = label
        neighbor.translate(box.width + 4, 0)
        neighbor.text = "Other"
        doc.page.marks.append(neighbor)
        try drag(box.endPoint.shifted(-5, -8), by: -20, 0)
        XCTAssertEqual(doc.page.marks.map(\.text), ["Other", "Note"])
        XCTAssertEqual(canvas.selection?.rect, box.offsetBy(dx: -20, dy: 0))
    }

    func testLabelInsideAnOutlineCanBeGrabbedAndRaisedInOneUndoStep() throws {
        let frame = box.insetBy(dx: -20, dy: -20)
        doc.page.marks.append(Mark(tool: .rect, a: frame.origin, b: frame.endPoint))
        try drag(box.middle, by: 11, 6)
        XCTAssertEqual(doc.page.marks.map(\.tool), [.rect, .text])
        XCTAssertEqual(canvas.selection?.rect, box.offsetBy(dx: 11, dy: 6))
        doc.undo()
        XCTAssertEqual(doc.page.marks.map(\.rect), [box, frame])
    }

    func testCounterToolMovesExistingCounterAndContinuesCountingOnBlankSpace() throws {
        canvas.choose(.counter)
        doc.page.marks = [Mark(tool: .counter, a: box.origin, b: box.endPoint, text: "7")]
        try drag(box.middle, by: 15, 20)
        XCTAssertEqual(canvas.selection?.rect, box.offsetBy(dx: 15, dy: 20))
        let blank = CGPoint(x: 240, y: 125)
        try mouse(.leftMouseDown, blank)
        try mouse(.leftMouseUp, blank)
        XCTAssertEqual(doc.page.marks.map(\.text), ["7", "8"])
        XCTAssertEqual(canvas.selection?.rect.middle, blank)
    }

    func testCroppedTextOnlyRespondsInVisiblePartAndItsMaskTravelsWithIt() throws {
        let visible = CGRect(x: 80, y: 20, width: 150, height: 100)
        doc.crop(to: visible)
        let hidden = CGPoint(x: 78, y: box.midY)
        XCTAssertEqual(canvas.cursor(at: canvas.screen(hidden), flags: []), .iBeam)
        try drag(box.middle, by: 11, 13)
        XCTAssertEqual(canvas.selection?.mask, visible.offsetBy(dx: 11, dy: 13))
        XCTAssertEqual(doc.page.baseMask, visible)
        doc.undo()
        doc.crop(to: CGRect(x: 132, y: 20, width: 80, height: 100))
        let outside = CGPoint(x: 133, y: box.midY)
        XCTAssertEqual(canvas.cursor(at: canvas.screen(outside), flags: []), .iBeam)
    }

    func testOptionDragDuplicatesTextAndControlKeepsExactPosition() throws {
        canvas.snap = true
        let point = canvas.screen(box.middle)
        XCTAssertEqual(canvas.cursor(at: point, flags: .option), .dragCopy)
        try drag(box.middle, by: 108, 81, .option)
        XCTAssertEqual(doc.page.marks.map(\.a), [box.origin, doc.page.crop.middle])
        doc.undo()
        try drag(box.middle, by: 108, 81, [.control, .option])
        XCTAssertEqual(doc.page.marks.map(\.a), [box.origin, box.origin.shifted(108, 81)])
        XCTAssertEqual(canvas.tool, .text)
        XCTAssertFalse(InlineText.isEditing(in: editor))
    }

    func testTextAndShapeToolsGrabAnExistingShapeButAllowRepeatedDrawingOnBlankSpace() throws {
        doc.page.marks = [Mark(tool: .rect, a: box.origin, b: box.endPoint)]
        try drag(box.middle, by: 15, 10)
        XCTAssertEqual(canvas.selection?.rect, box.offsetBy(dx: 15, dy: 10))
        XCTAssertFalse(InlineText.isEditing(in: editor))
        canvas.choose(.rect)
        try drag(box.middle.shifted(15, 10), by: -15, -10)
        XCTAssertEqual(doc.page.marks.map(\.rect), [box])
        try drag(box.endPoint, by: 20, 3, .shift)
        XCTAssertEqual(canvas.selection?.rect, CGRect(x: 50, y: 40, width: 100, height: 40))
        try drag(CGPoint(x: 200, y: 100), by: 30, 25)
        XCTAssertEqual(doc.page.marks.map(\.tool), [.rect, .rect])
        XCTAssertEqual(canvas.tool, .rect)
    }

    func testFreehandCanContinueAtPreviousEndpointAndTextCanGrabTheStroke() throws {
        doc.page.marks = []
        canvas.choose(.pen)
        try drag(box.origin, by: 80, 32)
        try drag(box.endPoint, by: 25, -20)
        XCTAssertEqual(doc.page.marks.map(\.tool), [.pen, .pen])
        canvas.choose(.text)
        XCTAssertEqual(canvas.cursor(at: canvas.screen(box.origin.shifted(5, 30)), flags: []), .iBeam)
        try drag(box.middle, by: 10, 15)
        XCTAssertEqual(canvas.selection?.points, [box.origin.shifted(10, 15), box.endPoint.shifted(10, 15)])
        XCTAssertEqual(doc.page.marks.count, 2)
    }

    func testOverlayAndRedactionRemainDrawingSurfacesUntilExplicitlySelected() {
        for tool in [Tool.overlay, .blur] {
            doc.page.marks = [Mark(tool: tool, a: box.origin, b: box.endPoint, asset: doc.page.base)]
            let point = canvas.screen(box.middle)
            canvas.choose(.text)
            XCTAssertEqual(canvas.cursor(at: point, flags: []), .iBeam)
            XCTAssertEqual(canvas.cursor(at: point, flags: .option), .dragCopy)
            canvas.choose(.select)
            XCTAssertEqual(canvas.cursor(at: point, flags: []), .openHand)
        }
    }
}
