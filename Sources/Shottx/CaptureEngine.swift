import AppKit
import ScreenCaptureKit

@MainActor
enum CaptureEngine {
    private enum CaptureError: LocalizedError {
        case displayUnavailable, invalidRegion, windowListUnavailable, windowUnavailable

        var errorDescription: String? {
            switch self {
            case .displayUnavailable: return "The display changed or is no longer available. Select it again."
            case .invalidRegion: return "Select a nonempty area on the display."
            case .windowListUnavailable: return "Couldn’t read the list of visible windows."
            case .windowUnavailable: return "The selected window is no longer available. Select it again."
            }
        }
    }

    @MainActor
    private struct Display: Equatable {
        let id: CGDirectDisplayID
        let frame: CGRect
        let scale: CGFloat

        init?(_ screen: NSScreen) {
            let key = NSDeviceDescriptionKey("NSScreenNumber")
            guard let number = screen.deviceDescription[key] as? NSNumber else { return nil }
            id = number.uint32Value
            frame = screen.frame
            scale = screen.backingScaleFactor
        }

        var isCurrent: Bool {
            NSScreen.screens.contains { Display($0) == self }
        }
    }

    // A scrolling capture reuses one display filter. Never cache images or window lists.
    private static var cachedDisplay: (display: Display, filter: SCContentFilter, lastUse: ContinuousClock.Instant)?

    private static func filter(for display: Display) async throws -> SCContentFilter {
        if let cached = cachedDisplay, cached.display == display,
            cached.lastUse.duration(to: .now) < .seconds(5)
        {
            cachedDisplay?.lastUse = .now
            return cached.filter
        }

        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        guard display.isCurrent, let source = content.displays.first(where: { $0.displayID == display.id }) else {
            throw CaptureError.displayUnavailable
        }
        let filter = SCContentFilter(display: source, excludingWindows: [])
        cachedDisplay = (display, filter, .now)
        return filter
    }

    private static func configuration(pixels: CGSize, cursor: Bool) throws -> SCStreamConfiguration {
        guard let width = Int(exactly: pixels.width.rounded(.up)), width > 0,
            let height = Int(exactly: pixels.height.rounded(.up)), height > 0
        else {
            throw CaptureError.invalidRegion
        }
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.captureResolution = .best
        config.showsCursor = cursor
        return config
    }

    /// The region is in global AppKit points and is clipped to the requested screen.
    static func display(_ screen: NSScreen, region: CGRect? = nil, cursor: Bool = false) async throws -> CGImage {
        try Task.checkCancellation()
        guard let display = Display(screen), display.isCurrent else { throw CaptureError.displayUnavailable }
        let frame = display.frame
        let area = region?.standardized ?? frame
        guard area.minX.isFinite, area.minY.isFinite, area.maxX.isFinite, area.maxY.isFinite,
            !area.isInfinite
        else { throw CaptureError.invalidRegion }
        let clipped = area.intersection(frame)
        guard !clipped.isEmpty else { throw CaptureError.invalidRegion }

        // ScreenCaptureKit crops in display-local, top-left points. Align the edges in
        // backing pixels first so fractional selections don't resample the image.
        let scale = display.scale
        let pixels = CGRect(
            x: (clipped.minX - frame.minX) * scale,
            y: (frame.maxY - clipped.maxY) * scale,
            width: clipped.width * scale, height: clipped.height * scale
        ).integral
        let config = try configuration(pixels: pixels.size, cursor: cursor)
        if region != nil {
            config.sourceRect = CGRect(
                x: pixels.minX / scale, y: pixels.minY / scale,
                width: pixels.width / scale, height: pixels.height / scale)
        }

        let filter = try await filter(for: display)
        do {
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            try Task.checkCancellation()
            guard display.isCurrent else { throw CaptureError.displayUnavailable }
            return image
        } catch {
            if cachedDisplay?.filter === filter { cachedDisplay = nil }
            throw error
        }
    }

    struct Window: Equatable {
        let id: CGWindowID
        let pid: pid_t
        let rect: CGRect
        let layer: Int

        func matches(id: CGWindowID, owner: pid_t?) -> Bool {
            self.id == id && pid == owner
        }

