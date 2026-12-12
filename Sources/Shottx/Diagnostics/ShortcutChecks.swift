import AppKit

@MainActor
extension Application {
    func checkLocalShortcuts(_ editor: Editor) async throws -> [String] {
        let window = editor.window, canvas = editor.canvas
        var report = [String]()
        func failure(_ detail: String) -> NSError {
            NSError(
                domain: "Editor shortcuts", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Editor shortcut failed: " + detail])
        }
        func check(_ condition: Bool, _ detail: String) throws {
            if !condition { throw failure(detail) }
        }

        // A known edge on each side lets us check both trim and ruler geometry.
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 240)
        let box = CGRect(x: 96, y: 80, width: 128, height: 80)
        guard
            let image = Raster.render(
                size: bounds.size,
                draw: { context in
                    context.setFillColor(gray: 1, alpha: 1)
                    context.fill(bounds)
                    context.setFillColor(gray: 0, alpha: 1)
                    context.fill(box)
                })
        else { throw failure("create image") }

        let original = editor.doc, output = editor.output
        let styles = canvas.styles, units = canvas.pointUnits, digitTime = canvas.digitTime
        let hover = canvas.hover, origin = canvas.origin, initialOffset = canvas.initialOffset
        defer {
            editor.contrastJob?.cancel()
            editor.output = output
            editor.doc = original
            canvas.styles = styles
            canvas.pointUnits = units
            canvas.digitTime = digitTime
            canvas.hover = hover
            canvas.origin = origin
            canvas.initialOffset = initialOffset
            editor.reset()
        }
        var received = [String]()
        editor.output = { action, bitmap, _, _, _ in
            received.append(action + " \(bitmap.width)×\(bitmap.height)")
        }
        func reset() {
            editor.doc = Document(image, scale: 2)
            editor.reset()
            canvas.hover = box.middle
        }
        canvas.pointUnits = false
        reset()

        // Send events only to the editor's first responder. In particular, do
        // not let the application's live menu handle Command equivalents.
        func key(
            _ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [],
            held: () throws -> Void = {}
        ) throws {
            try check(
                window.isKeyWindow && window.attachedSheet == nil && window.firstResponder === canvas,
                "canvas focus before key \(code)")
            if code == 53 {
                // Bare Escape can hide the window and trigger the user's output preferences.
                try check(canvas.area != nil || canvas.selection != nil || canvas.tool != .select, "bare Esc")
            }
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                guard
                    let event = NSEvent.keyEvent(
                        with: type, location: .zero, modifierFlags: flags,
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false,
                        keyCode: code)
                else { throw failure("create \(type) for key \(code)") }
                return event
            }
            let down = try event(.keyDown), up = try event(.keyUp)
            defer { canvas.keyUp(with: up) }
            if flags == .command && text == "r" {
                try check(canvas.performKeyEquivalent(with: down), "⌘R not handled")
            } else {
                canvas.keyDown(with: down)
            }
            try held()
        }
        func mouse(_ type: NSEvent.EventType, _ point: CGPoint, _ flags: NSEvent.ModifierFlags = []) throws {
            guard
                let event = NSEvent.mouseEvent(
                    with: type, location: canvas.convert(point, to: nil), modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            else { throw failure("create \(type) at \(point)") }
            switch type {
            case .leftMouseDown: canvas.mouseDown(with: event)
            case .leftMouseDragged: canvas.mouseDragged(with: event)
            case .leftMouseUp: canvas.mouseUp(with: event)
            default: throw failure("unexpected mouse event \(type)")
            }
        }
        func click(_ flags: NSEvent.ModifierFlags = []) throws {
            let point = canvas.screen(box.middle)
            try mouse(.leftMouseDown, point, flags)
            try mouse(.leftMouseUp, point, flags)
        }

        // Keep the expected bindings independent of Tool.key. Select comes
        // last so even V has to change the active tool.
        let bindings: [(String, UInt16, Tool)] = [
            ("a", 0, .arrow), ("t", 17, .text), ("r", 15, .rect), ("d", 2, .pen),
            ("m", 46, .magnify), ("b", 11, .blur), ("h", 4, .highlight), ("s", 1, .spotlight),
            ("c", 8, .counter), ("o", 31, .oval), ("l", 37, .line), ("u", 32, .ruler), ("v", 9, .select),
        ]
        try check(Set(bindings.map(\.2)) == Set(Tool.allCases.filter { !$0.key.isEmpty }), "tool coverage")
        for (text, code, tool) in bindings {
            try check(canvas.area == nil, "unexpected area before " + text)
            try key(text, code) {
                try check(canvas.tool == tool, "\(text) expected \(tool), got \(canvas.tool)")
            }
            try check(canvas.tool == tool, "releasing \(text) changed \(tool)")
        }
        try key("r", 15)
        try key("\u{1b}", 53)
        try check(canvas.tool == .select, "Esc from Rectangle")
        report.append("PASS editor tools " + bindings.map { $0.0.uppercased() }.joined(separator: " ") + " and Esc")

        let board = NSPasteboard.withUniqueName()
        let previous = editor.colorPasteboard
        editor.colorPasteboard = board
        defer {
            editor.colorPasteboard = previous
            board.releaseGlobally()
        }
        canvas.hover = CGPoint(x: box.minX - 3, y: box.midY)
        try key("\t", 48)
        try check(board.string(forType: .string) == "#FFFFFF", "Tab color")
        try key("\t", 48, .shift)
        try check(board.string(forType: .string) == "#000000", "Shift Tab darkest color")
        canvas.area = CGRect(x: 0, y: 0, width: 16, height: 16)
        try key("c", 8)
        try check(board.string(forType: .string) == "#FFFFFF", "C average color")
        reset()
        report.append("PASS editor Tab, ⇧Tab and average C on private pasteboard")

        let zoom = canvas.zoom, offset = canvas.offset
        for flags: NSEvent.ModifierFlags in [[], .option] {
            try key("z", 6, flags) {
                try check(canvas.zoomHeld, "hold Z")
                try click(flags)
            }
            try check(!canvas.zoomHeld && canvas.zoom == (flags.isEmpty ? zoom * 2 : zoom), "Z / ⌥Z click")
        }
        try key(" ", 49) {
            try check(canvas.space, "hold Space")
            let start = canvas.bounds.middle, end = start.shifted(16, -8)
            try mouse(.leftMouseDown, start)
            try mouse(.leftMouseDragged, end)
            try mouse(.leftMouseUp, end)
        }
        try check(!canvas.space && !canvas.pan && canvas.offset == offset.shifted(16, -8), "Space pan")
        canvas.fit()
        try key("p", 35)
        try check(canvas.pointUnits && editor.sizeButton.title == "160×120pt", "P points")
        try key("p", 35)
        try check(!canvas.pointUnits && editor.sizeButton.title == "320×240px", "P pixels")
        report.append("PASS editor Z and ⌥Z zoom, Space pan and P units")

        canvas.hover = box.middle
        let left = "\u{f702}", right = "\u{f703}", up = "\u{f700}", down = "\u{f701}"
        let hints: [(String, UInt16, NSEvent.ModifierFlags, Bool, Tool)] = [
            ("1", 18, [], false, .ruler), ("2", 19, [], true, .ruler),
            ("1", 83, .numericPad, false, .ruler), ("2", 84, .numericPad, true, .ruler),
            (left, 123, [], false, .ruler), (right, 124, [], false, .ruler),
            (up, 126, [], true, .ruler), (down, 125, [], true, .ruler),
            ("s", 1, .option, true, .guide), ("d", 2, .option, false, .guide),
        ]
        for (text, code, flags, vertical, tool) in hints {
            let span = tool == .guide ? bounds : box
            let a = vertical ? CGPoint(x: box.midX, y: span.minY) : CGPoint(x: span.minX, y: box.midY)
            let b = vertical ? CGPoint(x: box.midX, y: span.maxY) : CGPoint(x: span.maxX, y: box.midY)
            try key(text, code, flags) {
                try check(canvas.hint?.tool == tool && canvas.hint?.a == a && canvas.hint?.b == b, "hint \(code)")
                if tool == .ruler {
                    try check(canvas.hint?.text == (vertical ? "80 px" : "128 px"), "ruler label \(code)")
                }
                if code == 18 || code == 19 || tool == .guide {
                    try click(flags)
                    try check(
                        canvas.selection?.tool == tool && canvas.selection?.rect == CGRect(between: a, b),
                        "place \(tool) with \(text)")
                }
            }
            try check(
                canvas.hint == nil && canvas.measuring == nil && canvas.guideVertical == nil, "release \(code)")
            if canvas.selection != nil { try key("\u{7f}", 51) }
            try check(editor.doc.page.marks.isEmpty, "Delete \(tool)")
        }
        report.append("PASS editor 1, 2, arrow measurements and ⌥S / ⌥D guides, placement and release")

        try click(.command)
        try check(canvas.area == box, "⌘Click region")
        let brackets: [(String, UInt16, NSEvent.ModifierFlags, CGFloat)] = [
            ("[", 33, [], 1), ("]", 30, [], 0),
            ("{", 33, .shift, 10), ("}", 30, .shift, 0), ("}", 30, .shift, -10),
        ]
        for (text, code, flags, inset) in brackets {
            try key(text, code, flags)
            try check(canvas.area == box.insetBy(dx: inset, dy: inset), text)
        }
        try key("a", 0)
        try check(canvas.area == box && canvas.tool == .select, "A trim to content")
        try key(left, 123)
        try check(canvas.area == box.offsetBy(dx: -1, dy: 0), "← selection")
        try key(down, 125, .shift)
        try check(canvas.area == box.offsetBy(dx: -1, dy: 10), "⇧↓ selection")
        try key(right, 124, .command)
        try check(canvas.area == CGRect(x: 95, y: 90, width: 129, height: 80), "⌘→ selection")
        try key(up, 126, [.command, .shift])
        let resized = CGRect(x: 95, y: 90, width: 129, height: 70)
        try check(canvas.area == resized, "⇧⌘↑ selection")
        for (text, code, corner) in [("q", UInt16(12), resized.origin), ("w", 13, resized.endPoint)] {
            try key(text, code)
            try check(canvas.zoom == 8 && canvas.screen(corner) == canvas.bounds.middle, text + " corner zoom")
        }
        try key("x", 7)
        try key("\u{f705}", 120, .function)
        try check(received == ["ocr 129×70", "upload 129×70"], "X and F2 selection callbacks")
        try key("\u{1b}", 53)
        try check(canvas.area == nil && canvas.tool == .select && window.isVisible, "Esc deselect")
        report.append("PASS editor ⌘Click, brackets, A, arrows, Q / W, Esc and stubbed X / F2")

        let actions: [(String, UInt16, String)] = [
            ("\r", 36, "Return"), ("\u{3}", 76, "Enter"), ("b", 11, "B"),
            ("\u{7f}", 51, "Delete"), ("\u{f728}", 117, "Forward Delete"),
        ]
        for (text, code, name) in actions {
            reset()
            canvas.area = box
            canvas.refresh()
            try key(text, code)
            try check(canvas.area == nil, name + " retained selection")
            if code == 36 || code == 76 {
                try check(canvas.crop == box && editor.doc.revision == 1, name + " crop")
            } else {
                let mark = canvas.selection
                try check(
                    mark?.tool == .blur && mark?.rect == box && mark?.style == (code == 11 ? 0 : 1)
                        && mark?.asset != nil, name + " redaction")
            }
        }
        report.append("PASS editor Return / Enter crop, B blur, Delete / Forward Delete erase")

        reset()
        for (tool, sketch) in [(Tool.rect, 3), (.oval, 2)] {
            canvas.addMark(Mark(tool: tool, a: box.origin, b: box.endPoint))
            try key("\r", 36, .command)
            try check(canvas.selection?.style == 1, "⌘Return \(tool)")
            try key("r", 15, .command)
            try check(canvas.selection?.style == sketch && canvas.selection?.sketchSeed != nil, "⌘R \(tool)")
            try key(right, 124, .shift)
            try check(canvas.selection?.rect == box.offsetBy(dx: 10, dy: 0), "⇧→ \(tool)")
            try key(up, 126, .command)
            try check(canvas.selection?.rect.height == box.height - 1, "⌘↑ \(tool)")
            try key("\u{f728}", 117)
            try check(editor.doc.page.marks.isEmpty, "Forward Delete \(tool)")
        }
        canvas.addMark(Mark(tool: .pen, a: box.origin, b: box.endPoint, points: [box.origin, box.endPoint]))
        try key(up, 126, .option)
        try check(canvas.selection?.smoothing == 2, "⌥↑ smoothing")
        try key(down, 125, .option)
        try check(canvas.selection?.smoothing == 1, "⌥↓ smoothing")
        try key("\u{1b}", 53)
        try check(canvas.selection == nil && editor.doc.page.marks.count == 1, "Esc annotation")
        canvas.addMark(Mark(tool: .counter, a: box.origin, b: box.endPoint))
        try key("1", 18)
        try check(canvas.selection?.text == "1", "counter first digit")
        try key("2", 19)
        try check(canvas.selection?.text == "12", "counter second digit")
        for tool in [Tool.spotlight, .overlay] {
            if tool == .overlay {
                canvas.overlay(image)
            } else {
                canvas.addMark(Mark(tool: tool, a: box.origin, b: box.endPoint))
            }
            let codes: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25, 29]
            for (index, code) in codes.enumerated() {
                let digit = String((index + 1) % 10)
                try key(digit, code)
                try check(canvas.selection?.opacity == CGFloat(index + 1) / 10, "\(tool) opacity \(digit)")
            }
        }
        report.append("PASS editor ⌘Return, ⌘R, annotation arrows, deletion, Esc, ⌥↑ / ⌥↓ and digits 0–9")

