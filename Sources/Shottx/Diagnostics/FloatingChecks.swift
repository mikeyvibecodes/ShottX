import AppKit

extension Application {
    func checkFloatingControls(_ image: CGImage, thumbnail: Bool) async throws -> String {
        let title = thumbnail ? "Screenshot Preview" : "Pinned Screenshot"
        let direct = thumbnail ? ["edit", "copy", "save", "ocr", "pin", "upload"] : ["edit", "copy"]
        var received = [String]()
        var finishAction: Floating.Completion?
        defer { Floating.closeAll() }

        func show(_ preview: Bool, scale: CGFloat = 1) async throws -> FloatingPanel {
            let perform: Floating.Action = { id, _, complete in
                received.append(id)
                if id == "save" || id == "saveAs" || (preview && ["copy", "ocr", "pin"].contains(id)) {
                    finishAction = complete
                } else {
                    complete(.success(()))
                }
            }
            guard
                let panel = Floating.show(
                    image, scale: scale, thumbnail: preview, autoHide: false, perform: perform)
            else { throw FloatingFailure("Missing display for " + title) }
            for _ in 0..<20 where !panel.isVisible || panel.alphaValue != 1 {
                try await Task.sleep(for: .milliseconds(25))
            }
            guard panel.isVisible, panel.alphaValue == 1, panel.thumbnail == preview,
                panel.title == (preview ? "Screenshot Preview" : "Pinned Screenshot"),
                !DisplayPlacement.constrained || DisplayPlacement.isOnRequestedScreen(panel)
            else { throw FloatingFailure(DisplayPlacement.describe(panel)) }
            return panel
        }

        // Simulate delivery locally without touching the clipboard, files, or history.
        var panel = try await show(thumbnail)
        func exercise(_ id: String, _ perform: (FloatingPanel) throws -> Void) async throws {
            if !panel.isVisible { panel = try await show(thumbnail) }
            try perform(panel)
            if let complete = finishAction {
                finishAction = nil
                if thumbnail { panel.outsideClick(modalWindow: nil) }
                guard panel.isVisible else { throw FloatingFailure("Pending " + id) }
                complete(.success(()))
            }
            let expected = id == "close" ? [] : [id]
            guard received == expected,
                panel.isVisible == (id != "close" && (!thumbnail || id == "upload" || id == "saveAs"))
            else {
                throw FloatingFailure("\(title) \(id) received \(received), visible \(panel.isVisible)")
            }
            received.removeAll()
        }

        if thumbnail {
            try panel.press("o", 31)
            guard panel.isVisible, received == ["ocr"], let complete = finishAction else {
                throw FloatingFailure("Pending OCR shortcut")
            }
            finishAction = nil
            complete(.failure(FloatingFailure("Simulated empty OCR result")))
            guard panel.isVisible else { throw FloatingFailure("Preview lost after failed OCR") }
            received.removeAll()
            try await exercise("copy") { try $0.clickControl("copy") }
        }

        for id in direct {
            try await exercise(id) { try $0.clickControl(id) }
        }
        if !thumbnail {
            let size = panel.frame.size
            try panel.clickControl("collapse")
            guard panel.collapsed, panel.frame.height < size.height else { throw FloatingFailure("Collapse") }
            try await exercise("copy") { try $0.clickControl("copy") }
            try panel.clickControl("collapse")
            guard !panel.collapsed, panel.frame.size == size else { throw FloatingFailure("Expand") }
        }
        try await exercise("close") { try $0.clickControl("close") }

        // Use the same menu as More and right-click without entering a modal tracking loop.
        let outputs = ["edit", "copy", "save", "saveAs", "ocr", "upload"] + (thumbnail ? ["pin"] : [])
        for id in outputs + ["close"] {
            try await exercise(id) { try $0.chooseAction(id) }
        }

        var keys: [(String, UInt16, NSEvent.ModifierFlags, String)] = [
            ("\r", 36, [], "edit"), ("\u{3}", 76, [], "edit"), ("c", 8, .command, "copy"),
            ("s", 1, .command, "save"), ("S", 1, [.command, .shift], "saveAs"),
            ("o", 31, .command, "ocr"), ("t", 17, .command, "ocr"),
            ("e", 14, .command, "upload"), ("u", 32, .command, "upload"),
        ]
        if thumbnail { keys += [(" ", 49, [], "edit"), ("p", 35, .command, "pin")] }
        for (text, code, flags, id) in keys {
            try await exercise(id) { try $0.press(text, code, flags) }
        }
        if !thumbnail { try panel.checkPinTransitions() }
        try await exercise("close") { try $0.press("w", 13) }
        try await exercise("close") { try $0.press("\u{1b}", 53, []) }

        if !thumbnail {
            // Force the smallest pin frame, then close both an expanded and a collapsed pin.
            let small = try await show(false, scale: CGFloat(max(image.width, image.height)))
            try small.press("[", 33)
            try small.clickControl("copy")
            guard small.isVisible, received == ["copy"] else { throw FloatingFailure("Small pin Copy") }
            received.removeAll()
            let preview = try await show(true)
            let compact = try await show(false)
            try compact.press(" ", 49, [])
            guard compact.collapsed, small.isVisible, compact.isVisible, preview.isVisible else {
                throw FloatingFailure("Mixed panel setup")
            }
            Floating.closePins()
            Floating.closePins()
            guard !small.isVisible, !compact.isVisible, preview.isVisible, received.isEmpty else {
                throw FloatingFailure("Close All Pins")
            }
            try preview.clickControl("upload")
            guard preview.isVisible, received == ["upload"] else {
                throw FloatingFailure("Preview after Close All Pins")
            }
        }

        let controls = direct + (thumbnail ? [] : ["collapse", "expand"]) + ["close", "menu", "keyboard"]
        return "PASS " + title + " " + controls.joined(separator: ", ") + (thumbnail ? "" : ", closePins")
    }
}