        func resolved(in windows: [Window]) throws -> Window {
            guard let current = windows.first(where: { matches(id: $0.id, owner: $0.pid) }) else {
                throw CaptureError.windowUnavailable
            }
            return current
        }
    }

    // Snapshot the window server's front-to-back order before any asynchronous
    // ScreenCaptureKit lookup can let another window become frontmost.
    static func windows(includingSelf: Bool = false, id: CGWindowID? = nil) throws -> [Window] {
        try Task.checkCancellation()
        let options: CGWindowListOption = id == nil ? .optionOnScreenOnly : .optionIncludingWindow
        guard let top = NSScreen.screens.first?.frame.maxY,
            let ordered = CGWindowListCopyWindowInfo(
                [options, .excludeDesktopElements],
                id ?? kCGNullWindowID) as? [[String: Any]]
        else {
            throw CaptureError.windowListUnavailable
        }
        let excludedPID = includingSelf ? nil : ProcessInfo.processInfo.processIdentifier
        return visibleWindows(in: ordered, primaryTop: top, excluding: excludedPID)
    }

    nonisolated static func visibleWindows(
        in ordered: [[String: Any]], primaryTop: CGFloat,
        excluding excludedPID: pid_t?
    ) -> [Window] {
        let cursorLayer = Int(CGWindowLevelForKey(.cursorWindow))
        return ordered.compactMap { info in
            guard let id = info[kCGWindowNumber as String] as? CGWindowID, id != kCGNullWindowID,
                let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != excludedPID,
                info[kCGWindowIsOnscreen as String] as? Bool == true,
                let layer = info[kCGWindowLayer as String] as? Int, layer < cursorLayer,
                (info[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0,
                let bounds = info[kCGWindowBounds as String] as? [String: Any],
                var rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                !rect.isEmpty, !rect.isInfinite
            else { return nil }

            // All Quartz windows share the primary display's top edge, even on
            // displays above or to the left of it.
            rect.origin.y = primaryTop - rect.maxY
            return Window(id: id, pid: pid, rect: rect, layer: layer)
        }
    }

    /// LiveTest also captures its own floating fixture through this entry point.
    static func window(at point: CGPoint?, owner: pid_t?, shadow: Bool, cursor: Bool) async throws -> CGImage {
        let candidates = try windows(includingSelf: owner == ProcessInfo.processInfo.processIdentifier)
        guard
            let target = candidates.first(where: { candidate in
                if let point { return candidate.rect.contains(point) }
                return owner == nil || candidate.pid == owner
            }), owner == nil || target.pid == owner
        else { throw CaptureError.windowUnavailable }
        return try await window(target, shadow: shadow, cursor: cursor).image
    }

    static func window(_ selected: Window, shadow: Bool, cursor: Bool) async throws
        -> (image: CGImage, rect: CGRect, scale: CGFloat)
    {
        try Task.checkCancellation()
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        guard
            let source = content.windows.first(where: {
                selected.matches(id: $0.windowID, owner: $0.owningApplication?.processID)
            }), source.isOnScreen, !source.frame.isEmpty
        else { throw CaptureError.windowUnavailable }
        _ = try selected.resolved(in: windows(includingSelf: true, id: selected.id))
        let filter = SCContentFilter(desktopIndependentWindow: source)
        let scale = CGFloat(filter.pointPixelScale)
        let size = filter.contentRect.size
        guard size.width > 0, size.height > 0, scale > 0 else { throw CaptureError.windowUnavailable }
        let pixels = CGSize(width: size.width * scale, height: size.height * scale)
        let config = try configuration(pixels: pixels, cursor: cursor)
        config.ignoreShadowsSingleWindow = !shadow
        config.ignoreGlobalClipSingleWindow = true
        if #available(macOS 14.2, *) { config.includeChildWindows = false }
        config.shouldBeOpaque = false
        config.backgroundColor = .clear
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        // Discard a result if the window closed or changed owners during capture.
        let current = try selected.resolved(in: windows(includingSelf: true, id: selected.id))
        return (image, current.rect, scale)
    }
}
