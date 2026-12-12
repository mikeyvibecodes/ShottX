import AppKit
@preconcurrency import ApplicationServices

// Only the dedicated hotkey checks register shortcuts. Diagnostics use generated captures.
extension Application {
    func testMode(_ args: [String]) async {
        var result = ""
        do {
            if args.contains("--hotkey-test") {
                result = await Hotkeys.shared.checkDefaults(live: false)
            } else if args.contains("--live-hotkey-test") {
                result = await checkGlobalKeys()
            } else if args.contains("--selection-test") {
                result = try await SelectionChecks.run()
            } else if args.contains("--benchmark") {
                result = Benchmark.run()
            } else if args.contains("--live-test") {
                result = await LiveTest.run()
            } else if let n = args.firstIndex(of: "--editor-test"), args.indices.contains(n + 1) {
                let dir = URL(fileURLWithPath: args[n + 1], isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                result = try await EditorLiveTest.run(directory: dir)
            } else if args.contains("--ui-test") {
                result = try await smoke()
            } else {
                if args.contains("--permissions") {
                    NSApp.activate(ignoringOtherApps: true)
                    if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
                    if !AXIsProcessTrusted() {
                        let options =
                            [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                        _ = AXIsProcessTrustedWithOptions(options)
                    }
                }
                result =
                    "Screen recording = \(CGPreflightScreenCaptureAccess()), accessibility = \(AXIsProcessTrusted()), event posting = \(CGPreflightPostEventAccess())"
            }
        } catch { result = "FAIL \(error.localizedDescription)" }
        print(result)
        fflush(stdout)
        NSApp.terminate(nil)
    }
    func smoke() async throws -> String {
        var report = [String]()
        func failure(_ stage: String) -> NSError {
            NSError(
                domain: "UI", code: 1,
                userInfo: [NSLocalizedDescriptionKey: (report + ["Failed at " + stage]).joined(separator: "\n")])
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        try await Task.sleep(for: .milliseconds(200))

        menus = Menus { [weak self] in self?.route($0) }
        func inspect(_ label: String) async throws {
            try await Task.sleep(for: .milliseconds(350))
            for _ in 0..<40 where NSApp.keyWindow == nil { try await Task.sleep(for: .milliseconds(50)) }
            guard let window = NSApp.keyWindow, window.alphaValue == 1, window.isVisible,
                let root = window.contentView,
                root.bounds.width > 10, root.bounds.height > 10
            else {
                throw failure(
                    label + " missing key window "
                        + NSApp.windows.filter { $0.isVisible }.map { DisplayPlacement.describe($0) }.joined(
                            separator: ", "))
            }
            if DisplayPlacement.constrained, !DisplayPlacement.isOnRequestedScreen(window) {
                throw failure(label + " opened on \(window.screen?.localizedName ?? "-") at \(window.frame)")
            }
            root.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            report.append("PASS \(label)  \(root.bounds.size)  \(window.screen?.localizedName ?? "-")")
        }
        showPalette()
        try await inspect("Palette")
        palette.hide()
        report += try await checkPaletteControls()
        for tab in ["general", "save", "advanced", "hotkeys", "upload"] {
            Preferences.show(tab: tab)
            try await inspect("Settings / " + tab)
            guard NSApp.keyWindow?.toolbar?.selectedItemIdentifier?.rawValue == tab else {
                throw failure("Wrong settings pane " + tab)
            }
        }
        HelpPanel.show()
        Preferences.hide()
        try await inspect("Help")
        let help = NSApp.keyWindow
        guard
            let image = Raster.render(
                size: CGSize(width: 600, height: 400),
                draw: { ctx in
                    ctx.setFillColor(mintInk.cgColor)
                    ctx.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
                })
        else { throw CocoaError(.coderInvalidValue) }
        let e = Editor(doc: Document(image))
        // Exercise the entire standard toolbar even if the user hid individual actions.
        e.toolbar.hidden = []
        e.toolbar.order = []
        e.layout()
        e.show()
        help?.orderOut(nil)
        try await inspect("Editor")
        guard NSApp.keyWindow === e.window else { throw failure("Editor focus") }
        for b in e.tools + e.quick where !b.isHidden {
            guard b.image != nil, b.window === e.window, let parent = b.superview, let root = e.window.contentView,
                let frame = root.superview,
                frame.hitTest(frame.convert(b.bounds.middle, from: b)) === b,
                !parent.bounds.intersection(b.frame).isEmpty
            else {
                throw NSError(
                    domain: "Toolbar", code: 1,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Inactive toolbar control " + (b.identifier?.rawValue ?? "?")
                    ])
            }
            if b.identifier?.rawValue.hasPrefix("tool.") == true {
                b.performClick(nil)
                guard b.identifier?.rawValue == "tool." + e.canvas.tool.rawValue else {
                    throw failure("Tool click " + (b.identifier?.rawValue ?? "?"))
                }
            }
        }
        report.append("PASS visible toolbar hit tests and button actions")
        for id in ["tool.arrow", "tool.blur", "tool.text", "tool.ruler", "tool.select"] {
            e.run(id)
            if "tool." + e.canvas.tool.rawValue != id { throw failure("Tool " + id) }
        }
        report.append("PASS editor tool routing")
        for id in ["resize", "backdrop", "toolbar"] {
            e.run(id)
            try await Task.sleep(for: .milliseconds(400))
            guard let sheet = e.window.attachedSheet else { throw failure("Sheet " + id) }
            report.append("PASS " + id + " sheet")
            e.window.endSheet(sheet, returnCode: .cancel)
            try await Task.sleep(for: .milliseconds(350))
        }
        for (index, title) in ["Continue", "Review Hotkeys"].enumerated() {
            let alert = ShortcutNotice.alert()
            var response: NSApplication.ModalResponse?
            alert.beginSheetModal(for: e.window) { response = $0 }
            try await Task.sleep(for: .milliseconds(400))
            guard e.window.attachedSheet === alert.window, alert.buttons.indices.contains(index),
                alert.buttons[index].title == title, alert.buttons[index].isEnabled
            else { throw failure("Shortcut warning " + title) }
            alert.buttons[index].performClick(nil)
            for _ in 0..<30 where response == nil { try await Task.sleep(for: .milliseconds(50)) }
            guard response == (index == 0 ? .alertFirstButtonReturn : .alertSecondButtonReturn) else {
                throw failure("Shortcut warning response " + title)
            }
        }
        report.append("PASS shortcut warning Continue and Review Hotkeys")
        do {
            report += try await checkEditorControls(e)
            try SliderInteractionCheck.run(e)
            report.append("PASS live slider previews and single undo")
            report += try await checkLocalShortcuts(e)
        } catch {
            throw failure(error.localizedDescription)
        }
        try checkInlineText(e)
        report.append("PASS click to type, Tab sample, move, double-click, rotate, retype, undo and redo")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Export.png(image).write(to: folder.appendingPathComponent("Fixture.png"))
        Library.show(folder: folder) { _ in }
        try await inspect("Library")
        guard let library = NSApp.keyWindow,
            library.representedURL?.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path
        else { throw failure("Library folder") }
        library.close()
        e.window.orderOut(nil)
        for thumbnail in [false, true] {
            report.append(try await checkFloatingControls(image, thumbnail: thumbnail))
        }
        return report.joined(separator: "\n")
    }
}
