import AppKit

extension Application {
    /// Send local events through the hosting view. The palette has fixed 364 × 394
    /// point geometry, and no event is posted to other apps or the system queue.
    func checkPaletteControls() async throws -> [String] {
        let fixture = Palette()
        defer { fixture.hide() }
        let controls: [(name: String, id: String?, x: CGFloat, y: CGFloat)] = [
            ("Capture Area", "area", 150, 87), ("Full Screen", "full", 125, 147),
            ("Window", "window", 110, 185), ("Scrolling Capture", "scroll", 120, 223),
            ("Recognize Text", "ocr", 140, 261), ("Open Image", "file", 135, 310),
            ("Paste", "clipboard", 301, 310), ("Library", "library", 64, 370),
            ("Settings", "settings", 303, 27), ("Open Last", "show", 300, 370),
            ("Close", nil, 337, 27),
        ]
        var report = [String]()
        func failure(_ message: String) -> NSError {
            NSError(domain: "Palette", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        var received = [String]()
        func present(_ name: String, hasRecent: Bool) async throws -> NSWindow {
            received.removeAll()
            fixture.show(
                labels: [:], hasRecent: hasRecent,
                action: { received.append($0) }, drop: { _ in received.append("drop") })
            try await Task.sleep(for: .milliseconds(300))
            guard let panel = NSApp.keyWindow, panel.isVisible, panel.title == "Shottx",
                panel.alphaValue == 1, panel.contentView?.bounds.size == NSSize(width: 364, height: 394),
                !DisplayPlacement.constrained || DisplayPlacement.isOnRequestedScreen(panel)
            else { throw failure("Palette not ready for " + name) }
            return panel
        }

        for control in controls {
            let panel = try await present(control.name, hasRecent: control.id != nil)
            guard let root = panel.contentView else { throw failure("Missing palette content") }

            func click(_ x: CGFloat, _ y: CGFloat) throws {
                let location = CGPoint(x: x, y: root.bounds.height - y)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    guard
                        let event = NSEvent.mouseEvent(
                            with: type, location: location, modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                            context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
                    else { throw failure("Could not create click") }
                    panel.sendEvent(event)
                }
            }
            if control.id == nil {
                try click(300, 370)
                try await Task.sleep(for: .milliseconds(75))
                guard panel.isVisible && received.isEmpty else {
                    throw failure("Open Last was enabled unexpectedly")
                }
                report.append("PASS palette Open Last disabled without a recent capture")
            }
            try click(control.x, control.y)
            for _ in 0..<20 where panel.isVisible { try await Task.sleep(for: .milliseconds(25)) }
            guard !panel.isVisible, received == (control.id.map { [$0] } ?? []) else {
                throw failure("Palette \(control.name) received \(received), visible \(panel.isVisible)")
            }
            report.append("PASS palette " + control.name)
        }

        // Keep the report keyed to the eleven physical targets. Exercise their keyboard
        // equivalents using only fixture callbacks, with a new selection on every show.
        typealias Key = (text: String, code: UInt16)
        let up: Key = ("\u{f700}", 126), down: Key = ("\u{f701}", 125), enter: Key = ("\r", 36)
        let sequences: [(name: String, recent: Bool, keys: [Key], id: String?)] = [
            ("Skip disabled Open Last", false, [up, enter], "library"),
            ("Return after reopening", false, [enter], "area"),
            ("Choose Window", false, [down, down, enter], "window"),
            ("Select Open Last", true, [up, (" ", 49)], "show"),
            ("Scrolling shortcut", false, [("s", 1)], "scroll"),
            ("Escape after navigating", true, [down, ("\u{1b}", 53)], nil),
        ]
        for sequence in sequences {
            let panel = try await present(sequence.name, hasRecent: sequence.recent)
            for key in sequence.keys {
                guard panel.isKeyWindow, panel.isVisible, received.isEmpty,
                    let event = NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                        context: nil, characters: key.text, charactersIgnoringModifiers: key.text,
                        isARepeat: false, keyCode: key.code)
                else { throw failure("Could not send key for " + sequence.name) }
                panel.sendEvent(event)
            }
            guard !panel.isVisible, received == (sequence.id.map { [$0] } ?? []) else {
                throw failure("Palette \(sequence.name) received \(received), visible \(panel.isVisible)")
            }
        }
        return report
    }
}
