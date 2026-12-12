// Run with review-windows.sh. Only renders windows created by this process.
import AppKit

@testable import Shottx

@main @MainActor
struct WindowReview {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ detail: String) { errorDescription = detail }
    }

    static func main() {
        let app = NSApplication.shared
        guard CommandLine.arguments.count >= 4, DisplayPlacement.requestedScreen != nil,
            Bundle.main.bundleIdentifier != "app.shottx.desktop"
        else { exit(2) }
        app.setActivationPolicy(.regular)
        app.appearance = NSAppearance(named: CommandLine.arguments[2] == "light" ? .aqua : .darkAqua)
        Task { @MainActor in
            do {
                try await review(URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
                print("PASS window review")
                fflush(stdout)
                app.terminate(nil)
            } catch {
                print("FAIL", error.localizedDescription)
                exit(1)
            }
        }
        app.run()
    }

    private static func findControl(in view: NSView, named name: String) -> NSButton? {
        if let button = view as? NSButton, button.identifier?.rawValue == name { return button }
        for child in view.subviews {
            if let match = findControl(in: child, named: name) { return match }
        }
        return nil
    }

    private static func review(_ output: URL) async throws {
        Preferences.register()
        let fixture = output.appending(path: "Examples", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        guard
            let image = Raster.render(
                size: NSSize(width: 680, height: 380),
                draw: { context in
                    context.setFillColor(NSColor.systemTeal.cgColor)
                    context.fill(CGRect(x: 0, y: 0, width: 680, height: 380))
                    context.setFillColor(NSColor.systemYellow.cgColor)
                    context.fillEllipse(in: CGRect(x: 80, y: 70, width: 240, height: 240))
                })
        else { throw Failure("Fixture") }
        try Export.png(image).write(to: fixture.appending(path: "Sun.png"))

        @MainActor func snapshot(_ name: String, _ target: NSWindow? = nil) async throws {
            try await Task.sleep(for: .milliseconds(425))
            // Both launch activation and changing Spaces can outlast the reveal animation.
            for _ in 0..<30 {
                if let window = target ?? NSApp.keyWindow, window.isVisible, window.alphaValue == 1,
                    DisplayPlacement.isOnRequestedScreen(window)
                {
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard let window = target ?? NSApp.keyWindow else { throw Failure(name + " has no key window") }
            guard window.isVisible, window.alphaValue == 1, DisplayPlacement.isOnRequestedScreen(window),
                let frame = window.contentView?.superview
            else { throw Failure(name + " placement " + DisplayPlacement.describe(window)) }
            frame.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            guard let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)
            else { throw Failure(name + " backing store") }
            frame.cacheDisplay(in: frame.bounds, to: bitmap)
            if let controls = findControl(in: frame, named: "moveInspector"), !controls.isHiddenOrHasHiddenAncestor
            {
                let point = frame.convert(controls.bounds.middle, from: controls)
                let rect = frame.convert(controls.bounds, from: controls)
                guard frame.hitTest(point) === controls else { throw Failure(name + " move button hit test") }
                let scale = CGFloat(bitmap.pixelsWide) / frame.bounds.width
                let cx = Int(point.x * scale)
                let cy = Int((frame.isFlipped ? point.y : frame.bounds.height - point.y) * scale)
                let radius = Int(min(rect.width, rect.height) * scale * 0.4)
                var light = CGFloat(0), dark = CGFloat(1)
                for y in (cy - radius)...(cy + radius) {
                    for x in (cx - radius)...(cx + radius) {
                        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        light = max(light, color.greenComponent)
                        dark = min(dark, color.greenComponent)
                    }
                }
                guard light - dark > 0.16 else { throw Failure(name + " invisible move button at \(point)") }
            }
            guard let png = bitmap.representation(using: .png, properties: [:]) else { throw Failure(name) }
            try png.write(to: output.appending(path: name + ".png"))
            print("PASS", name, frame.bounds.size)
        }

        let palette = Palette()
        let labels = ["area", "full", "ocr"].map { ($0, Hotkeys.shared.label($0)) }
        palette.show(
            labels: Dictionary(uniqueKeysWithValues: labels), hasRecent: false, action: { _ in }, drop: { _ in })
        try await snapshot("palette")
        palette.hide()
        for name in ["general", "save", "hotkeys", "advanced", "upload", "general"] {
            Preferences.show(tab: name)
            try await snapshot("settings-" + name)
            guard NSApp.keyWindow?.toolbar?.selectedItemIdentifier?.rawValue == name
            else { throw Failure("Selected pane " + name) }
        }
        Preferences.hide()
        HelpPanel.show()
        try await snapshot("help")
        NSApp.keyWindow?.orderOut(nil)
        Library.show(folder: fixture) { _ in }
        try await snapshot("library")
        NSApp.keyWindow?.close()

        let editor = Editor(doc: Document(image))
        let window = editor.window
        window.animationBehavior = .none
        editor.show()
        try await snapshot("editor")
        editor.canvas.choose(.arrow)
        guard let styles = editor.footer.subviews.compactMap({ $0 as? NSSegmentedControl }).first,
            styles.segmentCount == Ink.styles(.arrow).count, !styles.isHiddenOrHasHiddenAncestor
        else { throw Failure("Arrow inspector") }
        for index in 0..<styles.segmentCount {
            styles.selectedSegment = index
            guard styles.sendAction(styles.action, to: styles.target),
                editor.canvas.styles[.arrow] == index, editor.style.indexOfSelectedItem == index,
                styles.image(forSegment: index) != nil
            else { throw Failure("Arrow style") }
        }
        try await snapshot("arrow-styles", window)
        editor.canvas.choose(.text)
        editor.text(at: NSPoint(x: 165, y: 130))
        guard let input = window.firstResponder as? NSTextView, input.isDescendant(of: editor.canvas)
        else { throw Failure("Inline typing") }
        input.insertText("First draft", replacementRange: input.selectedRange())
        try await snapshot("typing", window)
        input.insertText(" on the screenshot", replacementRange: input.selectedRange())
        InlineText.commit(in: editor)
        try await snapshot("text", window)
        for name in ["resize", "backdrop", "toolbar"] {
            editor.run(name)
            guard let sheet = window.attachedSheet else { throw Failure(name + " sheet missing") }
            try await snapshot(name, sheet)
            window.endSheet(sheet, returnCode: .cancel)
            try await Task.sleep(for: .milliseconds(300))
        }
        for width in [734, 862, 1150] {
            window.setContentSize(NSSize(width: width, height: 475))
            let panel = editor.footer
            guard
                let move = panel.subviews.first(where: { $0.identifier?.rawValue == "moveInspector" }) as? NSButton,
                move.action != nil, !move.isHiddenOrHasHiddenAncestor
            else { throw Failure("Move inspector control") }
            let before = panel.frame
            move.performClick(nil)
            guard before.intersection(panel.frame).isEmpty, editor.canvas.frame.contains(panel.frame),
                !editor.canvas.isHidden
            else { throw Failure("Inspector blocked after ordinary resize") }
            try await snapshot("editor-\(width)-moved", window)
            move.performClick(nil)
            guard panel.frame == before else { throw Failure("Inspector return position") }
            editor.run("fit")
            for level in [NSWindow.Level.normal, .floating] {
                window.level = level
                let name = "editor-\(width)-\(level.rawValue)"
                try await snapshot(name, window)
                guard let frame = window.contentView?.superview else { throw Failure(name) }
                let header = frame.convert(editor.top.bounds, from: editor.top)
                for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                    guard let button = window.standardWindowButton(kind) else { throw Failure(name) }
                    let p = frame.convert(button.bounds.middle, from: button)
                    guard abs(p.y - header.midY) <= 1, frame.hitTest(p) === button else {
                        throw Failure(name + " displaced window controls")
                    }
                }
            }
        }
        window.level = .normal
        window.standardWindowButton(.closeButton)?.performClick(nil)
        guard !window.isVisible else { throw Failure("Close button") }
        editor.show()
        try await snapshot("reopened", window)
        window.orderOut(nil)

        for preview in [false, true] {
            guard let panel = Floating.show(image, scale: 2, thumbnail: preview, autoHide: false, action: { _ in })
            else { throw Failure("Floating panel") }
            if let view = panel.contentView,
                let hover = NSEvent.enterExitEvent(
                    with: .mouseEntered, location: view.bounds.middle, modifierFlags: [], timestamp: 0,
                    windowNumber: panel.windowNumber, context: nil, eventNumber: 1, trackingNumber: 1, userData: nil
                )
            {
                view.mouseEntered(with: hover)
            }
            try await snapshot(preview ? "preview" : "pin", panel)
            panel.close()
        }
    }
}
