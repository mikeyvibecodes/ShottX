import AppKit
import ImageIO
import XCTest

@testable import Shottx

@MainActor
final class InteractionPrivacyTests: XCTestCase {
    private var editor: Editor!
    private var canvas: Canvas { editor.canvas }
    private var doc: Document { editor.doc }
    private let first = CGRect(x: 24, y: 24, width: 40, height: 40)
    private let second = CGRect(x: 160, y: 24, width: 40, height: 40)
    private let arrow = CGRect(x: 40, y: 92, width: 120, height: 24)

    override func setUp() async throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 240, height: 160)
        let image = try XCTUnwrap(
            Raster.render(size: bounds.size) { ctx in
                ctx.setFillColor(gray: 1, alpha: 1)
                ctx.fill(bounds)
                ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
                for box in [first, second] { ctx.fill(box.insetBy(dx: 16, dy: 16)) }
            })
        editor = Editor(doc: Document(image))
        canvas.snap = false
        canvas.fit(actual: true)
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

    private func drag(_ box: CGRect) throws {
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: box.origin))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, at: box.endPoint))
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: box.endPoint))
    }

    private func delete(_ code: UInt16, repeating: Bool = false, up: Bool = false) throws {
        let key = code == 51 ? "\u{7f}" : "\u{f728}"
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: up ? .keyUp : .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: editor.window.windowNumber, context: nil, characters: key,
                charactersIgnoringModifiers: key, isARepeat: repeating, keyCode: code))
        if up { canvas.keyUp(with: event) } else { canvas.keyDown(with: event) }
    }

    private func eraseFirst() throws -> UUID {
        editor.run("erase")
        try drag(first)
        XCTAssertEqual(canvas.selection?.style, 1)
        return try XCTUnwrap(canvas.selection?.asset)
    }

    // Stay on the main actor without yielding so the real job cannot win the race.
    private func resolve(_ token: UUID) throws {
        let result = try XCTUnwrap(
            Raster.render(size: first.size) { ctx in
                ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
                ctx.fill(CGRect(origin: .zero, size: first.size))
            })
        editor.resolveRedaction(in: doc, token: token, result: result)
    }

    private enum Patch { case original, pending, resolved }

    private func checkPNG(
        _ a: Patch, _ b: Patch = .original, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let data = try Export.png(XCTUnwrap(doc.rendered()))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let pixels = PixelMap(try XCTUnwrap(Raster.decode(source)))
        for (box, expected) in [(first, a), (second, b)] {
            let color = pixels.color(at: box.middle)
            XCTAssertEqual(color.alphaComponent, 1, file: file, line: line)
            switch expected {
            case .original:
                XCTAssertEqual(PixelMap.format(color, as: "HEX"), "#FF0000", file: file, line: line)
            case .pending:
                let brightest = max(color.redComponent, color.greenComponent, color.blueComponent)
                XCTAssertLessThan(brightest, 0.2, file: file, line: line)
            case .resolved:
                XCTAssertEqual(PixelMap.format(color, as: "HEX"), "#0000FF", file: file, line: line)
            }
        }
    }

    func testBoxedCaptionAndUnderlineBlockCopyOfConcealedImageAndLabel() throws {
        let clipboard = EditorClipboard(.withUniqueName())
        defer { clipboard.board.releaseGlobally() }
        let layer = Mark(tool: .overlay, a: .zero, b: doc.base.pixels.endPoint, asset: doc.add(doc.base))
        let label = Mark(tool: .text, a: first.origin, b: first.endPoint, text: "Secret")
        let bar = first.insetBy(dx: 0, dy: 12)
        let underline = Mark(tool: .highlight, a: bar.origin, b: bar.endPoint, color: 0, weight: 16, style: 2)
        let box = Mark(tool: .text, a: first.origin, b: first.endPoint, color: 0, style: 1, text: "   ")
        for cover in [box, underline] {
            doc.page.marks = [layer, cover]
            canvas.selected = 0
            try checkPNG(.pending)
            XCTAssertFalse(canvas.writeMark(layer, to: clipboard))
            doc.page.marks = [label, cover]
            XCTAssertFalse(canvas.canEditCaption(at: 0))
            XCTAssertFalse(canvas.writeMark(label, to: clipboard))
            XCTAssertNil(clipboard.image)
        }
    }

    func testPixelEditCannotSampleBeneathSolidArtwork() throws {
        var message = ""
        editor.warning = { message = $0 }
        let cover = Mark(tool: .rect, a: first.origin, b: first.endPoint, color: 0, style: 2)
        doc.page.marks = [cover]
        for mode in 0...3 {
            editor.redact(first.insetBy(dx: 16, dy: 16), mode: mode)
            XCTAssertTrue(message.contains("Rasterize"))
            XCTAssertEqual(doc.page.marks.count, 1)
            try checkPNG(.pending)
        }
        XCTAssertTrue(doc.rasterize())
        try checkPNG(.pending)
        editor.redact(first, mode: 0)
        XCTAssertEqual(doc.page.marks.last?.tool, .blur)
        try checkPNG(.pending)
    }

    func testOpaqueStrokeBlocksExtractingCoveredImage() throws {
        let clipboard = EditorClipboard(.withUniqueName())
        defer { clipboard.board.releaseGlobally() }
        let layer = Mark(tool: .overlay, a: .zero, b: doc.base.pixels.endPoint, asset: doc.add(doc.base))
        let a = first.middle.shifted(-18, 0), b = first.middle.shifted(18, 0)
        for tool in [Tool.line, .pen] {
            let stroke = Mark(tool: tool, a: a, b: b, points: [a, b], color: 0, weight: 16)
            doc.page.marks = [layer, stroke]
            canvas.selected = 0
            try checkPNG(.pending)
            XCTAssertFalse(canvas.writeMark(layer, to: clipboard))
            canvas.duplicate()
            XCTAssertEqual(doc.page.marks.count, 2)
            XCTAssertNil(clipboard.board.data(forType: .png))
            try checkPNG(.pending)
        }
    }

    private func checkHeldDelete(_ code: UInt16) throws {
        try drag(first)
        XCTAssertEqual(canvas.area, first)
        try delete(code)
        let token = try XCTUnwrap(canvas.selection?.asset)
        XCTAssertEqual(canvas.selection?.style, 1)
        try delete(code, repeating: true)
        try checkPNG(.pending)
        try resolve(token)
        try delete(code, repeating: true)
        try delete(code, up: true)
        XCTAssertEqual(doc.page.marks.map(\.tool), [.blur])
        try checkPNG(.resolved)

        try delete(code)
        try delete(code, up: true)
        XCTAssertTrue(doc.page.marks.isEmpty)
        try checkPNG(.original)
        editor.run("undo")
        try checkPNG(.resolved)
        editor.run("undo")
        XCTAssertFalse(doc.canUndo)
        try checkPNG(.original)
    }

    func testSelectingAndMovingEarlierPatchNeverReordersLaterProtection() throws {
        let old = doc.add(doc.base)
        let cover = try XCTUnwrap(
            Raster.render(size: first.size) { context in
                context.setFillColor(gray: 0, alpha: 1)
                context.fill(CGRect(origin: .zero, size: first.size))
            })
        let later = doc.add(cover)
        doc.page.marks = [
            Mark(tool: .blur, a: .zero, b: doc.base.pixels.endPoint, style: 3, asset: old),
            Mark(tool: .blur, a: first.origin, b: first.endPoint, style: 1, asset: later),
        ]
        canvas.choose(.select)
        let start = CGPoint(x: 104, y: 60)
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: start))
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: start))
        XCTAssertEqual(canvas.selection?.asset, old)
        let clipboard = EditorClipboard(.withUniqueName())
        defer { clipboard.board.releaseGlobally() }
        XCTAssertFalse(canvas.writeMark(try XCTUnwrap(canvas.selection), to: clipboard))
        XCTAssertNil(clipboard.image)
        canvas.duplicate()
        XCTAssertEqual(doc.page.marks.count, 2)
        XCTAssertFalse(doc.canUndo)
        editor.run("front")
        XCTAssertFalse(editor.contextMenu().items.contains { $0.representedObject as? String == "front" })
        try checkPNG(.pending)
        try drag(CGRect(origin: start, size: CGSize(width: 40, height: 0)))
        XCTAssertEqual(doc.page.marks.first?.a, .zero)
        XCTAssertFalse(doc.canUndo)
        let output = try XCTUnwrap(doc.rendered())
        XCTAssertEqual(
            PixelMap.format(PixelMap(output).color(at: first.middle.shifted(40, 0)), as: "HEX"), "#FFFFFF")
        XCTAssertEqual(doc.page.marks.compactMap(\.asset), [old, later])
        try checkPNG(.pending)
        editor.run("undo")
        try checkPNG(.pending)
        editor.run("redo")
        try checkPNG(.pending)
        XCTAssertTrue(doc.rasterize())
        try checkPNG(.pending)
    }

    func testHeldDeleteKeepsEraseUntilFreshPress() throws {
        try checkHeldDelete(51)
    }

    func testHeldForwardDeleteKeepsEraseUntilFreshPress() throws {
        try checkHeldDelete(117)
    }

    func testCompletionDuringSecondEraseKeepsBothCoversAndIndependentUndo() throws {
        let token = try eraseFirst()
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: second.origin))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, at: second.endPoint))
        XCTAssertEqual(canvas.draft?.rect, second)
        try resolve(token)
        XCTAssertEqual(doc.page.marks.first?.asset, token)
        try checkPNG(.pending)
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: second.endPoint))
        XCTAssertEqual(doc.page.marks.map(\.rect), [first, second])
        XCTAssertEqual(doc.page.marks.map(\.style), [1, 1])
        try checkPNG(.resolved, .pending)
        let next = try XCTUnwrap(canvas.selection?.asset)
        try resolve(next)
        try checkPNG(.resolved, .resolved)
        editor.run("undo")
        try checkPNG(.resolved)
        editor.run("undo")
        XCTAssertFalse(doc.canUndo)
        try checkPNG(.original)
        editor.run("redo")
        editor.run("redo")
        try checkPNG(.resolved, .resolved)
    }

    func testCompletionDuringTypingKeepsTheInlineEdit() throws {
        let token = try eraseFirst()
        canvas.choose(.text)
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: arrow.origin))
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: arrow.origin))
        let input = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        input.insertText("A", replacementRange: input.selectedRange())
        try resolve(token)
        try checkPNG(.pending)
        input.insertText("B", replacementRange: input.selectedRange())
        InlineText.commit(in: editor)
        XCTAssertEqual(canvas.selection?.text, "AB")
        try checkPNG(.resolved)
        editor.run("undo")
        XCTAssertEqual(doc.page.marks.map(\.tool), [.blur])
        try checkPNG(.resolved)
    }

    func testCompletionDuringSliderTrackingKeepsTheStrokeEdit() throws {
        let token = try eraseFirst()
        canvas.choose(.arrow)
        try drag(arrow)
        let original = canvas.selection?.weight
        let slider = editor.weight
        editor.beginStrokeTracking(slider)
        slider.doubleValue = 6
        XCTAssertTrue(slider.sendAction(slider.action, to: slider.target))
        try resolve(token)
        try checkPNG(.pending)
        slider.doubleValue = 8
        XCTAssertTrue(slider.sendAction(slider.action, to: slider.target))
        editor.endStrokeTracking(slider)
        XCTAssertEqual(canvas.selection?.weight, 8)
        try checkPNG(.resolved)
        editor.run("undo")
        XCTAssertEqual(doc.page.marks.last?.weight, original)
        try checkPNG(.resolved)
    }

    func testContextDeleteTargetsArrowAndEmptySpaceClearsSelection() throws {
        canvas.choose(.arrow)
        try drag(arrow)
        let token = try eraseFirst()
        XCTAssertEqual(canvas.selection?.tool, .blur)
        canvas.selectContextTarget(at: canvas.screen(arrow.middle))
        XCTAssertEqual(canvas.selection?.tool, .arrow)
        let menu = editor.contextMenu()
        let index = try XCTUnwrap(menu.items.firstIndex { $0.representedObject as? String == "delete" })
        menu.performActionForItem(at: index)
        XCTAssertEqual(doc.page.marks.compactMap(\.asset), [token])
        XCTAssertEqual(doc.page.marks.map(\.tool), [.blur])
        try checkPNG(.pending)

        canvas.selectContextTarget(at: canvas.screen(first.middle))
        XCTAssertEqual(canvas.selection?.asset, token)
        canvas.selectContextTarget(at: canvas.screen(arrow.middle))
        XCTAssertNil(canvas.selection)
        XCTAssertFalse(editor.contextMenu().items.contains { $0.representedObject as? String == "delete" })
        try resolve(token)
        try checkPNG(.resolved)
    }

    func testRightPanFinishesPendingCoverBeforeExport() throws {
        let token = try eraseFirst()
        canvas.rightMouseDown(with: try mouse(.rightMouseDown, at: second.origin))
        canvas.rightMouseDragged(with: try mouse(.rightMouseDragged, at: second.middle))
        try resolve(token)
        XCTAssertEqual(doc.page.marks.first?.asset, token)
        canvas.rightMouseUp(with: try mouse(.rightMouseUp, at: second.middle))
        try checkPNG(.resolved)
    }

    func testSparsePatchContextClickReachesVisibleInkThroughHoles() throws {
        let asset = try XCTUnwrap(
            Raster.render(size: CGSize(width: 20, height: 10)) { ctx in
                ctx.setFillColor(gray: 0, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: 10, height: 10))
            })
        let id = doc.add(asset)
        canvas.choose(.select)
        for turns in 0..<4 {
            doc.page.marks = [
                Mark(tool: .line, a: first.origin, b: first.endPoint),
                Mark(tool: .blur, a: first.origin, b: first.endPoint, asset: id, turns: turns, isolatedText: true),
            ]
            let output = PixelMap(try XCTUnwrap(doc.rendered()))
            for delta in [-10.0, 10.0] {
                let p = first.middle.shifted(delta, delta)
                canvas.selectContextTarget(at: canvas.screen(p))
                let protected = output.color(at: p).redComponent < 0.1
                XCTAssertEqual(canvas.selection?.tool, protected ? .blur : .line, "turns = \(turns)")
            }
        }
    }

    func testClickAndFrontCannotLiftInkThroughAnOpaqueCover() throws {
        let start = first.middle.shifted(-30, 0), end = first.middle.shifted(30, 0)
        let ink = Mark(tool: .pen, a: start, b: end, points: [start, end], color: 0xff0000)
        let cover = Mark(tool: .rect, a: first.origin, b: first.endPoint, color: 0, style: 2)
        doc.page.marks = [ink, cover]
        canvas.choose(.select)
        let point = start.shifted(3, 0)
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: point))
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: point))
        XCTAssertEqual(canvas.selection?.tool, .pen)
        try checkPNG(.pending)
        editor.run("front")
        XCTAssertEqual(doc.page.marks.last?.tool, .rect)
        XCTAssertFalse(doc.canUndo)
        try checkPNG(.pending)
    }

    func testRedactionHidesUnusableStrokeControlsAndRestoresThemForDrawing() throws {
        _ = try eraseFirst()
        let revision = doc.revision
        for control in [editor.weight, editor.swatch] as [NSControl] {
            XCTAssertTrue(control.isHidden)
            XCTAssertFalse(control.isEnabled)
            editor.changed(control)
        }
        XCTAssertFalse(editor.style.isEnabled)
        XCTAssertEqual(doc.revision, revision)
        canvas.choose(.blur)
        XCTAssertTrue(editor.style.isEnabled)
        XCTAssertFalse(editor.style.isHidden)
        editor.nextStyle()
        XCTAssertEqual(editor.blurMode, 2)
        canvas.choose(.pen)
        XCTAssertTrue(editor.weight.isEnabled)
        XCTAssertFalse(editor.swatch.isHidden)
        XCTAssertEqual(doc.revision, revision)
    }

    func testCoveredOverlayCannotBeExtractedOrResizedByKeyboard() throws {
        let id = doc.add(doc.base)
        doc.page.marks = [
            Mark(tool: .overlay, a: .zero, b: doc.base.pixels.endPoint, asset: id),
            Mark(tool: .blur, a: first.origin, b: first.endPoint, color: 0),
        ]
        canvas.selected = 0
        let clipboard = EditorClipboard(.withUniqueName())
        defer { clipboard.board.releaseGlobally() }
        XCTAssertFalse(canvas.writeMark(try XCTUnwrap(canvas.selection), to: clipboard))
        XCTAssertNil(clipboard.image)
        for flags in [NSEvent.ModifierFlags.command, []] {
            let event = try XCTUnwrap(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: editor.window.windowNumber, context: nil, characters: "",
                    charactersIgnoringModifiers: "", isARepeat: false, keyCode: 124))
            canvas.keyDown(with: event)
        }
        XCTAssertEqual(canvas.selection?.rect, doc.base.pixels)
        XCTAssertFalse(doc.canUndo)
        try checkPNG(.pending)
    }
}
