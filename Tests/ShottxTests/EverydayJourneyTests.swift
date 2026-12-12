import AppKit
import XCTest

@testable import Shottx

@MainActor
final class EverydayJourneyTests: XCTestCase {
    private var editor: Editor!
    private var canvas: Canvas { editor.canvas }
    private var doc: Document { editor.doc }
    private var board: NSPasteboard { editor.clipboard.board }
    private let patch = CGRect(x: 48, y: 40, width: 80, height: 64)

    override func setUp() async throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 320, height: 240)
        let image = try XCTUnwrap(
            Raster.render(size: frame.size) { context in
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(frame)
                context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
                context.fill(patch)
            })
        editor = Editor(doc: Document(image, scale: 2))
        editor.clipboard = EditorClipboard(.withUniqueName())
        editor.colorPasteboard = board
        canvas.frame = CGRect(x: 0, y: 0, width: 400, height: 320)
        canvas.fit()
        canvas.snap = false
        XCTAssertTrue(editor.window.makeFirstResponder(canvas))
    }

    override func tearDown() async throws {
        guard let editor else { return }
        XCTAssertFalse(editor.window.isVisible)
        InlineText.cancel(in: editor)
        editor.contrastJob?.cancel()
        editor.window.delegate = nil
        editor.window.close()
        board.releaseGlobally()
        self.editor = nil
    }

    private func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws {
        let event = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: type, location: canvas.convert(canvas.screen(point), to: nil), modifierFlags: [],
                timestamp: 0, windowNumber: editor.window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        switch type {
        case .mouseMoved: canvas.mouseMoved(with: event)
        case .leftMouseDown: canvas.mouseDown(with: event)
        case .leftMouseDragged: canvas.mouseDragged(with: event)
        case .leftMouseUp: canvas.mouseUp(with: event)
        default: XCTFail("Unexpected event \(type)")
        }
    }

    private func click(_ point: CGPoint) throws {
        try mouse(.leftMouseDown, point)
        try mouse(.leftMouseUp, point)
    }

    private func drag(_ box: CGRect) throws {
        try mouse(.leftMouseDown, box.origin)
        try mouse(.leftMouseDragged, box.endPoint)
        try mouse(.leftMouseUp, box.endPoint)
    }

    private func key(
        _ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [], up: Bool = false
    ) throws {
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: up ? .keyUp : .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: editor.window.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        let responder = try XCTUnwrap(editor.window.firstResponder)
        if up { responder.keyUp(with: event) } else { responder.keyDown(with: event) }
    }

    func testFirstLaunchOpenLastFollowsTheFirstImportAndTurningHistoryOffAndOn() throws {
        let suite = "ShottxTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            defaults.removePersistentDomain(forName: suite)
            XCTAssertNoThrow(try FileManager.default.removeItem(at: folder))
        }
        defaults.set(6, forKey: "historyLimit")
        defaults.set(false, forKey: "saveHistory")
        let app = Application(historySettings: defaults, history: HistoryStore(directory: folder))
        let file = folder.appendingPathComponent("First.png")
        try Export.png(doc.base).write(to: file)

        // Finder can deliver an image before the shortcut notice is dismissed.
        app.application(NSApp, open: [file])
        let notice = ShortcutNotice.alert()
        XCTAssertFalse(notice.window.isVisible)
        XCTAssertTrue(notice.buttons.contains { $0.title == "Review Hotkeys" })
        XCTAssertEqual(app.pending, [file])
        XCTAssertNil(app.current)
        let menus = Menus(focus: { (nil, nil) }) { XCTFail("Unexpected command \($0)") }
        menus.recent = { app.pages }
        let main = menus.makeMainMenu().main
        let capture = try XCTUnwrap(main.item(withTitle: "Capture")?.submenu)
        let last = try XCTUnwrap(capture.items.first { $0.representedObject as? String == "show" })
        let recent = try XCTUnwrap(capture.item(withTitle: "Recent Captures")?.submenu)
        menus.menuNeedsUpdate(recent)
        XCTAssertEqual(recent.items.map(\.title), ["No recent captures"])
        XCTAssertFalse(menus.validateMenuItem(last), "Open Last should agree with the empty palette")

        // Exercise decoding and retention without presenting the normal launch windows.
        let queued = try XCTUnwrap(app.pending.first)
        let image = try XCTUnwrap(Raster.read(queued))
        let first = app.add(image, edit: false)
        menus.menuNeedsUpdate(recent)
        XCTAssertTrue(menus.validateMenuItem(last))
        XCTAssertNotNil(recent.items.first?.image)
        XCTAssertTrue(recent.items.first?.title.contains("320 × 240") == true)

        editor.doc = first
        editor.reset()
        try drag(patch)
        try key("\r", 36)
        menus.menuNeedsUpdate(recent)
        XCTAssertEqual(recent.numberOfItems, 1)
        XCTAssertTrue(recent.items.first?.title.contains("80 × 64") == true)
        defaults.set(0, forKey: "historyLimit")
        app.settingsChanged()
        menus.menuNeedsUpdate(recent)
        XCTAssertEqual(recent.items.map(\.title), ["No recent captures"])
        XCTAssertFalse(menus.validateMenuItem(last), "Disabling history must also disable Open Last")
        defaults.set(6, forKey: "historyLimit")
        app.settingsChanged()
        XCTAssertFalse(menus.validateMenuItem(last), "Re-enabling history cannot restore the old entry")
        let next = app.add(try XCTUnwrap(Raster.rotate(image, clockwise: true)), edit: false)
        menus.menuNeedsUpdate(recent)
        XCTAssertTrue(menus.validateMenuItem(last))
        XCTAssertEqual(app.pages.map { $0.page.id }, [next.page.id])
        XCTAssertNotEqual(first.page.id, next.page.id)
        XCTAssertTrue(recent.items.first?.title.contains("240 × 320") == true)
    }

    func testChangingUnitsWithRulerHeldUpdatesThePreviewAndThePlacedDoubleArrow() throws {
        try mouse(.mouseMoved, patch.middle)
        try key("1", 18)
        XCTAssertEqual(canvas.hint?.text, "80 px")
        try key("p", 35)
        XCTAssertEqual(editor.sizeButton.title, "160×120pt")
        XCTAssertEqual(canvas.hint?.text, "40 pt", "No pointer movement should be necessary")
        XCTAssertFalse(doc.canUndo)
        try click(patch.middle)
        try key("1", 18, up: true)
        XCTAssertNil(canvas.hint)
        XCTAssertEqual(canvas.selection?.tool, .ruler)
        XCTAssertEqual(canvas.selection?.text, "40 pt")
        try key("\r", 36, .command)
        XCTAssertEqual(editor.style.titleOfSelectedItem, "Double Arrow")
        XCTAssertEqual(canvas.selection?.text, "40 pt")
        editor.run("undo")
        XCTAssertEqual(doc.page.marks.first?.style, 0)
        editor.run("undo")
        XCTAssertFalse(doc.canUndo)
        editor.run("redo")
        editor.run("redo")
        XCTAssertEqual(doc.page.marks.first?.text, "40 pt")
        XCTAssertEqual(doc.page.marks.first?.style, 1)
    }

    func testCornerZoomResamplesUnderAStationaryPointerBeforeChangingFormatAndCopying() throws {
        try drag(patch)
        XCTAssertEqual(canvas.area, patch)
        // Eight view points off center is one image pixel inside the first corner at 8×.
        let pointer = canvas.bounds.middle.shifted(8, 8)
        try mouse(.mouseMoved, canvas.image(pointer))
        XCTAssertEqual(editor.sampleButton.title, "#FFFFFF")
        var notices = [String]()
        editor.notify = { notices.append($0) }
        try key("q", 12)
        XCTAssertEqual(canvas.image(pointer), patch.origin.shifted(1, 1))
        XCTAssertEqual(editor.sampleButton.title, "#0000FF")
        editor.run("color.RGB")
        XCTAssertEqual(editor.sampleButton.title, "rgb(0, 0, 255)")
        try key("\t", 48)
        XCTAssertEqual(board.string(forType: .string), "rgb(0, 0, 255)")
        XCTAssertEqual(notices.last, "Copied rgb(0, 0, 255)")

        try key("w", 13)
        XCTAssertEqual(canvas.image(pointer), patch.endPoint.shifted(1, 1))
        XCTAssertEqual(editor.sampleButton.title, "rgb(255, 255, 255)")
        try key("\t", 48)
        XCTAssertEqual(board.string(forType: .string), "rgb(255, 255, 255)")
        editor.run("fit")
        XCTAssertEqual(canvas.area, patch)
        try key("c", 8)
        XCTAssertEqual(board.string(forType: .string), "rgb(0, 0, 255)", "C still averages the marquee")
        XCTAssertFalse(doc.canUndo)
    }

    func testTabUsesTheCaptionAnchorUntilEscapeThenReturnsToThePointer() throws {
        XCTAssertTrue(board.setString("untouched", forType: .string))
        try key("t", 17)
        try click(patch.middle)
        let input = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        input.insertText("Color ", replacementRange: input.selectedRange())
        XCTAssertEqual(editor.sampleCaption.stringValue, "Tab to insert")
        XCTAssertEqual(editor.sampleButton.title, "#0000FF")
        try mouse(.mouseMoved, CGPoint(x: 280, y: 200))
        editor.run("color.RGB")
        XCTAssertTrue(editor.window.firstResponder === input)
        XCTAssertEqual(editor.sampleButton.title, "rgb(0, 0, 255)")
        try key("\t", 48)
        XCTAssertEqual(input.string, "Color rgb(0, 0, 255)")
        XCTAssertEqual(board.string(forType: .string), "untouched")

        try key("\u{1b}", 53)
        XCTAssertTrue(editor.window.firstResponder === canvas)
        XCTAssertEqual(editor.sampleCaption.stringValue, "Tab to copy")
        XCTAssertEqual(editor.sampleButton.title, "rgb(255, 255, 255)")
        try key("\t", 48)
        XCTAssertEqual(board.string(forType: .string), "rgb(255, 255, 255)")
        XCTAssertTrue(doc.page.marks.isEmpty)
        XCTAssertFalse(doc.canUndo)
    }

    func testCyclingRectangleStyleDuringTheDragMatchesTheInspectorPreviewAndExport() throws {
        try key("r", 15)
        try mouse(.leftMouseDown, patch.origin)
        try mouse(.leftMouseDragged, patch.endPoint)
        let styles = try XCTUnwrap(editor.footer.subviews.compactMap { $0 as? NSSegmentedControl }.first)
        XCTAssertFalse(styles.isHidden)
        XCTAssertEqual(styles.selectedSegment, 0)
        try key("\r", 36, .command)
        try key("\r", 36, .command)
        XCTAssertEqual(styles.toolTip(forSegment: styles.selectedSegment), "Solid")
        XCTAssertTrue(canvas.isDragging)
        XCTAssertFalse(doc.canUndo)
        let preview = try XCTUnwrap(Raster.render(size: canvas.bounds.size) { _ in canvas.draw(canvas.bounds) })
        let color = PixelMap(preview).color(at: canvas.screen(patch.middle))
        XCTAssertEqual(PixelMap.format(color, as: "HEX"), "#FF493E", "Solid must fill the blue center")
        try mouse(.leftMouseUp, patch.endPoint)
        XCTAssertEqual(styles.selectedSegment, 2)
        XCTAssertEqual(canvas.selection?.style, 2)
        let output = try XCTUnwrap(editor.imageForDrag())
        XCTAssertEqual(PixelMap.format(PixelMap(output).color(at: patch.middle), as: "HEX"), "#FF493E")
        editor.run("undo")
        XCTAssertTrue(doc.page.marks.isEmpty)
        XCTAssertFalse(doc.canUndo)
        editor.run("redo")
        XCTAssertEqual(doc.page.marks.first?.style, 2)
    }

    func testNextImagePasteAsOverlayDoesNotApplyThePreviousDrawingOpacityTwice() throws {
        try key("r", 15)
        try key("\r", 36, .command)
        try key("\r", 36, .command)
        try drag(patch)
        let toggle = try XCTUnwrap(
            editor.footer.subviews.first { $0.identifier?.rawValue == "toggleOpacity" } as? NSButton)
        toggle.performClick(nil)
        XCTAssertFalse(editor.alpha.isHidden)
        editor.alpha.doubleValue = 50
        XCTAssertTrue(editor.alpha.sendAction(editor.alpha.action, to: editor.alpha.target))
        XCTAssertEqual(canvas.selection?.opacity, 0.5)
        canvas.copy(nil)
        let png = try XCTUnwrap(readPasteboard(board))
        XCTAssertEqual(png.pixels.size, patch.size)
        let original = PixelMap(png).color(at: png.pixels.middle)
        XCTAssertEqual(original.alphaComponent, 0.5, accuracy: 1 / 255)

        // Keep this editor and its last-used styles. Editor.load would order the window front.
        let source = doc
        let blank = try XCTUnwrap(Raster.render(size: source.base.pixels.size) { _ in })
        editor.doc = Document(blank)
        editor.reset()
        XCTAssertEqual(canvas.tool, .select)
        XCTAssertNil(canvas.selection)
        canvas.paste(nil)
        let editable = try XCTUnwrap(canvas.selection)
        XCTAssertEqual(editable.tool, .rect)
        XCTAssertEqual(editable.opacity, 0.5)
        let normal = try XCTUnwrap(doc.rendered())
        XCTAssertEqual(PixelMap(normal).color(at: editable.rect.middle).alphaComponent, original.alphaComponent)
        editor.run("undo")
        try drag(editable.rect)
        editor.run("pasteOverlay")
        XCTAssertEqual(canvas.selection?.tool, .overlay)
        XCTAssertEqual(canvas.selection?.rect, editable.rect)
        XCTAssertEqual(editor.alpha.doubleValue, 100, "The copied PNG already includes the stroke opacity")
        let flattened = try XCTUnwrap(editor.imageForDrag())
        let pasted = PixelMap(flattened).color(at: editable.rect.middle)
        XCTAssertEqual(pasted.alphaComponent, original.alphaComponent, accuracy: 1 / 255)
        editor.run("undo")
        XCTAssertTrue(doc.page.marks.isEmpty)
        XCTAssertEqual(source.page.marks.map(\.opacity), [0.5])
    }

    func testReselectingOverlayAndTypingItsCurrentOpacityKeepsRedoAvailable() throws {
        let tile = try XCTUnwrap(doc.base.cropping(to: patch))
        XCTAssertTrue(board.setData(try Export.png(tile), forType: .png))
        canvas.paste(nil)
        let center = try XCTUnwrap(canvas.selection?.rect.middle)
        try key("5", 23)
        try key("9", 25)
        XCTAssertEqual(canvas.selection?.opacity, 0.9)
        editor.run("undo")
        try click(center)
        XCTAssertEqual(editor.alpha.doubleValue, 50)
        XCTAssertTrue(doc.canRedo)
        let revision = doc.revision
        try key("5", 23)
        XCTAssertEqual(doc.revision, revision, "Reaffirming 50% changes no pixels")
        XCTAssertTrue(doc.canRedo)
        editor.run("redo")
        XCTAssertEqual(doc.page.marks.first?.opacity, 0.9)
        editor.run("undo")
        XCTAssertEqual(doc.page.marks.first?.opacity, 0.5)
    }
}
