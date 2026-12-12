import AppKit

extension Application {
    /// Exercise native buttons. Replace only the side effects that would touch
    /// the system clipboard, write outside our test folder or upload a screenshot.
    func checkEditorControls(_ editor: Editor) async throws -> [String] {
        var report = [String]()
        let canvas = editor.canvas
        let previousClipboard = editor.clipboard
        let board = NSPasteboard.withUniqueName()
        editor.clipboard = EditorClipboard(board)
        defer {
            editor.clipboard = previousClipboard
            board.releaseGlobally()
        }
        let image = editor.doc.base
        func check(_ condition: Bool, _ name: String) throws {
            if !condition {
                throw NSError(
                    domain: "Editor controls", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Control failed: " + name])
            }
        }
        func click(_ button: NSButton) throws {
            let name = button.identifier?.rawValue ?? button.title
            guard let root = editor.window.contentView, let frame = root.superview else {
                throw CocoaError(.coderInvalidValue)
            }
            try check(editor.window.isKeyWindow, name + " lost focus. " + DisplayPlacement.describe(editor.window))
            try check(!button.isHiddenOrHasHiddenAncestor, name + " hidden")
            try check(button.isEnabled, name + " disabled")
            let hit = frame.hitTest(frame.convert(button.bounds.middle, from: button))
            try check(hit === button, name + " hit " + (hit?.identifier?.rawValue ?? "another view"))
            button.performClick(nil)
        }
        var output = ""
        var outputSize = CGSize.zero
        var lastCopy: CGImage?
        editor.output = { id, image, _, _, completed in
            output = id
            outputSize = image.pixels.size
            if id == "copy" { lastCopy = image }
            completed()
        }
        editor.appAction = { output = $0 }
        for button in editor.quick {
            let action = button.identifier?.rawValue ?? ""
            output = ""
            try click(button)
            try check(output == action, action + " callback returned " + output)
            if !editor.window.isVisible {
                editor.show()
                try await Task.sleep(for: .milliseconds(350))
            }
        }
        if let append = editor.tools.first(where: { $0.identifier?.rawValue == "append" }) {
            try click(append)
            try check(output == "append", "Append")
        }
        report.append("PASS copy, save, pin, upload and append button routing")
        try click(editor.sizeButton)
        try check(canvas.pointUnits, "Point units")
        try click(editor.sizeButton)
        try check(!canvas.pointUnits, "Pixel units")
        canvas.scale(2)
        try click(editor.zoomButton)
        try check(
            canvas.visibleRect.contains(
                CGRect(between: canvas.screen(canvas.crop.origin), canvas.screen(canvas.crop.endPoint))), "Fit")
        let sample = CGRect(x: 64, y: 52, width: 128, height: 80)
        func select() {
            editor.doc = Document(image)
            editor.reset()
            canvas.area = sample
            canvas.refresh()
        }
        select()
        guard let copy = editor.quick.first(where: { $0.identifier?.rawValue == "copy" }) else {
            throw CocoaError(.coderInvalidValue)
        }
        try click(copy)
        try check(output == "copy" && outputSize == sample.size && editor.window.isVisible, "Copy selection")
        canvas.clear()
        canvas.addMark(Mark(tool: .arrow, a: sample.origin, b: sample.endPoint, color: 0x0055ee))
        lastCopy = nil
        try click(copy)
        try check(lastCopy?.pixels == image.pixels, "Copy included the screenshot behind the selected arrow")
        if let copied = lastCopy, let expected = editor.doc.rendered() {
            try check(try Export.png(copied) == Export.png(expected), "Copied annotation pixels")
        } else {
            throw CocoaError(.coderInvalidValue)
        }
        editor.show()
        try await Task.sleep(for: .milliseconds(350))
        select()
        try click(editor.contrast)
        await editor.contrastJob?.value
        try check(editor.apca && editor.contrast.title.contains("Lc"), "APCA")
        try click(editor.contrast)
        await editor.contrastJob?.value
        try check(!editor.apca && editor.contrast.title.contains(":1"), "WCAG")
        report.append("PASS pixel and point units, fit, APCA and WCAG")
        for button in editor.selectionButtons {
            select()
            output = ""
            let action = button.identifier?.rawValue ?? ""
            try click(button)
            switch action {
            case "crop": try check(editor.doc.page.crop == sample, action)
            case "read": try check(output == "read", action)
            case "blur", "erase":
                try check(
                    editor.doc.page.marks.last?.tool == .blur
                        && editor.doc.page.marks.last?.style == (action == "erase" ? 1 : 0), action)
            case "imprint": try check(editor.doc.page.marks.last?.text == canvas.dimensions(sample), action)
            case "cutArea":
                await editor.pendingCut?.value
                try check(editor.doc.revision == 1 && readPasteboard(board)?.pixels.size == sample.size, action)
            case "adjust": try check(canvas.area != nil, action)
            default: try check(false, action)
            }
        }
        report.append("PASS all seven selection actions")
        editor.doc = Document(image)
        editor.reset()
        canvas.choose(.rect)
        canvas.addMark(canvas.make(.rect, sample.origin, sample.endPoint))
        func change(_ control: NSControl) throws {
            try check(control.sendAction(control.action, to: control.target), "Style control")
        }
        editor.weight.doubleValue = 9
        try change(editor.weight)
        editor.alpha.doubleValue = 65
        try change(editor.alpha)
        editor.swatch.color = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        try change(editor.swatch)
        editor.style.selectItem(at: 1)
        try change(editor.style)
        try check(
            canvas.selection?.weight == 9 && canvas.selection?.opacity == 0.65 && canvas.selection?.style == 1
                && canvas.selection?.color == 0xff0000, "Properties")
        report.append("PASS weight, opacity, color and style controls")
        editor.doc = Document(image)
        editor.reset()
        return report
    }
}