        func cancelSheet(_ title: String) async throws {
            try? await Task.sleep(for: .milliseconds(350))
            guard let sheet = window.attachedSheet else { throw failure("missing \(title) sheet") }
            window.endSheet(sheet, returnCode: .cancel)
            for _ in 0..<60 where window.attachedSheet != nil || !window.isKeyWindow {
                try await Task.sleep(for: .milliseconds(25))
            }
            try check(sheet.title == title && window.attachedSheet == nil && window.isKeyWindow, title + " sheet")
            try check(window.makeFirstResponder(canvas), "restore canvas after " + title)
        }
        reset()
        try key("k", 40)
        try await cancelSheet("Backdrop")
        try check(editor.doc.revision == 0, "cancel backdrop")
        canvas.addMark(Mark(tool: .text, a: box.origin, b: box.endPoint, text: "Fixture"))
        try key("\r", 36)
        guard let text = window.firstResponder as? NSTextView, window.attachedSheet == nil,
            text.isDescendant(of: canvas), InlineText.isEditing(in: editor)
        else { throw failure("missing inline text editor") }
        text.insertText("Replacement", replacementRange: text.selectedRange())
        guard
            let escape = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}",
                isARepeat: false, keyCode: 53)
        else { throw failure("Escape key") }
        text.keyDown(with: escape)
        try check(!InlineText.isEditing(in: editor) && window.firstResponder === canvas, "inline Escape focus")
        try check(canvas.selection?.text == "Fixture" && editor.doc.revision == 1, "cancel text edit")
        report.append("PASS editor K backdrop and Return on text, both cancelled")
        return report
    }
}
