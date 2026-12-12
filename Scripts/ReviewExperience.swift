// Scripts/review-native.sh experience --skip-build
// Review a design proof, remove its private reference and hand off just the selection.
import AppKit
import ImageIO

@testable import Shottx

@main @MainActor
struct ReviewExperience {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ detail: String) { errorDescription = detail }
    }

    static func main() {
        let app = NSApplication.shared
        guard Bundle.main.bundleIdentifier == nil, DisplayPlacement.constrained,
            CommandLine.arguments.contains("--ui-test"), DisplayPlacement.requestedScreen != nil
        else {
            print("SKIP Experience requires an unbundled --ui-test run on the requested display")
            exit(2)
        }
        app.setActivationPolicy(.regular)
        Task {
            do {
                try await review()
                print("PASS experience")
                fflush(stdout)
                app.terminate(nil)
            } catch {
                print("FAIL", error.localizedDescription)
                fflush(stdout)
                exit(1)
            }
        }
        app.run()
    }

    private static func visible(_ window: NSWindow) -> Bool {
        window.isVisible && window.alphaValue == 1 && DisplayPlacement.isOnRequestedScreen(window)
    }

    private static func wait(_ stage: String, until ready: () -> Bool) async throws {
        for _ in 0..<120 {
            guard DisplayPlacement.requestedScreen != nil else { throw Failure("Lost laptop display") }
            if ready() { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        let windows = NSApp.windows.filter(\.isVisible).map { DisplayPlacement.describe($0) }
        throw Failure("\(stage) timed out, visible windows \(windows)")
    }

    private static func key(_ window: NSWindow, _ text: String, _ code: UInt16, repeated: Bool = false) throws {
        guard visible(window), window.isKeyWindow, window.attachedSheet == nil,
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: repeated, keyCode: code)
        else { throw Failure("Cannot deliver key \(code) to " + DisplayPlacement.describe(window)) }
        window.sendEvent(event)
    }

    private static func mouse(_ editor: Editor, _ type: NSEvent.EventType, _ point: CGPoint) throws {
        let canvas = editor.canvas, window = editor.window
        let location = canvas.convert(canvas.screen(point), to: nil)
        guard visible(window), window.isKeyWindow, window.attachedSheet == nil,
            let root = window.contentView, let parent = root.superview,
            let hit = root.hitTest(parent.convert(location, from: nil)),
            hit === canvas || (type == .leftMouseUp && hit.isDescendant(of: canvas)),
            let event = NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                pressure: type == .leftMouseUp ? 0 : 1)
        else { throw Failure("Canvas blocked for \(type) at \(point), " + DisplayPlacement.describe(window)) }
        window.sendEvent(event)
    }

    private static func control(_ editor: Editor, _ id: String) throws -> NSButton {
        let window = editor.window
        let buttons = editor.quick + editor.tools + editor.selectionButtons + [editor.more]
        guard visible(window), window.isKeyWindow, window.attachedSheet == nil,
            let root = window.contentView, let parent = root.superview,
            let button = buttons.first(where: { $0.identifier?.rawValue == id }),
            !button.isHiddenOrHasHiddenAncestor, button.isEnabled,
            root.hitTest(parent.convert(button.bounds.middle, from: button)) === button
        else { throw Failure("Unreachable control " + id) }
        return button
    }

    private static let reference = CGRect(x: 802, y: 30, width: 256, height: 56)
    private static let erase = CGRect(x: 772, y: 10, width: 320, height: 96)
    private static let handoff = CGRect(x: 74, y: 8, width: 1024, height: 592)

    private static func proof() throws -> CGImage {
        let bounds = CGRect(x: 0, y: 0, width: 1160, height: 720)
        guard
            let image = Raster.render(
                size: bounds.size,
                draw: { context in
                    context.setFillColor(CGColor(gray: 1, alpha: 1))
                    context.fill(bounds)
                    context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 1, alpha: 1))
                    context.fill(reference)
                    context.setFillColor(CGColor(srgbRed: 0, green: 0.4, blue: 0.6, alpha: 1))
                    context.fill(CGRect(x: 164, y: 254, width: 280, height: 132))
                    context.fill(CGRect(x: 630, y: 420, width: 420, height: 120))
                    for (text, x, y) in [
                        ("Packaging proof", 100, 36), ("Private ID", 620, 36),
                        ("Source", 164, 160), ("Approved ink", 720, 304), ("Internal notes", 100, 640),
                    ] {
                        (text as NSString).draw(
                            at: CGPoint(x: x, y: y),
                            withAttributes: [
                                .font: NSFont.systemFont(ofSize: 28, weight: .semibold),
                                .foregroundColor: NSColor.black,
                            ])
                    }
                })
        else { throw Failure("Synthetic proof") }
        return try png(image)
    }

    private static func png(_ image: CGImage) throws -> CGImage {
        let data = try Export.png(image)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil), decoded.pixels == image.pixels
        else { throw Failure("PNG round trip changed dimensions") }
        return decoded
    }

    private enum ReferenceState { case original, pending, erased }

    // Inspect every pixel of the synthetic private ID independently of Canvas and PixelMap.
    private static func checkReference(_ image: CGImage, in region: CGRect, expected: ReferenceState) throws {
        let box = reference.offsetBy(dx: -region.minX, dy: -region.minY)
        guard image.pixels.size == region.size, let patch = image.cropping(to: box),
            patch.pixels.size == reference.size, let space = CGColorSpace(name: CGColorSpace.sRGB),
            let ctx = CGContext(
                data: nil, width: patch.width, height: patch.height, bitsPerComponent: 8,
                bytesPerRow: 4 * patch.width, space: space,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
            let bytes = ctx.data?.assumingMemoryBound(to: UInt8.self)
        else { throw Failure("Expected \(region.size) output for \(expected), got \(image.pixels.size)") }
        defer { withExtendedLifetime(ctx) {} }
        ctx.draw(patch, in: patch.pixels)
        for i in stride(from: 0, to: ctx.bytesPerRow * ctx.height, by: 4) {
            let rgb = (bytes[i], bytes[i + 1], bytes[i + 2])
            let valid: Bool
            switch expected {
            case .original: valid = rgb == (255, 0, 255)
            case .pending: valid = max(rgb.0, rgb.1, rgb.2) < 64
            case .erased: valid = rgb == (255, 255, 255)
            }
            guard valid, bytes[i + 3] == 255 else {
                throw Failure("\(expected) ID pixel \(i / 4) was \(rgb), alpha \(bytes[i + 3])")
            }
        }
    }

    // Cache just this process's flipped view, never the screen. Compare successive previews
    // to the input path, independently of the in-progress mark's representation.
    private static func checkPreview(_ canvas: Canvas, edge: CGFloat, cleared: CGFloat) throws {
        canvas.displayIfNeeded()
        guard let rep = canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds) else {
            throw Failure("No canvas backing store")
        }
        canvas.cacheDisplay(in: canvas.bounds, to: rep)
        guard let image = rep.cgImage else { throw Failure("Empty canvas cache") }
        let pixels = PixelMap(image)
        func sample(_ x: CGFloat) -> NSColor {
            let p = canvas.screen(CGPoint(x: x, y: 304))
            return pixels.color(
                at: CGPoint(
                    x: p.x * CGFloat(image.width) / canvas.bounds.width,
                    y: p.y * CGFloat(image.height) / canvas.bounds.height))
        }
        let stroke = sample(edge), paper = sample(cleared)
        guard stroke.redComponent > 0.85, stroke.greenComponent < 0.5,
            paper.redComponent > 0.9, paper.greenComponent > 0.9, paper.blueComponent > 0.9
        else { throw Failure("Preview at x=\(edge) was \(stroke), paper at x=\(cleared) was \(paper)") }
    }

    private static func openProof(_ app: Application) async throws -> Document {
        var routes = [String]()
        app.palette.show(
            labels: [:], hasRecent: false, action: { routes.append($0) }, drop: { _ in routes.append("drop") })
        defer { app.palette.hide() }
        try await wait("palette focus") { NSApp.keyWindow.map(visible) == true }
        guard let panel = NSApp.keyWindow else { throw Failure("Palette disappeared") }
        // Backwards from Area, skip unavailable Open Last and reach Open Image.
        for _ in 0..<3 { try key(panel, "\u{f700}", 126) }
        try key(panel, "\r", 36, repeated: true)
        guard routes.isEmpty, panel.isVisible else { throw Failure("Held Return triggered \(routes)") }
        try key(panel, "\r", 36)
        guard routes == ["file"], !panel.isVisible else { throw Failure("Open Image routed to \(routes)") }
        print("PASS palette skips unavailable recent image and ignores a held Return")
        // Substitute an in-memory PNG for the file picker.
        return app.add(try proof(), scale: 2, source: "Packaging")
    }

    private static func annotate(_ editor: Editor) async throws {
        let canvas = editor.canvas, window = editor.window, doc = editor.doc
        let route = editor.output
        defer { editor.output = route }
        var outputs = [CGImage](), finishSave: (() -> Void)?, notices = [String]()
        editor.notify = { notices.append($0) }
        editor.output = { id, image, _, _, finish in
            if id == "save" { finishSave = finish }
            outputs.append(image)
        }
        try key(window, "r", 15)
        let more = try control(editor, "more")
        let checked = editor.moreMenu().items.filter { $0.state == .on }
        guard checked.count == 1, checked.first?.representedObject as? String == "tool.rect",
            more.layer?.backgroundColor != nil, more.toolTip?.contains("Rectangle") == true
        else { throw Failure("Compact toolbar lost the active rectangle") }

        let frame = CGRect(x: 128, y: 220, width: 352, height: 200)
        try mouse(editor, .leftMouseDown, frame.endPoint)
        try mouse(editor, .leftMouseDragged, CGPoint(x: 84, y: 190))
        try checkPreview(canvas, edge: 86, cleared: 130)
        editor.run("pin")
        guard outputs.isEmpty, !notices.isEmpty, !doc.canUndo, canvas.isDragging else {
            throw Failure("Pin during a drag escaped, failed silently or interrupted the gesture")
        }
        // Let AppKit present both in-progress frames before releasing at a third point.
        try await Task.sleep(for: .milliseconds(150))
        try mouse(editor, .leftMouseDragged, CGPoint(x: 204, y: 274))
        try checkPreview(canvas, edge: 206, cleared: 86)
        try await Task.sleep(for: .milliseconds(150))
        guard doc.page.marks.isEmpty else { throw Failure("Reverse drag committed before release") }
        try mouse(editor, .leftMouseUp, frame.origin)
        guard doc.page.marks.map(\.rect) == [frame], !canvas.isDragging else {
            throw Failure("Final mouse location did not win over the last drag")
        }
        window.setContentSize(NSSize(width: 862, height: 470))
        try await wait("expanded toolbar") {
            visible(window) && window.isKeyWindow && editor.top.frame.width == 862
        }
        guard try control(editor, "tool.rect").layer?.backgroundColor != nil, more.layer?.backgroundColor == nil,
            canvas.selection?.rect == frame
        else { throw Failure("Resize lost active tool or selection") }
        print("PASS compact More → reversing live preview → blocked Pin → release → wider toolbar")

        try control(editor, "tool.arrow").performClick(nil)
        try mouse(editor, .leftMouseDown, CGPoint(x: 328, y: 320))
        try mouse(editor, .leftMouseDragged, CGPoint(x: 560, y: 308))
        try mouse(editor, .leftMouseUp, CGPoint(x: 700, y: 320))
        try control(editor, "save").performClick(nil)
        guard outputs.count == 1, let finishSave, doc.page.marks.map(\.tool) == [.rect, .arrow],
            doc.page.marks.first?.rect == frame
        else { throw Failure("Arrow displaced the frame or Save misrouted") }
        let saved = try png(outputs[0])
        try checkReference(saved, in: doc.base.pixels, expected: .original)
        let pixels = PixelMap(saved)
        for p in [CGPoint(x: 130, y: 304), CGPoint(x: 534, y: 320)] {
            guard PixelMap.format(pixels.color(at: p), as: "HEX") == "#FF493E" else {
                throw Failure("Missing frame or arrow in saved PNG at \(p)")
            }
        }

        try key(window, "t", 17)
        let point = CGPoint(x: 676, y: 454)
        try mouse(editor, .leftMouseDown, point)
        try mouse(editor, .leftMouseUp, point)
        guard let input = window.firstResponder as? NSTextView, input.isDescendant(of: canvas),
            editor.sampleCaption.stringValue == "Tab to insert"
        else { throw Failure("Inline text focus") }
        input.insertText("Ink ", replacementRange: input.selectedRange())
        guard window.firstResponder === input else { throw Failure("Draft lost focus before Tab") }
        try key(window, "\t", 48)
        finishSave()
        guard visible(window), window.firstResponder === input, input.string == "Ink #006699",
            doc.page.marks.count == 2
        else { throw Failure("Delayed Save hid the editor or disrupted the draft") }
        try key(window, "\r", 36)
        guard canvas.selection?.text == "Ink #006699", editor.sampleCaption.stringValue == "Tab to copy",
            window.firstResponder === canvas
        else { throw Failure("Draft or color hint lost on Return") }
        print("PASS arrow through frame → local PNG → Tab in draft → old Save completes → Return")
    }

    private static func output(_ editor: Editor) throws -> CGImage {
        guard let image = editor.imageForDrag() else { throw Failure("Image unavailable after release") }
        return try png(image)
    }

    private static func redact(_ editor: Editor) async throws {
        let canvas = editor.canvas, window = editor.window, doc = editor.doc
        try key(window, "v", 9)
        try mouse(editor, .leftMouseDown, erase.endPoint)
        try mouse(editor, .leftMouseDragged, erase.middle)
        try mouse(editor, .leftMouseUp, erase.origin)
        try key(window, "p", 35)
        let box = CGRect(between: canvas.screen(erase.origin), canvas.screen(erase.endPoint))
        let panel = canvas.convert(editor.footer.bounds, from: editor.footer)
        guard canvas.area == erase, editor.sizeButton.title == "160×48pt",
            !panel.intersects(box), panel.minY > box.maxY
        else {
            throw Failure("Top selection \(box) obscured by \(panel) or wrong units \(editor.sizeButton.title)")
        }
        let button = try control(editor, "erase")
        // Synchronous dispatch keeps the first output in the same main-actor turn as Erase.
        guard button.sendAction(button.action, to: button.target), canvas.selection?.tool == .blur,
            let token = canvas.selection?.asset, canvas.area == nil
        else { throw Failure("Erase did not install an immediate cover") }
        try checkReference(output(editor), in: doc.base.pixels, expected: .pending)
        try await wait("erase completion") { doc.assets[token] == nil && canvas.selection?.asset != nil }
        try checkReference(output(editor), in: doc.base.pixels, expected: .erased)
        print("PASS top-edge selection → unobstructed Erase → opaque pending and resolved PNGs")
    }

    private static func pinSelection(_ app: Application, _ editor: Editor) async throws {
        let canvas = editor.canvas, window = editor.window, original = editor.doc
        try key(window, "v", 9)
        try mouse(editor, .leftMouseDown, handoff.origin)
        try mouse(editor, .leftMouseDragged, handoff.middle)
        try mouse(editor, .leftMouseUp, handoff.endPoint)
        guard canvas.area == handoff, editor.sizeButton.title == "512×296pt" else {
            throw Failure("Selection size \(editor.sizeButton.title) disagrees with the 2× proof")
        }
        let selection = try output(editor)
        try checkReference(selection, in: handoff, expected: .erased)
        // Before comparing whole images, rule out a blank export or a missing label.
        let pixels = PixelMap(selection)
        let label = CGRect(x: 676 - handoff.minX, y: 454 - handoff.minY, width: 160, height: 38)
        guard pixels.average(label).redComponent > 0.03,
            PixelMap.format(pixels.color(at: CGPoint(x: 534 - handoff.minX, y: 320 - handoff.minY)), as: "HEX")
                == "#FF493E"
        else { throw Failure("Selection lost the color label or arrow") }
        try control(editor, "pin").performClick(nil)
        func pin() -> FloatingPanel? {
            NSApp.windows.compactMap { $0 as? FloatingPanel }.first { !$0.thumbnail && visible($0) }
        }
        try await wait("selection pin") { pin() != nil }
        guard let panel = pin(), panel.frame.size == NSSize(width: 512, height: 296) else {
            throw Failure("Selection pin lost its point size")
        }
        editor.run("undo")
        try checkReference(output(editor), in: original.base.pixels, expected: .original)
        guard original.canRedo, original.page.marks.map(\.tool) == [.rect, .arrow, .text] else {
            throw Failure("Undo removed unrelated annotations")
        }
        panel.makeKeyAndOrderFront(nil)
        try await wait("pin focus") { panel.isKeyWindow }
        try key(panel, " ", 49)
        guard panel.collapsed else { throw Failure("Selection pin did not collapse") }
        try key(panel, "\r", 36)
        try await wait("edit collapsed pin") { window.isKeyWindow && visible(window) && editor.doc !== original }
        panel.close()
        let reopened = editor.doc
        guard app.pages.count == 2, app.current === reopened, reopened.page.scale == 2,
            reopened.page.marks.isEmpty, !reopened.canUndo, reopened.assets.count == 1
        else { throw Failure("Pin reopened the editable source or imported hidden layers") }
        editor.run("uncrop")
        let recovered = try output(editor)
        try checkReference(recovered, in: handoff, expected: .erased)
        guard let before = selection.dataProvider?.data, let after = recovered.dataProvider?.data,
            CFEqual(before, after)
        else { throw Failure("Reopened selection pixels changed after source Undo and Uncrop") }
        print("PASS selection Pin → Undo in source → collapse → Return → Uncrop retained only safe pixels")

        app.route("previous")
        try await wait("editable source") { window.isKeyWindow && visible(window) && editor.doc === original }
        editor.run("redo")
        try checkReference(output(editor), in: original.base.pixels, expected: .erased)
        guard original.page.marks.map(\.tool) == [.rect, .arrow, .text, .blur],
            original.page.marks[2].text == "Ink #006699"
        else { throw Failure("Source Redo lost edits") }
        app.route("next")
        try await wait("selection history") { window.isKeyWindow && visible(window) && editor.doc === reopened }
        try checkReference(output(editor), in: handoff, expected: .erased)
        print("PASS Previous → Redo on editable source → Next preserves separate sanitized selection")
    }

    private static func review() async throws {
        // The coordinator is never installed as an app delegate. No hotkeys or disk history.
        guard let settings = UserDefaults(suiteName: "ReviewExperience-" + UUID().uuidString) else {
            throw Failure("Private history settings")
        }
        settings.removeVolatileDomain(forName: UserDefaults.argumentDomain)
        settings.setVolatileDomain(["historyLimit": 2, "saveHistory": false], forName: UserDefaults.argumentDomain)
        let app = Application(historySettings: settings)
        guard app.limit == 2, app.diskLimit == 0 else { throw Failure("History isolation") }
        let original = try await openProof(app)
        guard let editor = app.editor, editor.doc === original else { throw Failure("First document") }
        let window = editor.window
        // Only the selection pin needs the coordinator's real output route.
        let output = editor.output
        editor.output = { id, image, scale, source, done in
            if id == "pin", image.pixels.size == handoff.size { output(id, image, scale, source, done) }
        }
        editor.appAction = { _ in }
        defer {
            editor.contrastJob?.cancel()
            Floating.closeAll()
            window.delegate = nil
            window.close()
        }
        window.animationBehavior = .none
        window.setContentSize(NSSize(width: 734, height: 470))
        DisplayPlacement.center(window, force: true)
        try await wait("compact editor") {
            visible(window) && window.isKeyWindow && window.firstResponder === editor.canvas
                && editor.top.frame.width == 734
        }
        editor.run("fit")
        try await annotate(editor)
        try await redact(editor)
        try await pinSelection(app, editor)
    }
}
