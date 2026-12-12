import AppKit

@testable import Shottx

/// Exercise transitions through the actual application coordinator in an isolated process.
@main @MainActor
struct ReviewJourneys {
    struct Failure: Error {
        let detail: String
        init(_ detail: String) { self.detail = detail }
    }

    static func main() {
        let app = NSApplication.shared
        guard Bundle.main.bundleIdentifier == nil, DisplayPlacement.requestedScreen != nil,
            CommandLine.arguments.contains("--ui-test")
        else { exit(2) }
        app.setActivationPolicy(.regular)
        Task {
            do { try await review() } catch {
                print("FAIL", error)
                exit(1)
            }
            print("PASS document journeys")
            fflush(stdout)
            app.terminate(nil)
        }
        app.run()
    }

    private static func wait(_ stage: String, until ready: () -> Bool) async throws {
        for _ in 0..<100 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(35))
        }
        throw Failure(stage)
    }

    private static func review() async throws {
        Preferences.register()
        let id = "Shottx-Local-" + UUID().uuidString
        guard let settings = UserDefaults(suiteName: id) else { throw Failure("isolated defaults") }
        defer { settings.removePersistentDomain(forName: id) }
        settings.set(1, forKey: "historyLimit")
        let app = Application(historySettings: settings)
        let size = CGSize(width: 480, height: 320)
        guard
            let bitmap = Raster.render(
                size: size,
                draw: { ctx in
                    ctx.setFillColor(NSColor.systemTeal.cgColor)
                    ctx.fill(CGRect(origin: .zero, size: size))
                })
        else { throw Failure("synthetic capture") }
        let page = app.add(bitmap)
        guard let editor = app.editor else { throw Failure("first open") }
        let window = editor.window
        defer {
            Floating.closeAll()
            window.close()
        }
        try await wait("editor focus") {
            window.isKeyWindow && window.alphaValue == 1 && DisplayPlacement.isOnRequestedScreen(window)
        }
        editor.canvas.addMark(Mark(tool: .arrow, a: .init(x: 80, y: 60), b: .init(x: 210, y: 130)))
        editor.run("pin")
        func panel() -> FloatingPanel? {
            NSApp.windows.compactMap { $0 as? FloatingPanel }.first { $0.isVisible && $0.alphaValue == 1 }
        }
        try await wait("floating pin") { panel() != nil }
        guard let pin = panel(), DisplayPlacement.isOnRequestedScreen(pin),
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: pin.windowNumber,
                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)
        else { throw Failure("pin placement") }
        pin.makeKeyAndOrderFront(nil)
        try await wait("pin focus") { pin.isKeyWindow }
        pin.sendEvent(event)
        try await wait("edit from pin") { window.isKeyWindow }
        guard app.pages.count == 1, editor.doc === page, editor.doc.page.marks.first?.tool == .arrow, page.canUndo
        else { throw Failure("Edit on full-page pin discarded editable arrow or Undo") }
        pin.close()
        editor.run("undo")
        guard page.page.marks.isEmpty else { throw Failure("pin undo") }
        editor.run("redo")
        print("PASS pin → Return → same editable arrow → undo → redo")

        // A thumbnail-only capture evicts A at a history limit of one. Add Capture
        // still belongs to the visible editor, including while the picker hides it.
        window.orderOut(nil)
        let latest = app.add(bitmap, edit: false)
        app.restoreAfterCapture(page)
        guard app.pages.count == 1, app.current === latest, window.isVisible,
            editor.doc === page
        else { throw Failure("one-entry setup") }
        window.orderOut(nil)
        guard app.canAppend(to: page, revision: page.editRevision), page.appendCapture(bitmap),
            page.page.marks.map(\.tool) == [.overlay, .arrow], latest.page.marks.isEmpty
        else { throw Failure("Add Capture lost the visible editor after history eviction") }
        app.restoreAfterCapture(page)
        editor.run("undo")
        guard page.page.marks.map(\.tool) == [.arrow], app.current === latest else {
            throw Failure("appending to the editor changed the newer page")
        }
        print("PASS history limit one → hidden capture → append to original editor → undo")

        settings.set(6, forKey: "historyLimit")
        app.settingsChanged()
        let retained = app.add(bitmap)
        editor.canvas.addMark(Mark(tool: .arrow, a: .init(x: 80, y: 60), b: .init(x: 210, y: 130)))
        let second = app.add(bitmap, edit: false)
        guard app.current === retained, app.pages.first === second,
            app.canAppend(to: retained, revision: retained.editRevision)
        else { throw Failure("hidden capture retargeted Add") }
        editor.run("resize")
        try await wait("resize sheet") { window.attachedSheet?.isVisible == true }
        guard let sheet = window.attachedSheet, let root = sheet.contentView else { throw Failure("resize sheet") }
        func children(_ parent: NSView) -> [NSView] { [parent] + parent.subviews.flatMap(children) }
        let controls = children(root)
        guard let presets = controls.compactMap({ $0 as? NSSegmentedControl }).first,
            let half = (0..<presets.segmentCount).first(where: { presets.label(forSegment: $0) == "50%" }),
            let apply = controls.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Resize" })
        else { throw Failure("resize buttons") }
        presets.selectedSegment = half
        guard presets.sendAction(presets.action, to: presets.target) else { throw Failure("half preset") }
        app.route("show")
        guard editor.doc === retained, sheet === window.attachedSheet,
            !app.canAppend(to: retained, revision: retained.editRevision)
        else { throw Failure("global change under resize sheet") }
        apply.performClick(nil)
        try await wait("resize applied to A") {
            retained.base.width == 240 && retained.base.height == 160 && window.attachedSheet == nil
        }
        guard second.base.width == 480 else { throw Failure("background page changed") }
        editor.run("undo")
        guard retained.page.marks.first?.tool == .arrow, retained.base.width == 480 else {
            throw Failure("resize undo")
        }
        app.route("show")
        guard editor.doc === second else { throw Failure("Open Last after dismissal") }
        app.route("previous")
        guard editor.doc === retained else { throw Failure("previous capture") }
        window.orderOut(nil)
        let background = app.add(bitmap, edit: false)
        guard app.current === background else { throw Failure("hidden history setup") }
        app.restoreAfterCapture(retained)
        guard app.current === retained else { throw Failure("restored editor diverged from history") }
        app.route("next")
        guard editor.doc === second else { throw Failure("Next skipped the neighboring page") }
        app.route("previous")
        guard editor.doc === retained else { throw Failure("Previous skipped the restored page") }
        print("PASS background capture → restore → Next → Previous")

        settings.set(0, forKey: "historyLimit")
        app.settingsChanged()
        guard app.pages.isEmpty else { throw Failure("disabled history") }
        window.orderOut(nil)
        app.restoreAfterCapture(second)
        guard !window.isVisible else { throw Failure("restored a stale page") }
        app.restoreAfterCapture(retained)
        try await wait("return after OCR") { window.isVisible }
        guard editor.doc === retained, retained.page.marks.first?.tool == .arrow, app.pages.isEmpty else {
            throw Failure("lost unsaved image after OCR or re-enabled history")
        }
        print("PASS return from non-editing capture with history off")

        let pinnedRevision = retained.revision
        guard let snapshot = retained.rendered() else { throw Failure("snapshot") }
        editor.canvas.addMark(Mark(tool: .oval, a: .init(x: 24, y: 38), b: .init(x: 72, y: 106)))
        app.openPreview(snapshot, scale: 1, source: "Fixture", original: retained, revision: pinnedRevision)
        guard editor.doc === retained, retained.page.marks.map(\.tool) == [.arrow, .oval], app.pages.isEmpty else {
            throw Failure("pin editing lost changes with history disabled")
        }
        editor.run("undo")
        guard retained.page.marks.map(\.tool) == [.arrow] else { throw Failure("history-off pin undo") }
        print("PASS pin snapshot → edit again → reopen without history → undo")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        editor.clipboard = EditorClipboard(board)
        board.clearContents()
        guard board.setData(try Export.png(bitmap), forType: .png) else { throw Failure("private clipboard") }
        guard
            let black = Raster.render(
                size: size,
                draw: { ctx in
                    ctx.setFillColor(gray: 0, alpha: 1)
                    ctx.fill(bitmap.pixels)
                })
        else { throw Failure("cover") }
        editor.canvas.addMark(Mark(tool: .blur, a: .zero, b: bitmap.pixels.endPoint, asset: retained.add(black)))
        editor.run("wholeCopy")
        guard editor.clipboard.pendingImage != nil else { throw Failure("copy was not in flight") }
        app.route("clipboard")
        let pixel = PixelMap(editor.doc.base).color(at: bitmap.pixels.middle)
        guard editor.doc !== retained, pixel.redComponent < 0.1, pixel.greenComponent < 0.1,
            pixel.blueComponent < 0.1
        else { throw Failure("opened the previous clipboard pixels") }
        try await wait("publication") { editor.clipboard.pendingImage == nil }
        guard window.isVisible else { throw Failure("stale copy completion hid the newly opened editor") }
        print("PASS redaction → Copy Entire Image → immediate Open from Clipboard → safe pixels")
        print("PASS hidden capture → half size → blocked Open Last → Apply → undo → Open Last → Previous")
    }
}
