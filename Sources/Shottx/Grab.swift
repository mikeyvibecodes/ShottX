import AppKit
@preconcurrency import ApplicationServices

@MainActor
enum Grab {
    private enum Command: String {
        case full, area, legacy, window, active, delay, `repeat`, ocr, append, scroll, up, manual
    }

    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private static let defaults = UserDefaults.standard
    static var lastArea: CGRect?
    private static var running = false

    static func run(_ id: String, owner: pid_t?, delay: Int?, progress: @escaping (String) -> Void)
        async throws -> (image: CGImage, scale: CGFloat)?
    {
        guard !Task.isCancelled else { return nil }
        guard let command = Command(rawValue: id) else { throw Failure("Unknown capture command.") }
        guard !running else { throw Failure("Finish or cancel the current capture first.") }
        if command == .repeat, lastArea == nil { throw Failure("Select an area before repeating a capture.") }
        if command == .active, owner == nil { throw Failure("No previous application was found.") }
        running = true
        defer { running = false }

        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            throw Failure(
                "Allow Screen Recording for Shottx in System Settings → Privacy & Security, then try again.")
        }
        let cursor = defaults.bool(forKey: "cursor")
        do {
            try Task.checkCancellation()
            switch command {
            case .full, .delay:
                if command == .delay {
                    try await countdown(seconds: delay ?? defaults.integer(forKey: "delay"), progress: progress)
                }
                // Resolve the display after the countdown, when the pointer may have moved.
                let mouse = NSEvent.mouseLocation
                // AppKit mouse coordinates include a screen's top edge, including the menu bar.
                guard
                    let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
                        ?? NSScreen.main
                else { throw Failure("No display is available.") }
                return (try await CaptureEngine.display(screen, cursor: cursor), screen.backingScaleFactor)

            case .active:
                guard let owner, let target = activeWindow(owner: owner, in: try CaptureEngine.windows()) else {
                    throw Failure("The previous application has no visible window.")
                }
                return try await captureWindow(target, cursor: cursor)

            case .area, .window, .ocr, .append:
                if command == .area && defaults.bool(forKey: "legacyArea") {
                    return try await captureLiveArea(repeating: false, cursor: cursor)
                }
                return try await captureSelection(command, cursor: cursor)

            case .legacy, .repeat:
                return try await captureLiveArea(repeating: command == .repeat, cursor: cursor)

            case .scroll, .up, .manual:
                let down = defaults.bool(forKey: "reverseScroll") ? -1 : 1
                let direction = command == .manual ? 0 : (command == .up ? -down : down)
                return try await scroll(owner: owner, direction: direction)
            }
        } catch is CancellationError {
            return nil
        }
    }

    static func countdown(seconds: Int, progress: (String) -> Void) async throws {
        do {
            defer { progress("") }
            for remaining in stride(from: min(60, max(1, seconds)), through: 1, by: -1) {
                try Task.checkCancellation()
                progress("Capturing in \(remaining)…")
                try await Task.sleep(for: .milliseconds(remaining == 1 ? 900 : 1000))
            }
        }
        // Leave the end of the last second clear of any countdown UI.
        try await Task.sleep(for: .milliseconds(100))
    }

    private static func freeze(cursor: Bool) async throws -> [(NSScreen, CGImage)] {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { throw Failure("No display is available.") }
        var frames: [(NSScreen, CGImage)] = []
        for screen in screens {
            frames.append((screen, try await CaptureEngine.display(screen, cursor: cursor)))
        }
        return frames
    }

    private static func captureSelection(_ command: Command, cursor: Bool) async throws -> (CGImage, CGFloat)? {
        // Bracket the same frozen frames used for both modes. A missing window list
        // must still allow an area capture or a second Space to reach live selection.
        func snapshot() throws -> [CaptureEngine.Window] {
            switch command {
            case .window: return try CaptureEngine.windows()
            case .area: return (try? CaptureEngine.windows()) ?? []
            default: return []
            }
        }
        let windows = try snapshot()
        if command == .window, windows.isEmpty { throw Failure("No visible window is available.") }
        let frames = try await freeze(cursor: command != .window && cursor)
        let frozen = windows.isEmpty ? [] : try snapshot()
        let picker = Selector.Picker(
            mode: command == .window ? .window : .area,
            canCycle: command == .area, windows: windows.map(\.rect))
        guard
            let selection = await Selector.pick(frames: frames, picker: picker, lens: defaults.bool(forKey: "lens"))
        else { return nil }
        try Task.checkCancellation()
        switch selection {
        case .area(let rect):
            let result = try composite(rect, frames: frames.map { ($0.0.frame, $0.1) })
            if command != .ocr { lastArea = rect }
            return result
        case .window(let index):
            let target = windows[index]
            guard selectedWindow(target.rect, in: windows, afterFreeze: frozen) == target else {
                throw Failure("The windows changed while freezing the desktop. Select the window again.")
            }
            return try await captureWindow(target, cursor: cursor, requireFrozenFrame: command == .area)
        case .legacy:
            return try await captureLiveArea(repeating: false, cursor: cursor)
        }
    }

    private static func captureLiveArea(repeating: Bool, cursor: Bool) async throws -> (CGImage, CGFloat)? {
        let selection = repeating ? lastArea : await LegacySelector.pick()
        guard let rect = selection else { return nil }
        // Allow the live selector's panels to leave the window server before sampling.
        if !repeating { try await Task.sleep(for: .milliseconds(70)) }
        let result = try await liveArea(rect, cursor: cursor)
        lastArea = rect
        return result
    }

    private static func liveArea(_ rect: CGRect, cursor: Bool) async throws -> (CGImage, CGFloat) {
        var frames: [(CGRect, CGImage)] = []
        for screen in NSScreen.screens {
            let part = screen.frame.intersection(rect)
            guard !part.isEmpty else { continue }
            let scale = screen.backingScaleFactor
            // Match CaptureEngine's outward pixel rounding at a mixed-scale boundary.
            let pixels = part.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
            let aligned = pixels.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            let image = try await CaptureEngine.display(screen, region: aligned, cursor: cursor)
            if part == rect { return (image, scale) }
            frames.append((aligned, image))
        }
        return try composite(rect, frames: frames)
    }

    /// Frames are in global, bottom-up points. Only participating displays set the output
    /// density. The raster clips each frame and leaves gaps between displays transparent.
    nonisolated static func composite(_ rect: CGRect, frames: [(frame: CGRect, image: CGImage)])
        throws -> (image: CGImage, scale: CGFloat)
    {
        let parts = frames.filter { !$0.frame.intersection(rect).isEmpty }
        guard !rect.isEmpty, !rect.isInfinite,
            let scale = parts.map({ CGFloat($0.image.width) / $0.frame.width }).max()
        else { throw Failure("The area is outside the available displays. Select it again.") }
        let pixels = rect.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        guard
            let image = Raster.render(
                size: pixels.size,
                draw: { context in
                    context.interpolationQuality = .none
                    for (frame, image) in parts {
                        let destination = CGRect(
                            x: frame.minX * scale - pixels.minX,
                            y: pixels.maxY - frame.maxY * scale,
                            width: frame.width * scale, height: frame.height * scale)
                        Raster.draw(image, in: destination, context: context)
                    }
                })
        else { throw Failure("Couldn’t create the image. Select a smaller area.") }
        return (image, scale)
    }

    private static func pick(scrollLimit: Int) async throws -> CGRect? {
        let frames = try await freeze(cursor: false)
        return await Selector.pick(frames: frames, lens: defaults.bool(forKey: "lens"), scrollLimit: scrollLimit)
    }

    nonisolated static func activeWindow(owner: pid_t, in windows: [CaptureEngine.Window]) -> CaptureEngine.Window?
    {
        // Menus, tooltips and floating panels can precede the application's document.
        windows.first { $0.pid == owner && $0.layer == Int(CGWindowLevelForKey(.normalWindow)) }
    }

    nonisolated static func selectedWindow(
        _ rect: CGRect, in windows: [CaptureEngine.Window],
        afterFreeze: [CaptureEngine.Window]
    ) -> CaptureEngine.Window? {
        // Only changes in the overlapping stack through the selected window
        // can invalidate what the user saw while the displays were frozen.
        func stack(_ snapshot: [CaptureEngine.Window]) -> [CaptureEngine.Window] {
            var stack: [CaptureEngine.Window] = []
            for window in snapshot where window.rect.intersects(rect) {
                stack.append(window)
                if window.rect == rect { break }
            }
            return stack
        }
        let original = stack(windows)
        guard let target = original.last, target.rect == rect, original == stack(afterFreeze) else { return nil }
        return target
    }

    private static func captureWindow(
        _ selected: CaptureEngine.Window, cursor: Bool,
        requireFrozenFrame: Bool = false
    ) async throws -> (CGImage, CGFloat) {
        // The desktop may have been frozen for a while before Space. Check the
        // original ID directly so a focus change cannot redirect the capture.
        let changed = Failure("The selected window changed. Select the window again.")
        if requireFrozenFrame, try CaptureEngine.windows(id: selected.id).first != selected { throw changed }
        let shot = try await CaptureEngine.window(selected, shadow: defaults.bool(forKey: "shadow"), cursor: cursor)
        if requireFrozenFrame, shot.rect != selected.rect { throw changed }
        let background = defaults.string(forKey: "windowBackground") ?? "Transparent"
        let frame = captureFrame(shot.image, window: shot.rect, scale: shot.scale)
        let wallpapers = background == "Wallpaper" ? try desktopImages(in: frame) : []
        let result = try matte(
            shot.image, background: background, frame: frame, wallpapers: wallpapers,
            rgb: defaults.integer(forKey: "matteRGB"))
        return (result, shot.scale)
    }

    // The raster can include padding around the window when shadows are enabled.
    nonisolated static func captureFrame(_ image: CGImage, window: CGRect, scale: CGFloat) -> CGRect {
        let width = CGFloat(image.width) / scale, height = CGFloat(image.height) / scale
        return CGRect(x: window.midX - width / 2, y: window.midY - height / 2, width: width, height: height)
    }

    struct Wallpaper {
        let image: CGImage
        let screen: CGRect
        var screenScale: CGFloat = 1
        var scaling: NSImageScaling = .scaleProportionallyUpOrDown
        var allowClipping = false
        var fill: CGColor = .black

        func draw(in context: CGContext, frame: CGRect) {
            // Place the wallpaper on the full display, then clip to this display's
            // share of the window. AppKit points run bottom-up, Raster pixels top-down.
            let scale = CGFloat(context.width) / frame.width
            let display = CGRect(
                x: (screen.minX - frame.minX) * scale, y: (frame.maxY - screen.maxY) * scale,
                width: screen.width * scale, height: screen.height * scale)
            context.saveGState()
            defer { context.restoreGState() }
            context.clip(to: display)
            context.setFillColor(fill)
            context.fill(display)
            if scaling == .scaleAxesIndependently {
                Raster.draw(image, in: display, context: context)
                return
            }
            let w = CGFloat(image.width), h = CGFloat(image.height)
            let x = display.width / w, y = display.height / h
            let factor = scaling == .scaleNone ? scale / screenScale : (allowClipping ? max(x, y) : min(x, y))
            let target = CGRect(
                x: display.midX - w * factor / 2, y: display.midY - h * factor / 2,
                width: w * factor, height: h * factor)
            Raster.draw(image, in: target, context: context)
        }
    }

    private static func desktopImages(in frame: CGRect) throws -> [Wallpaper] {
        let workspace = NSWorkspace.shared
        return try NSScreen.screens.filter { $0.frame.intersects(frame) }.map { screen in
            guard let image = workspace.desktopImageURL(for: screen).flatMap(Raster.read) else {
                throw Failure(
                    "Couldn’t read the desktop wallpaper. Choose a different window background in Settings.")
            }
            let options = workspace.desktopImageOptions(for: screen)
            let scaling = (options?[.imageScaling] as? NSNumber).flatMap { NSImageScaling(rawValue: $0.uintValue) }
            return Wallpaper(
                image: image, screen: screen.frame, screenScale: screen.backingScaleFactor,
                scaling: scaling ?? .scaleProportionallyUpOrDown,
                allowClipping: options?[.allowClipping] as? Bool ?? false,
                fill: (options?[.fillColor] as? NSColor)?.cgColor ?? .black)
        }
    }

    nonisolated static func matte(
        _ image: CGImage, background: String, frame: CGRect,
        wallpapers: [Wallpaper] = [], rgb: Int = 0xFFFFFF
    ) throws -> CGImage {
        guard ["White", "Black", "Wallpaper", "Color"].contains(background) else { return image }
        let fill = background == "Color" ? rgb : (background == "White" ? 0xFFFFFF : 0)
        func channel(_ shift: Int) -> CGFloat { CGFloat((fill >> shift) & 255) / 255 }
        if background == "Wallpaper", wallpapers.isEmpty {
            throw Failure("Couldn’t read the desktop wallpaper. Choose a different window background in Settings.")
        }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard
            let result = Raster.render(
                size: bounds.size,
                draw: { context in
                    context.setFillColor(red: channel(16), green: channel(8), blue: channel(0), alpha: 1)
                    context.fill(bounds)
                    if background == "Wallpaper" {
                        for wallpaper in wallpapers { wallpaper.draw(in: context, frame: frame) }
                    }
                    Raster.draw(image, in: bounds, context: context)
                })
        else { throw Failure("Couldn’t render the window background.") }
        return result
    }

    private static func scroll(owner: pid_t?, direction: Int) async throws -> (CGImage, CGFloat)? {
        if direction != 0, !AXIsProcessTrusted() {
            let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            guard AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary) else {
                throw Failure(
                    "Allow Shottx in System Settings → Privacy & Security → Accessibility, or use Manual Scrolling."
                )
            }
        }
        let limit = defaults.integer(forKey: "scrollLimit")
        guard let rect = try await pick(scrollLimit: limit) else { return nil }
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(rect) }) else {
            throw Failure("Select a scrolling area within one display.")
        }
        try Task.checkCancellation()
        if let owner, owner != ProcessInfo.processInfo.processIdentifier {
            guard let app = NSRunningApplication(processIdentifier: owner) else {
                throw Failure("The previous application is no longer running.")
            }
            if !app.isActive {
                NSApp.yieldActivation(to: app)
                app.activate(from: .current, options: [])
                for _ in 0..<20 where !app.isActive { try await Task.sleep(for: .milliseconds(25)) }
                guard app.isActive else { throw Failure("Bring the scrolling application forward and try again.") }
            }
        }
        let speed = defaults.integer(forKey: "scrollSpeed")
        let image = try await Scrolling.run(region: rect, direction: direction, limit: limit, speed: speed) {
            // A pointer in every viewport would leave repeated cursors in the stitched image.
            try await CaptureEngine.display(screen, region: rect, cursor: false)
        }
        guard let image else { return nil }
        lastArea = rect
        return (image, screen.backingScaleFactor)
    }
}
