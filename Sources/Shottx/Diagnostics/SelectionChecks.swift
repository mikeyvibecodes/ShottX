import AppKit

/// Drives the real local event monitor with a generated image. All events are
/// scoped to the selector window. No display pixels or global input are needed.
@MainActor enum SelectionChecks {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func run() async throws -> String {
        guard let screen = DisplayPlacement.requestedScreen else { throw Failure("No requested display") }
        let scale = screen.backingScaleFactor
        let size = CGSize(width: screen.frame.width * scale, height: screen.frame.height * scale)
        guard
            let fixture = Raster.render(
                size: size,
                draw: { context in
                    context.setFillColor(CGColor(srgbRed: 0.10, green: 0.14, blue: 0.17, alpha: 1))
                    context.fill(CGRect(origin: .zero, size: size))
                    context.setFillColor(CGColor(srgbRed: 0.19, green: 0.35, blue: 0.35, alpha: 1))
                    for x in stride(from: CGFloat(0), to: size.width, by: 24 * scale) {
                        context.fill(CGRect(x: x, y: 0, width: 1, height: size.height))
                    }
                    for y in stride(from: CGFloat(0), to: size.height, by: 24 * scale) {
                        context.fill(CGRect(x: 0, y: y, width: size.width, height: 1))
                    }
                })
        else { throw Failure("Could not make test grid") }

        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        try await Task.sleep(for: .milliseconds(250))
        let origin = screen.frame.middle.shifted(-120, -50)
        let target = CGRect(origin: origin, size: CGSize(width: 240, height: 100))
        let scenarios: [(String, Selector.Selection?)] = [
            ("area", .area(target)),
            ("square", .area(CGRect(origin: origin, size: CGSize(width: 240, height: 240)))),
            ("window", .window(0)), ("legacy", .legacy), ("cancel", nil),
        ]
        var passed = [String]()
        for (name, expected) in scenarios {
            let picker = Selector.Picker(mode: .area, canCycle: true, windows: [target, screen.frame])
            let request = Task { await Selector.pick(frames: [(screen, fixture)], picker: picker, lens: true) }
            defer { request.cancel() }
            try await Task.sleep(for: .milliseconds(140))
            guard
                let panel = NSApp.windows.first(where: { $0 is NSPanel && $0.isVisible && $0.frame == screen.frame }
                ),
                DisplayPlacement.isOnRequestedScreen(panel)
            else {
                let windows = NSApp.windows.filter(\.isVisible).map { DisplayPlacement.describe($0) }
                throw Failure("Missing panel for " + name + " " + windows.joined(separator: ", "))
            }
            let number = panel.windowNumber
            let flags: NSEvent.ModifierFlags = name == "square" ? .shift : []
            func mouse(_ type: NSEvent.EventType, _ p: CGPoint) throws {
                guard panel.isKeyWindow,
                    let event = NSEvent.mouseEvent(
                        with: type, location: panel.convertPoint(fromScreen: p), modifierFlags: flags,
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: number, context: nil,
                        eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
                else { throw Failure("Mouse event failed") }
                NSApp.sendEvent(event)
            }
            func key(_ text: String, _ code: UInt16) throws {
                for type in [NSEvent.EventType.keyDown, .keyUp] where panel.isKeyWindow {
                    guard
                        let event = NSEvent.keyEvent(
                            with: type, location: .zero, modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: number, context: nil,
                            characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)
                    else { throw Failure("Key event failed") }
                    NSApp.sendEvent(event)
                }
            }
            switch name {
            case "window":
                try key(" ", 49)
                try mouse(.leftMouseDown, target.middle)
                try mouse(.leftMouseUp, target.middle)
            case "legacy":
                try key(" ", 49)
                try key(" ", 49)
            case "cancel":
                try key("\u{1b}", 53)
            default:
                try key("l", 37)
                try key("z", 6)
                try mouse(.leftMouseDown, origin)
                try mouse(.leftMouseDragged, target.endPoint)
                try mouse(.leftMouseUp, target.endPoint)
            }
            guard !panel.isVisible else { throw Failure("Selector remained open during " + name) }
            let result = await request.value
            guard result == expected else {
                throw Failure("Wrong selection for \(name) — \(String(describing: result))")
            }
            passed.append("PASS selector " + name)
        }
        return passed.joined(separator: "\n")
    }
}