private struct FloatingFailure: LocalizedError {
    let errorDescription: String?
    init(_ detail: String) { errorDescription = "Floating controls failed: " + detail }
}

private extension FloatingPanel {
    func clickControl(_ id: String) throws {
        guard let view = contentView, let parent = view.superview else { throw FloatingFailure(title) }
        if !thumbnail && !collapsed {
            guard
                let event = NSEvent.enterExitEvent(
                    with: .mouseEntered, location: view.bounds.middle, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber,
                    context: nil, eventNumber: 1, trackingNumber: 1, userData: nil)
            else { throw FloatingFailure("Pin hover") }
            view.mouseEntered(with: event)
        }
        view.layoutSubtreeIfNeeded()
        let buttons = view.subviews.flatMap(\.subviews).compactMap { $0 as? NSButton }
        guard let button = buttons.first(where: { $0.identifier?.rawValue == id }),
            buttons.contains(where: { $0.identifier?.rawValue == "more" }),
            let toolbar = button.superview, view.bounds.contains(toolbar.frame)
        else { throw FloatingFailure("\(title) missing or clipped toolbar for \(id)") }
        var right = toolbar.bounds.minX
        for control in buttons {
            guard control.isEnabled, !control.isHiddenOrHasHiddenAncestor,
                control.frame.minX >= right, toolbar.bounds.contains(control.frame),
                view.hitTest(parent.convert(control.bounds.middle, from: control)) === control
            else { throw FloatingFailure("\(title) hit test for \(control.toolTip ?? id)") }
            right = control.frame.maxX
        }
        if let label = view.subviews.first(where: { $0 is NSTextField }), !label.isHidden {
            guard view.bounds.contains(label.frame), label.frame.intersection(toolbar.frame).isEmpty else {
                throw FloatingFailure("Pin readout overlaps controls")
            }
        }
        button.performClick(nil)
    }

    func chooseAction(_ id: String) throws {
        let menu = actionMenu()
        guard let index = menu.items.firstIndex(where: { $0.representedObject as? String == id }),
            menu.items[index].isEnabled
        else { throw FloatingFailure("\(title) menu missing \(id)") }
        menu.performActionForItem(at: index)
    }

    // Route synthetic keys only to this panel, never the application or system event queue.
    func press(_ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = .command) throws {
        guard isVisible,
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)
        else { throw FloatingFailure("\(title) key \(code)") }
        if flags.contains(.command) {
            guard performKeyEquivalent(with: event) else { throw FloatingFailure("\(title) shortcut \(text)") }
        } else {
            keyDown(with: event)
        }
    }

    func checkPinTransitions() throws {
        let origin = frame.origin
        try press("\u{F702}", 123, [])
        try press("\u{F700}", 126, .shift)
        guard frame.origin == NSPoint(x: origin.x - 1, y: origin.y + 10) else { throw FloatingFailure("Nudge") }
        try press("\u{F703}", 124, [])
        try press("\u{F701}", 125, .shift)
        guard frame.origin == origin else { throw FloatingFailure("Reverse nudge") }

        for menu in [false, true] {
            func invoke(_ id: String, _ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = .command)
                throws
            {
                if menu { try chooseAction(id) } else { try press(text, code, flags) }
            }
            let initial = zoom
            try invoke("zoomIn", "=", 24)
            guard zoom > initial else { throw FloatingFailure("Zoom in") }
            try invoke("zoomOut", "-", 27)
            guard abs(zoom - initial) < 0.001 else { throw FloatingFailure("Zoom out") }
            try invoke("zoomIn", "+", 24, [.command, .shift])
            guard zoom > initial else { throw FloatingFailure("Zoom in (+)") }
            try invoke("reset", "0", 29)
            guard zoom == 1 else { throw FloatingFailure("Reset zoom") }
            try invoke("dim", "[", 33)
            guard alphaValue < 1 else { throw FloatingFailure("Dim") }
            try invoke("brighten", "]", 30)
            guard abs(alphaValue - 1) < 0.001 else { throw FloatingFailure("Brighten") }
            let size = frame.size
            try invoke("collapse", " ", 49, [])
            guard collapsed, frame.height < size.height else { throw FloatingFailure("Collapse") }
            try press("=", 24)
            guard collapsed, zoom == 1 else { throw FloatingFailure("Zoom while collapsed") }
            try invoke("collapse", " ", 49, [])
            guard !collapsed, frame.size == size else { throw FloatingFailure("Expand") }
        }
        for (id, expected) in [("half", 0.5), ("double", 2.0), ("reset", 1.0)] {
            try chooseAction(id)
            guard abs(zoom - expected) < 0.001 else { throw FloatingFailure("Preset " + id) }
        }
        try chooseAction("dim")
        try chooseAction("opaque")
        guard alphaValue == 1 else { throw FloatingFailure("Full opacity") }
    }
}
