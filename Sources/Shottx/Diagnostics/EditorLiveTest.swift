import AppKit

@MainActor
enum EditorLiveTest {
    // The player sits below the navigation bar. All gesture and probe positions
    // stay in the original fixture's top-left pixel coordinates, even after crop.
    private static let player = CGRect(x: 40, y: 112, width: 1040, height: 504)
    private static let sun = CGPoint(x: 370, y: 256)
    private static let playOutline = CGRect(x: 634, y: 454, width: 100, height: 100)
    private static let strokeSample = CGPoint(x: playOutline.minX + 25, y: playOutline.minY + 3)
    private static let paper: UInt32 = 0xf9f8f2
    private static let sunlight: UInt32 = 0xffefbc
    private static let ink: UInt32 = 0xff493e

    private struct Report: Encodable {
        var status = "FAIL"
        var passed = [String]()
        var files = [String]()
        var failed: String?
        var detail: String?

        func json() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(self)
        }
    }

    private struct Failure: LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { description }
        init(_ message: String) { description = message }
    }

    static func run(directory: URL) async throws -> String {
        var report = Report()
        let result = directory.appendingPathComponent("editor-live-test.json")
        var step = "directory"
        func begin(_ next: String) {
            report.passed.append(step)
            step = next
        }
        do {
            guard directory.isFileURL else { throw Failure("Expected a local output directory") }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            begin("fixture")
            guard let fixture = fixture() else { throw Failure("Could not render the audio player") }
            if CommandLine.arguments.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }
            if CommandLine.arguments.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
            let editor = Editor(doc: Document(fixture))
            let window = editor.window, canvas = editor.canvas, doc = editor.doc
            if CommandLine.arguments.contains("--light") { window.appearance = NSAppearance(named: .aqua) }
            if CommandLine.arguments.contains("--dark") { window.appearance = NSAppearance(named: .darkAqua) }
            window.animationBehavior = .none
            defer {
                window.delegate = nil
                window.close()
            }
            doc.onCommit = nil
            canvas.snap = false
            canvas.pointUnits = false
            canvas.color = ink
            canvas.opacity = 1
            canvas.weight = 6
            canvas.styles = [.rect: 1]
            begin("window")
            editor.show()
            try await Task.sleep(for: .milliseconds(450))
            for _ in 0..<80 {
                if ready(editor) { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            guard ready(editor), let content = window.contentView else {
                throw Failure("Editor did not become visible with the canvas focused")
            }
            content.layoutSubtreeIfNeeded()
            editor.run("fit")
            let wide = canvas.bounds.size
            func snapshot(_ name: String, annotated: Bool = false) async throws {
                // Let AppKit present the new state before caching the view tree.
                try await Task.sleep(for: .milliseconds(32))
                let file = "editor-\(name).png"
                try autoreleasepool {
                    try capture(editor, annotated: annotated, to: directory.appendingPathComponent(file))
                }
                report.files.append(file)
            }
            try await snapshot("01-open")

            begin("select")
            try key("v", 9, in: editor)
            try drag(player.origin, player.endPoint, in: editor)
            guard canvas.area == player, doc.revision == 0, doc.page.crop == fixture.pixels else {
                throw Failure("Expected a 1040×504 marquee at (40,112) without a document edit")
            }
            await editor.contrastJob?.value
            try await snapshot("02-selection")
            begin("crop")
            try key("\r", 36, in: editor)
            guard canvas.area == nil, doc.page.crop == player, doc.revision == 1,
                let cropped = doc.rendered(), cropped.pixels.size == player.size
            else {
                throw Failure(
                    "Return failed. Marquee \(String(describing: canvas.area)), crop \(doc.page.crop), revision \(doc.revision)"
                )
            }
            try pixel(cropped, at: relative(sun), expected: sunlight)

            begin("draw")
            let original = playOutline.offsetBy(dx: -26, dy: -20)
            let moved = original.offsetBy(dx: 16, dy: 20)
            func checkBox(_ rect: CGRect) throws {
                guard doc.page.marks.count == 1, let mark = doc.page.marks.first,
                    mark.tool == .rect, mark.rect == rect, doc.page.crop == player
                else {
                    throw Failure(
                        "Expected one rectangle at \(rect), got \(String(describing: doc.page.marks.first?.rect))")
                }
            }
            try key("r", 15, in: editor)
            try drag(original.origin, original.endPoint, in: editor)
            try checkBox(original)

            begin("move")
            try key("v", 9, in: editor)
            let grip = CGPoint(x: original.minX + 25, y: original.minY + 3)
            try drag(grip, grip.shifted(16, 20), in: editor)
            try checkBox(moved)
            begin("nudge")
            try key("\u{f703}", 124, .shift, in: editor)
            try checkBox(playOutline)
            try await snapshot("03-edit", annotated: true)

            // These commands normally come from the application's main menu.
            // Route them to this editor alone, without touching the app menu.
            begin("undo")
            editor.run("undo")
            try checkBox(moved)
            editor.run("undo")
            try checkBox(original)
            editor.run("undo")
            guard doc.page.marks.isEmpty, doc.page.crop == player else {
                throw Failure("Undoing the drawing did not preserve the crop")
            }
            editor.run("undo")
            guard doc.page.crop == fixture.pixels else { throw Failure("Undo did not restore the full image") }
            begin("redo")
            editor.run("redo")
            guard doc.page.crop == player, doc.page.marks.isEmpty else { throw Failure("Redo skipped the crop") }
            for rect in [original, moved, playOutline] {
                editor.run("redo")
                try checkBox(rect)
            }

            begin("arrow")
            let tail = CGPoint(x: 888, y: 572), tip = CGPoint(x: 744, y: 536)
            try key("a", 0, in: editor)
            try drag(tail, tip, in: editor)
            guard doc.page.marks.count == 2, let arrow = doc.page.marks.last,
                arrow.tool == .arrow, arrow.a == tail, arrow.b == tip
            else {
                throw Failure("Expected an arrow pointing to the play button")
            }
            try key("v", 9, in: editor)
            try await snapshot("04-annotated", annotated: true)

            begin("render")
            guard let rendered = doc.rendered(), rendered.pixels.size == player.size else {
                throw Failure("Rendered image did not retain the crop dimensions")
            }
            try pixel(rendered, at: relative(sun), expected: sunlight)
            try pixel(rendered, at: relative(grip), expected: paper)
            try pixel(rendered, at: relative(strokeSample), expected: ink)
            try pixel(rendered, at: relative(arrow.rect.middle), expected: ink)
            begin("png")
            let file = "editor-export.png"
            let destination = directory.appendingPathComponent(file)
            let png = try Export.png(rendered)
            try png.write(to: destination, options: .atomic)
            report.files.append(file)
            guard png.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
                let decoded = Raster.read(destination), decoded.pixels == rendered.pixels,
                try rgba(decoded) == rgba(rendered)
            else {
                throw Failure("PNG round trip changed the format, dimensions or pixel bytes")
            }

            begin("resize")
            let width = max(window.contentMinSize.width, min(760, content.bounds.width - 60))
            window.setContentSize(CGSize(width: width, height: 510))
            for _ in 0..<40 {
                if canvas.bounds.size != wide { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            content.layoutSubtreeIfNeeded()
            editor.run("fit")
            guard canvas.bounds.size != wide, doc.page.crop == player, doc.page.marks.count == 2 else {
                throw Failure("Window resize did not reflow the canvas while preserving both marks")
            }
            try await snapshot("05-compact", annotated: true)

            begin("rotate")
            editor.run("rotate")
            guard let rotated = doc.rendered(), rotated.width == rendered.height, rotated.height == rendered.width
            else {
                throw Failure("Rotation did not swap the crop dimensions")
            }
            let point = relative(sun)
            try pixel(rotated, at: CGPoint(x: player.height - 1 - point.y, y: point.x), expected: sunlight)
            editor.run("rotateBack")
            guard doc.page.crop == player, doc.page.marks.last?.b == tip else {
                throw Failure("Inverse rotation did not restore the crop and arrow")
            }
            begin("merge")
            editor.run("merge")
            guard doc.page.marks.isEmpty, doc.page.crop == rendered.pixels,
                try rgba(doc.base) == rgba(rendered)
            else { throw Failure("Merge changed the annotated image") }
            editor.run("undo")
            guard doc.page.marks.count == 2, doc.page.crop == player else { throw Failure("Undo did not unmerge") }

            begin("rasterize")
            for confirm in [false, true] {
                editor.run("rasterize")
                try await Task.sleep(for: .milliseconds(350))
                guard let sheet = window.attachedSheet, let root = sheet.contentView else {
                    throw Failure("Missing rasterization confirmation")
                }
                func button(in view: NSView, titled title: String) -> NSButton? {
                    if let button = view as? NSButton, button.title == title { return button }
                    for child in view.subviews {
                        if let match = button(in: child, titled: title) { return match }
                    }
                    return nil
                }
                guard let choice = button(in: root, titled: confirm ? "Rasterize" : "Cancel") else {
                    throw Failure("Missing rasterization button")
                }
                choice.performClick(nil)
                try await Task.sleep(for: .milliseconds(350))
                guard window.attachedSheet == nil, doc.page.marks.count == (confirm ? 0 : 2) else {
                    throw Failure("Unexpected rasterization outcome")
                }
            }
            editor.run("undo")
            guard doc.page.marks.isEmpty, doc.assets.count == 1, try rgba(doc.base) == rgba(rendered) else {
                throw Failure("Rasterization changed pixels or retained undo history")
            }
            begin("gesture-switch")
            try key("r", 15, in: editor)
            let first = CGPoint(x: 220, y: 200), last = CGPoint(x: 420, y: 320)
            try drag(first, last, in: editor, beforeRelease: { try key("d", 2, in: editor) })
            guard doc.page.marks.isEmpty, canvas.draft == nil, canvas.tool == .pen else {
                throw Failure("Stale mouse-up committed a discarded rectangle")
            }
            begin("cancel-and-branch")
            try key("r", 15, in: editor)
            try drag(first, last, in: editor)
            try key("v", 9, in: editor)
            let rect = CGRect(between: first, last)
            guard doc.page.marks.count == 1, doc.page.marks.first?.rect == rect else {
                throw Failure("New gesture after tool switch used stale geometry")
            }
            try drag(
                rect.middle, rect.middle.shifted(60, 25), in: editor, flags: .option,
                beforeRelease: { try key("\u{1b}", 53, in: editor) })
            guard doc.page.marks.count == 1, doc.page.marks.first?.rect == rect else {
                throw Failure("Cancelled duplication changed the original")
            }
            editor.run("undo")
            try key("a", 0, in: editor)
            try drag(first, last, in: editor)
            editor.run("redo")
            guard doc.page.marks.map(\.tool) == [.arrow] else {
                throw Failure("Redo resurrected a rectangle after branching")
            }
            begin("report")
            report.status = "PASS"
            let data = try report.json()
            try data.write(to: result, options: .atomic)
            return String(decoding: data, as: UTF8.self)
        } catch {
            report.status = "FAIL"
            report.failed = step
            let ns = error as NSError
            report.detail = (error as? Failure)?.description ?? "\(ns.domain) \(ns.code)"
            let data = try report.json()
            if directory.isFileURL { try? data.write(to: result, options: .atomic) }
            throw Failure(String(decoding: data, as: UTF8.self))
        }
    }

    private static func ready(_ editor: Editor) -> Bool {
        let window = editor.window
        return window.alphaValue == 1
            && (!DisplayPlacement.constrained || DisplayPlacement.isOnRequestedScreen(window))
            && window.isVisible && window.isKeyWindow && window.occlusionState.contains(.visible)
            && window.attachedSheet == nil && editor.canvas.window === window
            && window.firstResponder === editor.canvas && !editor.canvas.visibleRect.isEmpty
    }

    private static func key(
        _ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [],
        in editor: Editor
    ) throws {
        let window = editor.window
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard ready(editor),
                let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text,
                    isARepeat: false, keyCode: code
                )
            else { throw Failure("Could not deliver canvas key \(code)") }
            window.sendEvent(event)
        }
    }

    private static func drag(
        _ start: CGPoint, _ end: CGPoint, in editor: Editor, flags: NSEvent.ModifierFlags = [],
        beforeRelease: (() throws -> Void)? = nil
    ) throws {
        let canvas = editor.canvas, window = editor.window
        let path: [(NSEvent.EventType, CGPoint)] = [
            (.leftMouseDown, start), (.leftMouseDragged, CGRect(between: start, end).middle),
            (.leftMouseDragged, end), (.leftMouseUp, end),
        ]
        for (index, item) in path.enumerated() {
            let (type, point) = item
            if type == .leftMouseUp { try beforeRelease?() }
            let location = canvas.convert(canvas.screen(point), to: nil)
            guard ready(editor), let root = window.contentView, let parent = root.superview,
                root.hitTest(parent.convert(location, from: nil)) === canvas,
                let event = NSEvent.mouseEvent(
                    with: type, location: location, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: index + 1,
                    clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
                )
            else { throw Failure("Canvas could not receive drag event \(index) at \(point)") }
            window.sendEvent(event)
        }
    }

    private static func relative(_ point: CGPoint) -> CGPoint {
        point.shifted(-player.minX, -player.minY)
    }

    private static func capture(_ editor: Editor, annotated: Bool, to url: URL) throws {
        let canvas = editor.canvas
        guard ready(editor), let view = editor.window.contentView?.superview else {
            throw Failure("Editor lost focus. " + DisplayPlacement.describe(editor.window))
        }
        view.layoutSubtreeIfNeeded()
        editor.window.displayIfNeeded()
        let bounds = view.bounds
        let imageFrame = CGRect(between: canvas.screen(canvas.crop.origin), canvas.screen(canvas.crop.endPoint))
        guard canvas.visibleRect.contains(imageFrame),
            let bitmap = view.bitmapImageRepForCachingDisplay(in: bounds)
        else {
            throw Failure("Fitted canvas is clipped or cannot be cached")
        }
        view.cacheDisplay(in: bounds, to: bitmap)
        // Include the native title bar. The content view alone omits the window buttons.
        let header = view.convert(editor.top.bounds, from: editor.top)
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = editor.window.standardWindowButton(type) else {
                throw Failure("Missing window button")
            }
            let center = view.convert(button.bounds.middle, from: button)
            guard abs(header.midY - center.y) <= 1, view.hitTest(center) === button else {
                throw Failure("Window control is displaced or obstructed")
            }
        }
        guard let cache = bitmap.cgImage,
            let image = Raster.render(
                size: cache.pixels.size,
                draw: { ctx in
                    editor.window.effectiveAppearance.performAsCurrentDrawingAppearance {
                        ctx.setFillColor(editor.window.backgroundColor.cgColor)
                    }
                    ctx.fill(cache.pixels)
                    Raster.draw(cache, in: cache.pixels, context: ctx)
                })
        else { throw Failure("Could not read the editor view cache") }
        try Export.png(image).write(to: url, options: .atomic)
        // Test the actual composited view as well as the exported document.
        func probe(_ point: CGPoint, _ color: UInt32) throws {
            let p = canvas.convert(canvas.screen(point), to: view)
            let y = view.isFlipped ? p.y - bounds.minY : bounds.maxY - p.y
            let pixelPoint = CGPoint(
                x: (p.x - bounds.minX) * CGFloat(image.width) / bounds.width,
                y: y * CGFloat(image.height) / bounds.height)
            try pixel(image, at: pixelPoint, expected: color, tolerance: 0.08)
        }
        try probe(sun, sunlight)
        try probe(CGPoint(x: 104, y: 560), 0x123947)
        if annotated { try probe(strokeSample, ink) }
    }

    private static func pixel(
        _ image: CGImage, at p: CGPoint, expected: UInt32,
        tolerance: CGFloat = 0.005
    ) throws {
        let rect = CGRect(x: floor(p.x), y: floor(p.y), width: 1, height: 1)
        guard image.pixels.contains(rect), let patch = image.cropping(to: rect) else {
            throw Failure("Pixel outside image at \(p)")
        }
        let actual = PixelMap(patch).color(at: .zero), target = color(expected)
        guard actual.alphaComponent > 0.99,
            abs(actual.redComponent - target.redComponent) <= tolerance,
            abs(actual.greenComponent - target.greenComponent) <= tolerance,
            abs(actual.blueComponent - target.blueComponent) <= tolerance
        else {
            throw Failure(
                "Pixel \(p) expected \(PixelMap.format(target, as: "HEX")), got \(PixelMap.format(actual, as: "HEX"))"
            )
        }
    }

    // Normalize differing ImageIO and bitmap byte orders before lossless comparison.
    private static func rgba(_ image: CGImage) throws -> Data {
        var bytes = Data(count: 4 * image.width * image.height)
        try bytes.withUnsafeMutableBytes { buffer in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                let context = CGContext(
                    data: buffer.baseAddress, width: image.width, height: image.height,
                    bitsPerComponent: 8, bytesPerRow: 4 * image.width, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else {
                throw Failure("Could not allocate RGBA comparison buffer")
            }
            context.draw(image, in: image.pixels)
        }
        return bytes
    }

    // MARK: - Soundings, a self-contained field recording player

    private nonisolated static func color(_ rgb: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    private static func fixture() -> CGImage? {
        let sky = [color(0x889ee1), color(0xffb499), color(0xffda9f)].map(\.cgColor)
        guard
            let sunset = CGGradient(
                colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                colors: sky as CFArray, locations: nil)
        else { return nil }
        return Raster.render(size: CGSize(width: 1120, height: 660)) { ctx in
            let dark: UInt32 = 0x123947, teal: UInt32 = 0x08776f, muted: UInt32 = 0x51696b
            func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ fill: UInt32, _ r: CGFloat = 0) {
                color(fill).setFill()
                NSBezierPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), xRadius: r, yRadius: r).fill()
            }
            func label(
                _ value: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat,
                _ weight: NSFont.Weight, _ fill: UInt32, tracking: CGFloat = 0
            ) {
                (value as NSString).draw(
                    at: CGPoint(x: x, y: y),
                    withAttributes: [
                        .font: NSFont.systemFont(ofSize: size, weight: weight),
                        .foregroundColor: color(fill), .kern: tracking,
                    ])
            }
            func polygon(_ fill: UInt32, _ vertices: [(CGFloat, CGFloat)]) {
                ctx.setFillColor(color(fill).cgColor)
                ctx.addLines(between: vertices.map { CGPoint(x: $0.0, y: $0.1) })
                ctx.fillPath()
            }
            box(0, 0, 1120, 660, paper)
            for (i, h) in [12, 24, 34, 20, 28, 12].enumerated() {
                box(72 + CGFloat(i) * 6, 53 - CGFloat(h) / 2, 4, CGFloat(h), teal, 2)
            }
            label("Soundings", 117, 36, 26, .bold, dark, tracking: -0.8)
            label("Listen", 782, 42, 17, .semibold, teal)
            label("Collection", 875, 42, 17, .medium, muted)
            label("About", 999, 42, 17, .medium, muted)
            box(72, 95, 976, 1, 0xd9dfda)
            box(782, 93, 49, 3, teal, 1.5)

            // A coastal print with layered headlands, a low sun and its reflection.
            ctx.saveGState()
            NSBezierPath(
                roundedRect: CGRect(x: 72, y: 144, width: 440, height: 440),
                xRadius: 18, yRadius: 18
            ).addClip()
            ctx.drawLinearGradient(
                sunset, start: CGPoint(x: 260, y: 144), end: CGPoint(x: 260, y: 369),
                options: .drawsAfterEndLocation)
            box(sun.x - 47, sun.y - 47, 94, 94, sunlight, 47)
            polygon(
                0x9386a5,
                [
                    (72, 254), (143, 278), (183, 274), (258, 309), (298, 316),
                    (355, 350), (405, 339), (481, 308), (512, 309), (512, 372), (72, 372),
                ])
            polygon(
                0x576d94,
                [
                    (72, 263), (167, 297), (200, 322), (216, 327), (260, 329),
                    (328, 366), (420, 360), (463, 340), (512, 337), (512, 384), (72, 384),
                ])
            box(72, 367, 440, 217, 0x64b9ba)
            for i in 0..<19 {
                let width = CGFloat(16 + (i * 47) % 84)
                let center = sun.x + CGFloat((i * 17) % 29) - 14
                box(
                    center - width / 2, 368 + CGFloat(i * i) * 0.48, width, 2 + CGFloat(i % 3),
                    i.isMultiple(of: 3) ? sunlight : 0xffbd91, 1)
            }
            polygon(
                0x2d6276,
                [
                    (72, 300), (119, 333), (173, 348), (201, 374), (250, 390),
                    (285, 415), (72, 415),
                ])
            polygon(0x225363, [(512, 389), (459, 403), (441, 433), (388, 457), (512, 457)])
            polygon(
                dark,
                [
                    (72, 368), (123, 406), (162, 414), (203, 455), (252, 467), (283, 498),
                    (368, 521), (425, 561), (515, 575), (515, 585), (72, 585),
                ])
            for x: CGFloat in [176, 197, 231] {
                let y = 216 + (x - 176).truncatingRemainder(dividingBy: 33)
                polygon(dark, [(x - 11, y), (x, y + 4), (x + 10, y - 3), (x, y + 8)])
            }
            ctx.restoreGState()

            label("FIELD RECORDING    /    07", 570, 171, 13, .bold, teal, tracking: 1.8)
            label("Pacific Drift", 566, 201, 61, .bold, dark, tracking: -2)
            label("Haystack Rock   ·   Oregon Coast", 569, 282, 21, .regular, muted)
            for i in 0..<80 {
                let t = CGFloat(i)
                let height = 7 + abs(sin(t * 0.21) * cos(t * 0.071)) * 49 + CGFloat((i * 17) % 19)
                box(570 + t * 6, 368 - height / 2, 4, height, i < 32 ? teal : 0xbbcdca, 2)
            }
            label("03:18", 570, 410, 14, .semibold, teal)
            label("08:15", 1010, 410, 14, .medium, muted)
            box(646, 466, 76, 76, teal, 38)
            polygon(paper, [(676, 489), (699, 504), (676, 519)])
            for d: CGFloat in [-1, 1] {
                let x = 684 + 89 * d
                polygon(dark, [(x - 8 * d, 494), (x + 6 * d, 504), (x - 8 * d, 514)])
                box(x + 8 * d - 1.5, 494, 3, 20, dark, 1.5)
            }
            polygon(muted, [(892, 500), (898, 500), (906, 493), (906, 515), (898, 508), (892, 508)])
            box(921, 502, 125, 4, 0xbbcdca, 2)
            box(921, 502, 83, 4, muted, 2)
            box(998, 498, 12, 12, dark, 6)
        }
    }
}
