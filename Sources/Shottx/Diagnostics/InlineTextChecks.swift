import AppKit

extension Application {
    /// Exercise actual responder changes. Never use the general pasteboard for this scenario.
    func checkInlineText(_ editor: Editor) throws {
        let canvas = editor.canvas, window = editor.window
        func failure(_ step: String) -> NSError {
            NSError(
                domain: "Inline text", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Inline text failed at " + step])
        }
        func mouse(_ type: NSEvent.EventType, at point: CGPoint, clicks: Int = 1) throws {
            let location = canvas.convert(canvas.screen(point), to: nil)
            guard window.isKeyWindow,
                let event = NSEvent.mouseEvent(
                    with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: clicks,
                    pressure: type == .leftMouseUp ? 0 : 1)
            else { throw failure("mouse event") }
            window.sendEvent(event)
        }
        func key(_ text: String, _ code: UInt16) throws {
            guard window.isKeyWindow,
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)
            else { throw failure("key event") }
            window.sendEvent(event)
        }
        func input() throws -> NSTextView {
            guard let field = window.firstResponder as? NSTextView, field.isDescendant(of: canvas),
                window.attachedSheet == nil
            else { throw failure("text input detached from the canvas") }
            return field
        }
        editor.doc = Document(editor.doc.base)
        editor.reset()
        canvas.weight = 4
        canvas.snap = false
        let point = CGPoint(x: 64, y: 92)
        try key("t", 17)
        try mouse(.leftMouseDown, at: point)
        try mouse(.leftMouseUp, at: point)
        let field = try input()
        try key("\t", 48)
        let expected = PixelMap.format(canvas.map().color(at: point), as: editor.colorFormat)
        guard field.string == expected, editor.doc.page.marks.isEmpty,
            editor.sampleCaption.stringValue == "Tab to insert", editor.sampleButton.title == expected
        else { throw failure("sample while typing") }
        try key("\r", 36)
        guard let first = canvas.selection, first.text == expected, window.firstResponder === canvas,
            editor.sampleCaption.stringValue == "Tab to copy"
        else { throw failure("commit") }
        let center = first.rect.middle
        try mouse(.leftMouseDown, at: center)
        try mouse(.leftMouseDragged, at: center.shifted(24, 10))
        try mouse(.leftMouseDragged, at: center.shifted(48, 20))
        try mouse(.leftMouseUp, at: center.shifted(48, 20))
        guard let moved = canvas.selection, moved.rect == first.rect.offsetBy(dx: 48, dy: 20),
            editor.doc.page.marks.count == 1
        else { throw failure("move text with text tool active") }
        try mouse(.leftMouseDown, at: moved.rect.middle, clicks: 2)
        try mouse(.leftMouseUp, at: moved.rect.middle, clicks: 2)
        let second = try input()
        second.insertText("Discard", replacementRange: second.selectedRange())
        try key("\u{1b}", 53)
        guard canvas.selection?.text == expected, window.isVisible else { throw failure("cancel after move") }
        editor.run("rotate")
        let rotated = editor.doc.page.marks[0]
        editor.text(at: rotated.rect.middle, index: 0)
        let rotatedInput = try input()
        let updated = "A long annotation after rotation"
        rotatedInput.insertText(updated, replacementRange: rotatedInput.selectedRange())
        try key("\r", 36)
        let edited = editor.doc.page.marks[0]
        guard edited.text == updated, edited.rect.size == Ink.textSize(edited),
            edited.rect.height > edited.rect.width, edited.rect.origin == rotated.rect.origin
        else { throw failure("rotated geometry") }
        editor.run("undo")
        guard editor.doc.page.marks[0].text == expected else { throw failure("undo") }
        editor.run("redo")
        editor.run("rotateBack")
        let restored = editor.doc.page.marks[0]
        guard restored.text == updated, restored.rect.size == Ink.textSize(restored)
        else { throw failure("redo and inverse rotation") }
    }
}
