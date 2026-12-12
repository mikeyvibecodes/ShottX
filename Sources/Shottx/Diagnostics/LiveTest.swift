import AppKit
import ApplicationServices
import QuartzCore

@MainActor
enum LiveTest {
    // All fixture coordinates are in points from the top left of the flipped document.
    private static let viewport = CGRect(x: 0, y: 0, width: 480, height: 384)
    private static let crop = CGRect(x: 48, y: 16, width: 384, height: 336)
    private static let documentHeight: CGFloat = 1120
    private static let cell = CGSize(width: 48, height: 16)

    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private final class TestWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        var armed = false
        private(set) var interrupted = false
        var cancelScroll: (() -> Void)?

        @objc func interrupt(_ notification: Notification?) {
            guard armed else { return }
            interrupted = true
            cancelScroll?()
        }

        override func resignKey() {
            interrupt(nil)
            super.resignKey()
        }

        func check(frame original: CGRect, region: CGRect? = nil) throws {
            try Task.checkCancellation()
            let pid = ProcessInfo.processInfo.processIdentifier
            let target = region ?? original
            let center = CGPoint(x: target.midX, y: target.midY)
            guard !interrupted, NSApp.isActive, isKeyWindow, isVisible, frame == original,
                NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                frame.contains(target), occlusionState.contains(.visible),
                NSWindow.windowNumber(at: center, belowWindowWithWindowNumber: 0) == windowNumber
            else {
                throw Failure("test window lost focus, moved or became obscured")
            }

            // Visibility alone only guarantees that *some* of the window is visible.
            // Check window metadata before sampling any display pixels.
            guard let top = NSScreen.screens.first?.frame.maxY,
                let above = CGWindowListCopyWindowInfo(
                    [.optionOnScreenAboveWindow, .excludeDesktopElements],
                    CGWindowID(windowNumber)) as? [[String: Any]]
            else {
                throw Failure("could not verify test window visibility")
            }
            let quartzTarget = CGRect(
                x: target.minX, y: top - target.maxY, width: target.width, height: target.height)
            for info in above {
                if (info[kCGWindowAlpha as String] as? CGFloat) == 0
                    || (info[kCGWindowLayer as String] as? Int ?? 0) >= Int(CGWindowLevelForKey(.cursorWindow))
                {
                    continue
                }
                guard let bounds = info[kCGWindowBounds as String] as? [String: Any],
                    let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                    !rect.intersects(quartzTarget)
                else {
                    throw Failure("another window covers the test area")
                }
            }
        }
    }

    private final class Rows: NSView {
        override var isFlipped: Bool { true }
        override var isOpaque: Bool { true }

        // Stable, non-repeating row signatures give the stitcher unambiguous overlaps.
        static func color(row: Int, column: Int) -> NSColor {
            let columns = Int(viewport.width / cell.width)
            var bits = UInt32(row * columns + column + 1) &* 0x9E3779B1
            bits ^= bits >> 16
            func channel(_ shift: Int) -> CGFloat {
                CGFloat(32 + ((bits >> shift) & 255) % 192) / 255
            }
            return NSColor(srgbRed: channel(16), green: channel(8), blue: channel(0), alpha: 1)
        }

        override func draw(_ dirtyRect: NSRect) {
            let area = dirtyRect.intersection(bounds)
            guard !area.isEmpty else { return }
            for row in Int(area.minY / cell.height)..<Int(ceil(area.maxY / cell.height)) {
                for column in 0..<Int(bounds.width / cell.width) {
                    Self.color(row: row, column: column).setFill()
                    CGRect(
                        x: CGFloat(column) * cell.width, y: CGFloat(row) * cell.height,
                        width: cell.width, height: cell.height
                    ).fill()
                }
            }
        }
    }

    private final class TestScrollView: NSScrollView {
        // Require actual wheel delivery, but eliminate acceleration, momentum and smooth
        // scrolling preferences. The last step is deliberately shorter than a full step.
        override func scrollWheel(with event: NSEvent) {
            guard window?.isKeyWindow == true, NSApp.isActive, event.momentumPhase.isEmpty,
                event.scrollingDeltaY != 0, let documentView
            else { return }
            let step: CGFloat = event.scrollingDeltaY < 0 ? 128 : -128
            let y = min(documentView.bounds.height - contentSize.height, max(0, documentVisibleRect.minY + step))
            documentView.scroll(CGPoint(x: 0, y: y))
            displayIfNeeded()
        }
    }

    private static func verify(_ image: CGImage, area: CGRect, scale: CGFloat) throws {
        let width = Int(area.width * scale), height = Int(area.height * scale)
        guard image.width == width, image.height == height else {
            throw Failure("expected \(width)×\(height) px, got \(image.width)×\(image.height)")
        }

        let map = PixelMap(image)
        for row in Int(area.minY / cell.height)..<Int(area.maxY / cell.height) {
            for column in Int(area.minX / cell.width)..<Int(area.maxX / cell.width) {
                let expected = Rows.color(row: row, column: column)
                let rect = CGRect(
                    x: (CGFloat(column) * cell.width - area.minX) * scale,
                    y: (CGFloat(row) * cell.height - area.minY) * scale,
                    width: cell.width * scale, height: cell.height * scale)
                // Opposite corners catch one-pixel offsets that cell centers would miss.
                for point in [
                    rect.origin, CGPoint(x: rect.midX, y: rect.midY),
                    CGPoint(x: rect.maxX - 1, y: rect.maxY - 1),
                ] {
                    let actual = map.color(at: point)
                    // Allow small round-trip errors through a calibrated display profile.
                    guard actual.alphaComponent > 0.98,
                        abs(actual.redComponent - expected.redComponent) < 0.06,
                        abs(actual.greenComponent - expected.greenComponent) < 0.06,
                        abs(actual.blueComponent - expected.blueComponent) < 0.06
                    else {
                        throw Failure("unexpected pixel at fixture row \(row), column \(column)")
                    }
                }
            }
        }
    }

    private static func benchmark(
        area: CGRect, scale: CGFloat, check: () throws -> Void,
        grab: @MainActor () async throws -> CGImage
    ) async throws -> String {
        var samples: [Double] = []
        for index in 0...20 {
            try check()
            let start = CACurrentMediaTime()
            let image = try await grab()
            let elapsed = (CACurrentMediaTime() - start) * 1000
            try check()
            try verify(image, area: area, scale: scale)
            if index > 0 { samples.append(elapsed) }  // Exclude one validated warm-up.
        }
        samples.sort()
        let n = samples.count
        let median = (samples[(n - 1) / 2] + samples[n / 2]) / 2
        let p95 = samples[Int(ceil(0.95 * Double(n))) - 1]
        return String(
            format: "%d×%d px, n=%d, median %.2f ms, p95 %.2f ms",
            Int(area.width * scale), Int(area.height * scale), samples.count, median, p95)
    }

    static func run() async -> String {
        guard CGPreflightScreenCaptureAccess() else {
            return "SKIP window, region and scroll — Screen Recording permission unavailable"
        }
        guard let screen = DisplayPlacement.destination else { return "SKIP live test — no display" }
        let visible = screen.visibleFrame
        let frame = viewport.offsetBy(
            dx: floor(visible.midX - viewport.midX), dy: floor(visible.midY - viewport.midY))
        guard visible.contains(frame) else { return "SKIP live test — display too small for fixture" }

        NSApp.setActivationPolicy(.regular)
        let window = TestWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.hasShadow = false
        window.isOpaque = true
        window.isMovable = false
        // Keep the synthetic patch above full-display tint overlays. Still
        // check the entire sample rectangle for obstructions on each grab.
        window.level = .popUpMenu
        let center = NotificationCenter.default
        let interruptions = [
            NSApplication.willResignActiveNotification, NSApplication.didChangeScreenParametersNotification,
        ]
        for name in interruptions {
            center.addObserver(window, selector: #selector(TestWindow.interrupt), name: name, object: NSApp)
        }
        defer {
            for name in interruptions { center.removeObserver(window, name: name, object: NSApp) }
            window.close()
        }

        let scroll = TestScrollView(frame: viewport)
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.verticalScrollElasticity = .none
        let rows = Rows(frame: CGRect(x: 0, y: 0, width: viewport.width, height: documentHeight))
        scroll.documentView = rows
        window.contentView = scroll
        NSApp.activate(ignoringOtherApps: true)
        DisplayPlacement.present(window)
        rows.scroll(.zero)
        window.display()
        CATransaction.flush()

        let scale = screen.backingScaleFactor
        var results: [String] = []
        var stage = "setup"
        do {
            for _ in 0..<80 {
                if window.interrupted { break }
                if window.alphaValue == 1, window.isKeyWindow, NSApp.isActive,
                    window.occlusionState.contains(.visible),
                    NSWorkspace.shared.frontmostApplication?.processIdentifier
                        == ProcessInfo.processInfo.processIdentifier
                {
                    break
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            // The window server publishes visibility and alpha after AppKit.
            CATransaction.flush()
            try await Task.sleep(for: .milliseconds(200))
            guard window.isKeyWindow, NSApp.isActive, window.alphaValue == 1, window.frame == frame,
                !DisplayPlacement.constrained || DisplayPlacement.isOnRequestedScreen(window)
            else { throw Failure("fixture not ready. " + DisplayPlacement.describe(window)) }
            window.armed = true
            let region = window.convertToScreen(rows.convert(crop, to: nil))
            guard scroll.documentVisibleRect == viewport, frame.contains(region), region.size == crop.size else {
                throw Failure("unexpected scroll view geometry")
            }

            stage = "window"
            let id = CGWindowID(window.windowNumber)
            guard let target = try CaptureEngine.windows(includingSelf: true, id: id).first,
                target.matches(id: id, owner: ProcessInfo.processInfo.processIdentifier)
            else { throw Failure("could not identify the test window") }
            let windowTime = try await benchmark(
                area: viewport, scale: scale,
                check: {
                    try window.check(frame: frame)
                }
            ) {
                try await CaptureEngine.window(target, shadow: false, cursor: false).image
            }
            results.append("PASS window — \(windowTime)")

            stage = "region"
            let regionTime = try await benchmark(
                area: crop, scale: scale,
                check: {
                    try window.check(frame: frame, region: region)
                }
            ) {
                try await CaptureEngine.display(screen, region: region, cursor: false)
            }
            results.append("PASS region — \(regionTime)")

            stage = "scroll"
            if AXIsProcessTrusted() && CGPreflightPostEventAccess() {
                for (name, direction) in [("scroll", 1), ("up", -1), ("manual", 0)] {
                    stage = name
                    let image = try await scrollFixture(
                        window: window, scroll: scroll, screen: screen, frame: frame, region: region,
                        direction: direction)
                    let lastOffset = documentHeight - viewport.height
                    guard scroll.documentVisibleRect.minY == (direction < 0 ? 0 : lastOffset) else {
                        throw Failure("did not reach the end of the document")
                    }
                    var stitched = crop
                    stitched.size.height += lastOffset
                    try verify(image, area: stitched, scale: scale)
                    results.append(
                        "PASS \(name) — \(image.width)×\(image.height) px, \(Int(stitched.height / cell.height)) rows"
                    )
                }
            } else {
                results.append("SKIP scroll — Accessibility permission unavailable")
            }
        } catch {
            let message =
                window.interrupted ? "test window lost focus or display changed" : error.localizedDescription
            results.append("FAIL \(stage) — \(message)")
        }
        return results.joined(separator: "\n")
    }

    private static func scrollFixture(
        window: TestWindow, scroll: TestScrollView, screen: NSScreen,
        frame: CGRect, region: CGRect, direction: Int
    ) async throws -> CGImage {
        let scrolling = Task { @MainActor in
            try window.check(frame: frame, region: region)
            guard let top = NSScreen.screens.first?.frame.maxY, let cursor = CGEvent(source: nil)?.location else {
                throw Failure("could not verify pointer position")
            }
            let center = CGPoint(x: region.midX, y: top - region.midY)
            guard NSWindow.windowNumber(at: region.middle, belowWindowWithWindowNumber: 0) == window.windowNumber,
                CGWarpMouseCursorPosition(center) == .success
            else {
                throw Failure("test window is not unobstructed")
            }
            defer {
                if let pointer = CGEvent(source: nil)?.location, pointer.distance(center) < 2 {
                    CGWarpMouseCursorPosition(cursor)
                }
            }
            let start = ContinuousClock.now
            return try await Scrolling.run(region: region, direction: direction, limit: 4096, speed: 3) {
                @MainActor func checkTarget() throws {
                    try window.check(frame: frame, region: region)
                    guard region.contains(NSEvent.mouseLocation) else {
                        throw Failure("pointer left the scrolling region")
                    }
                }
                try checkTarget()
                let area = crop.offsetBy(dx: 0, dy: scroll.documentVisibleRect.minY)
                let image = try await CaptureEngine.display(screen, region: region, cursor: false)
                try checkTarget()
                try verify(image, area: area, scale: screen.backingScaleFactor)
                if direction == 0 {
                    // Drive only our scroll view. Manual mode must capture the new
                    // position on the next frame and finish by itself after idle.
                    guard start.duration(to: .now) < .seconds(12) else { throw Failure("manual idle timeout") }
                    let y = min(scroll.documentVisibleRect.minY + 128, documentHeight - viewport.height)
                    scroll.documentView?.scroll(CGPoint(x: 0, y: y))
                    scroll.displayIfNeeded()
                    CATransaction.flush()
                }
                return image
            }
        }
        window.cancelScroll = { scrolling.cancel() }
        defer { window.cancelScroll = nil }
        let image = try await withTaskCancellationHandler {
            try await scrolling.value
        } onCancel: {
            scrolling.cancel()
        }
        try window.check(frame: frame, region: region)
        guard let image else { throw Failure("no stitched image returned") }
        return image
    }
}
