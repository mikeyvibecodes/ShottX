import AppKit
import Carbon
import QuartzCore

private enum ScrollError: LocalizedError {
    case selection, target, obstructed, resized, bitmap, access, event, busy, noOverlap

    var errorDescription: String? {
        switch self {
        case .selection: return "Select a larger area inside one scrollable view."
        case .target:
            return
                "Couldn’t verify the original scrolling window and display. Bring the window forward and select it again."
        case .obstructed:
            return "Another window covered the scrolling area. Move it away and try again."
        case .resized: return "The scrolling area changed size. Select it again."
        case .bitmap: return "Couldn’t create the scrolling image. Try a smaller area or height limit."
        case .access:
            return
                "macOS denied permission to send scroll events. Allow Shottx in System Settings → Privacy & Security → Accessibility, or use Manual Scrolling."
        case .event: return "Couldn’t send scroll events. Try manual scrolling."
        case .busy: return "Finish or cancel the current scrolling capture first."
        case .noOverlap:
            return "Couldn’t align the screenshots. Select just the scrolling content or use a slower speed."
        }
    }
}

// Work in top-down image pixels here. Only the event and controls code uses screen points.
private enum VerticalOverlap {
    struct Match {
        let delta: Int  // New viewport origin relative to the previous one.
        let seam: Int  // Row in the new frame where we can splice the images.
    }

    private struct Edge {
        let index: Int
        let above: UInt32
        let below: UInt32
        let tolerance: Int
    }

    @inline(__always)
    private static func distance(_ a: UInt32, _ b: UInt32) -> Int {
        if a == b { return 0 }
        return max(
            abs(Int(a & 255) - Int(b & 255)),
            abs(Int((a >> 8) & 255) - Int((b >> 8) & 255)),
            abs(Int((a >> 16) & 255) - Int((b >> 16) & 255)))
    }

    // Take a few changed vertical edges per row. Static sidebars, sticky toolbars and
    // uniform backgrounds shouldn't get a vote, even when they cover most of the view.
    private static func edges(_ current: [UInt32], _ previous: [UInt32], _ columns: Int) -> [Edge] {
        var result: [Edge] = []
        let band = (columns + 3) / 4
        for row in stride(from: columns, to: current.count, by: columns) {
            for start in stride(from: row, to: row + columns, by: band) {
                var best = 0, contrast = 0
                for i in start..<min(start + band, row + columns) {
                    let a = current[i - columns], b = current[i]
                    if a == b || (a == previous[i - columns] && b == previous[i]) { continue }
                    let strength = distance(a, b)
                    if strength > contrast {
                        best = i
                        contrast = strength
                    }
                }
                if contrast > 0 {
                    result.append(
                        Edge(
                            index: best, above: current[best - columns], below: current[best],
                            tolerance: min(12, contrast / 5)))
                }
            }
        }
        return result
    }

    @inline(__always)
    private static func agrees(_ edge: Edge, _ pixels: [UInt32], _ index: Int, _ columns: Int) -> Bool {
        distance(edge.below, pixels[index]) <= edge.tolerance
            && distance(edge.above, pixels[index - columns]) <= edge.tolerance
    }

    // A caret or scrollbar can move perfectly vertically over an otherwise static page.
    static func hasChange(old: [UInt32], new: [UInt32], columns: Int) -> Bool {
        if old == new { return false }
        var left = columns, right = 0
        for i in old.indices where old[i] != new[i] {
            let x = i % columns
            left = min(left, x)
            right = max(right, x)
            if right - left >= columns / 20 { return true }
        }
        return false
    }

    static func find(
        old: [UInt32], new: [UInt32], columns: Int, direction: Int,
        expected: Int?
    ) -> Match? {
        let height = old.count / columns
        let reach = height - max(4, min(96, height / 6))
        guard reach > 0 else { return nil }
        let all = edges(new, old, columns)
        guard !all.isEmpty else { return nil }
        // Align the moving part of the viewport. Edges landing inside a stationary
        // header/footer are occluded, so they provide neither evidence nor a penalty.
        guard let top = new.indices.first(where: { old[$0] != new[$0] }),
            let bottom = new.indices.last(where: { old[$0] != new[$0] })
        else { return nil }
        let low = max(columns, (top / columns) * columns)
        let high = min(old.count, (bottom / columns + 2) * columns)
        // Stratify across the entire frame, even for a very tall Retina selection.
        let count = min(240, all.count)
        let anchors = (0..<count).map { all[($0 * all.count + all.count / 2) / count] }
        let first = direction == 1 ? 1 : -reach
        let last = direction == -1 ? -1 : reach
        var candidates: [(shift: Int, score: Double)] = []
        for shift in first...last where shift != 0 {
            let offset = shift * columns
            var hits = 0, possible = 0
            for edge in anchors {
                let i = edge.index + offset
                guard i >= low && i < high else { continue }
                possible += 1
                if agrees(edge, old, i, columns) { hits += 1 }
            }
            // Favor well-supported agreement over a tiny coincidental match at the edge.
            guard hits >= min(count, 4), hits * 3 >= possible else { continue }
            var score = Double(hits) / Double(possible + 2)
            if let expected {
                score *= 1 + 0.15 / (1 + Double(abs(shift - expected)) / 4)
            }
            candidates.append((shift, score))
        }

        // Repeated lines often have identical edge colors. Verify the full sampled
        // row around those edges for the most promising offsets, including whitespace.
        var bestScore = 0.0, delta = 0
        for candidate in candidates.sorted(by: { $0.score > $1.score }).prefix(16) {
            let shift = candidate.shift, offset = shift * columns
            var checked = 0, errors = 0, lastRow = -1
            for edge in anchors {
                let row = edge.index / columns
                guard row != lastRow, edge.index + offset >= low, edge.index + offset < high else { continue }
                lastRow = row
                for i in (row - 1) * columns..<(row + 1) * columns {
                    let j = i + offset
                    if old[i] == new[i] && old[j] == new[j] { continue }
                    checked += 1
                    if distance(old[j], new[i]) > 12 { errors += 1 }
                }
            }
            guard checked > 0, errors * 2 < checked else { continue }
            let score = candidate.score / (0.05 + Double(errors) / Double(checked))
            if score > bestScore || (score == bestScore && abs(shift) < abs(delta)) {
                bestScore = score
                delta = shift
            }
        }
        guard delta != 0 else { return nil }

        // The median inlier lies in moving content, not the fixed header or footer.
        // Replacing the trailing half of the overlap keeps just one copy of each.
        let matching = anchors.compactMap { edge -> Int? in
            let i = edge.index + delta * columns
            guard i >= low, i < high, agrees(edge, old, i, columns) else { return nil }
            return edge.index / columns
        }
        return Match(delta: delta, seam: matching[matching.count / 2])
    }
}

/// Serializes rasterization and matching off the main actor. At most one frame is in flight.
actor VerticalStitcher {
    enum Motion: Equatable { case added, unchanged, unaligned }
    enum HeightLimit: String {
        case requested = "your height limit"
        case dimension = "editor height limit"
        case area = "90 MP image limit"

        static func effective(requested: Int, width: Int) -> (height: Int, reason: Self) {
            let rows = Raster.maximumPixels / width
            let dimension = Raster.maximumDimension
            if requested <= min(dimension, rows) { return (requested, .requested) }
            return rows < dimension ? (rows, .area) : (dimension, .dimension)
        }
    }

    struct Step {
        let motion: Motion
        let height: Int
        let limitReached: HeightLimit?
        // The first frame adds rows without scrolling. A backtrack can scroll without adding rows.
        var didScroll = false
        var full: Bool { limitReached != nil }
        var notice: String? {
            limitReached.map { "Stopped at \(height) px · \($0.rawValue)" }
        }
    }

    private let direction: Int
    private let limit: Int
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private let format = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    private var context: CGContext?
    private var samples: [UInt32] = []
    private var columns: [Int] = []
    // On cancellation the buffer frees its own rows. A successful finish transfers
    // ownership to the image provider before the stitcher goes away.
    private final class Buffer {
        var rows: UnsafeMutableRawPointer?
        deinit { free(rows) }
    }
    private let buffer = Buffer()
    private var origin = 0
    private var position = 0
    private var top = 0, bottom = 0
    private var capacity = 0
    private var limitReason = HeightLimit.requested

    init(direction: Int, limit: Int) {
        self.direction = direction.signum()
        self.limit = limit
    }

    private func prepare(_ image: CGImage) throws {
        let w = image.width, h = image.height
        guard limit > 0, w >= 2, h >= 6 else { throw ScrollError.selection }
        let stride = w * 4
        // Reserve virtual space on both sides for manual reversals. Only touched
        // rows need physical pages. Match the editor's dimension and area limits.
        (capacity, limitReason) = HeightLimit.effective(requested: limit, width: w)
        guard Raster.fits(w, h),
            let context = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: stride, space: space, bitmapInfo: format),
            let data = calloc(direction == 0 ? capacity * 2 : capacity, stride)
        else { throw ScrollError.bitmap }
        self.context = context
        buffer.rows = data
        origin = direction == 1 ? 0 : capacity - min(h, capacity)
        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        let inset = w / 32
        let count = min(80, w - 2 * inset)
        columns = (0..<count).map { inset + (2 * $0 + 1) * (w - 2 * inset) / (2 * count) }
    }

    func append(_ image: CGImage, expected: Int? = nil) throws -> Step {
        if context == nil { try prepare(image) }
        guard let context, let data = context.data, let storage = buffer.rows else { throw ScrollError.bitmap }
        let w = context.width, h = context.height, stride = context.bytesPerRow
        guard image.width == w, image.height == h else { throw ScrollError.resized }
        var didScroll = false
        func step(_ motion: Motion) -> Step {
            Step(
                motion: motion, height: bottom - top, limitReached: bottom - top == capacity ? limitReason : nil,
                didScroll: didScroll)
        }
        if bottom - top == capacity { return step(.unchanged) }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = data.assumingMemoryBound(to: UInt32.self)
        var next = [UInt32](repeating: 0, count: columns.count * h)
        for y in 0..<h {
            for x in columns.indices {
                next[y * columns.count + x] = pixels[y * w + columns[x]]
            }
        }

        var start = 0, end = min(capacity, h)
        if samples.isEmpty {
            if direction == -1 {
                start = h - end
                end = h
            }
            bottom = end - start
            position = -start
        } else {
            guard VerticalOverlap.hasChange(old: samples, new: next, columns: columns.count)
            else { return step(.unchanged) }
            guard
                let match = VerticalOverlap.find(
                    old: samples, new: next, columns: columns.count,
                    direction: direction, expected: expected)
            else { return step(.unaligned) }
            position += match.delta
            didScroll = true
            if position + h > bottom {
                bottom = min(top + capacity, position + h)
                start = match.seam
                end = bottom - position
            } else if position < top {
                top = max(bottom - capacity, position)
                start = top - position
                end = match.seam
            } else {
                // A manual backtrack inside the captured range only moves the reference.
                samples = next
                return step(.unchanged)
            }
        }

        let row = origin + position + start
        guard start >= 0, start < end, end <= h, row >= 0,
            row + end - start <= (direction == 0 ? capacity * 2 : capacity)
        else { throw ScrollError.bitmap }
        storage.advanced(by: row * stride).copyMemory(
            from: data.advanced(by: start * stride),
            byteCount: (end - start) * stride)
        samples = next
        return step(.added)
    }

    func finish() throws -> CGImage {
        guard let storage = buffer.rows, let context, bottom > top else { throw ScrollError.bitmap }
        let stride = context.bytesPerRow
        // Hand the finished rows to Core Graphics without flattening a second full-size bitmap.
        guard
            let provider = CGDataProvider(
                dataInfo: storage, data: storage.advanced(by: (origin + top) * stride),
                size: (bottom - top) * stride,
                releaseData: { pointer, _, _ in free(pointer) })
        else { throw ScrollError.bitmap }
        buffer.rows = nil
        guard
            let image = CGImage(
                width: context.width, height: bottom - top, bitsPerComponent: 8,
                bitsPerPixel: 32, bytesPerRow: stride, space: space,
                bitmapInfo: CGBitmapInfo(rawValue: format), provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw ScrollError.bitmap }
        return image
    }
}

@MainActor
enum Scrolling {
    private static var running = false

    struct ManualIdle {
        private var deadline: ContinuousClock.Instant?

        mutating func observe(_ step: VerticalStitcher.Step, at now: ContinuousClock.Instant) {
            if step.didScroll { deadline = now + .seconds(3) }
        }

        func shouldFinish(at now: ContinuousClock.Instant) -> Bool {
            guard let deadline else { return false }
            return now >= deadline
        }
    }

    struct Target: Equatable {
        let window: CGWindowID
        let owner: pid_t
        let bounds: CGRect
        let display: CGDirectDisplayID
        let displayFrame: CGRect
        let scale: CGFloat
        let point: CGPoint

        struct Overlay: Equatable {
            let owner: pid_t
            let area: CGRect
        }

        private(set) var overlays: [CGWindowID: Overlay] = [:]
        private(set) var isCenterHit = true

        @MainActor
        static func current(in region: CGRect) -> Self? {
            current(in: region, relativeTo: nil)
        }

        @MainActor
        static func current(in region: CGRect, relativeTo original: CGWindowID?) -> Self? {
            let screens = NSScreen.screens
            let center = CGPoint(x: region.midX, y: region.midY)
            guard let top = screens.first?.frame.maxY,
                let screen = screens.first(where: { $0.frame.contains(region) }),
                let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
                    as? CGDirectDisplayID,
                display != kCGNullDirectDisplay
            else { return nil }
            // Query the original window and everything above it in one snapshot, even
            // if a popup has taken the center hit since the last frame.
            let number = NSWindow.windowNumber(at: center, belowWindowWithWindowNumber: 0)
            guard let hit = CGWindowID(exactly: number), hit != kCGNullWindowID,
                let ordered = CGWindowListCopyWindowInfo(
                    [.optionOnScreenAboveWindow, .optionIncludingWindow, .excludeDesktopElements],
                    original ?? hit) as? [[String: Any]]
            else { return nil }
            return resolve(
                in: ordered, window: original ?? hit, hit: hit, region: region, primaryTop: top,
                display: display, displayFrame: screen.frame, scale: screen.backingScaleFactor)
        }

        static func resolve(
            in ordered: [[String: Any]], window: CGWindowID, hit: CGWindowID, region: CGRect,
            primaryTop: CGFloat, display: CGDirectDisplayID, displayFrame: CGRect, scale: CGFloat
        ) -> Self? {
            // Match CaptureEngine.display's outward rounding to backing pixels. Quartz
            // uses the primary screen's top edge even on displays above or left of it.
            let pixels = CGRect(
                x: (region.minX - displayFrame.minX) * scale, y: (displayFrame.maxY - region.maxY) * scale,
                width: region.width * scale, height: region.height * scale
            ).integral
            let selection = CGRect(
                x: displayFrame.minX + pixels.minX / scale, y: primaryTop - displayFrame.maxY + pixels.minY / scale,
                width: pixels.width / scale, height: pixels.height / scale)
            let point = CGPoint(x: region.midX, y: primaryTop - region.midY)
            let cursorLayer = Int(CGWindowLevelForKey(.cursorWindow))
            var overlays: [CGWindowID: Overlay] = [:]
            for info in ordered {
                guard info[kCGWindowIsOnscreen as String] as? Bool == true else { continue }
                guard let layer = info[kCGWindowLayer as String] as? Int else { return nil }
                if layer >= cursorLayer { continue }
                guard let alpha = info[kCGWindowAlpha as String] as? CGFloat, alpha.isFinite else { return nil }
                if alpha <= 0 { continue }
                guard let rect = info[kCGWindowBounds as String] as? [String: Any],
                    let bounds = CGRect(dictionaryRepresentation: rect as CFDictionary),
                    !bounds.isInfinite, bounds.minX.isFinite, bounds.minY.isFinite,
                    bounds.maxX.isFinite, bounds.maxY.isFinite
                else { return nil }
                let area = selection.intersection(bounds)
                guard !area.isEmpty else { continue }
                guard let id = info[kCGWindowNumber as String] as? CGWindowID, id != kCGNullWindowID,
                    let owner = info[kCGWindowOwnerPID as String] as? pid_t
                else { return nil }
                if id == window {
                    guard owner > 0, bounds.contains(point) else { return nil }
                    return Self(
                        window: id, owner: owner, bounds: bounds, display: display, displayFrame: displayFrame,
                        scale: scale, point: point, overlays: overlays, isCenterHit: hit == id)
                }
                // Include other windows of the same app and Shottx pins. The controls
                // are outside the selection or ordered out before a frame can start.
                overlays[id] = Overlay(owner: owner, area: area)
            }
            return nil
        }

        func verify(against original: Self) throws {
            guard window == original.window, owner == original.owner, bounds == original.bounds,
                display == original.display, displayFrame == original.displayFrame,
                scale == original.scale, point == original.point
            else { throw ScrollError.target }
            // An existing overlay may disappear or recede without covering new pixels.
            for (id, overlay) in overlays {
                guard let old = original.overlays[id], old.owner == overlay.owner, old.area.contains(overlay.area)
                else { throw ScrollError.obstructed }
            }
            guard isCenterHit else { throw ScrollError.target }
        }
    }

    // Keep each check and its side effect on the same actor, without a suspension
    // in between. A wheel event, its settling delay and a grab can all change the hit.
    @MainActor
    struct Source {
        let original: Target
        let current: () -> Target?
        let done: () -> Bool
        let canPost: () -> Bool
        let post: (Int32) throws -> Void
        let grab: @MainActor () async throws -> CGImage
        var wait: @MainActor (Int) async throws -> Void = { try await Task.sleep(for: .milliseconds($0)) }

        func checkAccess() throws {
            guard canPost() else { throw ScrollError.access }
        }

        private func ready(requiresAccess: Bool) throws -> Bool {
            try Task.checkCancellation()
            guard !done() else { return false }
            if requiresAccess { try checkAccess() }
            guard let target = current() else { throw ScrollError.target }
            try target.verify(against: original)
            try Task.checkCancellation()
            return !done()
        }

        func next(wheel: Int32?, delay: Int, automatic: Bool = false) async throws -> CGImage? {
            // The first frame and overlap retries in automatic mode have no wheel event.
            let requiresAccess = automatic || wheel != nil
            if let wheel {
                guard try ready(requiresAccess: true) else { return nil }
                try post(wheel)
            }
            if delay > 0 { try await wait(delay) }
            guard try ready(requiresAccess: requiresAccess) else { return nil }
            let frame = try await grab()
            guard try ready(requiresAccess: requiresAccess) else { return nil }
            return frame
        }
    }

    static func run(
        region: CGRect, direction: Int, limit: Int, speed: Int,
        grab: @escaping @MainActor () async throws -> CGImage
    ) async throws -> CGImage? {
        guard !running else { throw ScrollError.busy }
        guard !region.isEmpty, !region.isInfinite,
            let screen = NSScreen.screens.first(where: { $0.frame.contains(region) }),
            limit > 0
        else { throw ScrollError.selection }
        try Task.checkCancellation()
        guard let target = Target.current(in: region) else { throw ScrollError.target }
        running = true
        let direction = direction.signum()
        let controls = Controls(region: region, screen: screen, manual: direction == 0)
        let source = Source(
            original: target, current: { Target.current(in: region, relativeTo: target.window) },
            done: { controls.done }, canPost: CGPreflightPostEventAccess,
            post: { delta in
                guard
                    let wheel = CGEvent(
                        scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                        wheel1: delta, wheel2: 0, wheel3: 0)
                else { throw ScrollError.event }
                wheel.location = target.point
                wheel.flags = []
                wheel.post(tap: .cghidEventTap)
            }, grab: grab)
        var original: CGPoint?
        var notice: String?
        defer {
            controls.dismiss(notice: notice)
            if let original { CGWarpMouseCursorPosition(original) }
            running = false
        }
        if direction != 0 {
            try source.checkAccess()
            guard let cursor = CGEvent(source: nil)?.location,
                CGWarpMouseCursorPosition(target.point) == .success
            else { throw ScrollError.event }
            original = cursor
        }

        let title = direction == 0 ? "Scroll slowly ↕" : direction > 0 ? "Scrolling ↓" : "Scrolling ↑"
        let retry = direction == 0 ? "Scroll back slowly" : "Checking overlap…"
        controls.show(controls.inside ? "Starting capture…" : title)
        try await Task.sleep(for: .milliseconds(controls.inside ? 1350 : 100))
        let result = try await stitch(
            source: source, region: region, direction: direction, limit: limit, speed: speed,
            prepare: controls.prepareFrame, cancelled: { controls.cancelled },
            update: { height, checking in controls.update(checking ? retry : "\(title)   \(height) px") })
        try Task.checkCancellation()
        guard !controls.cancelled else { return nil }
        notice = result?.notice
        return result?.image
    }

    static func stitch(
        source: Source, region: CGRect, direction: Int, limit: Int, speed: Int,
        prepare: @MainActor () async throws -> Bool = { true },
        cancelled: () -> Bool = { false }, update: (Int, Bool) -> Void = { _, _ in }
    ) async throws -> (image: CGImage, notice: String?)? {
        let stitcher = VerticalStitcher(direction: direction, limit: limit)
        // Leave overlapping content even at the fastest setting. The requested scroll
        // amount is only a tie breaker; applications may animate, accelerate or clamp it.
        let speed = min(5, max(1, speed))
        let amount = max(1, Int(region.height * (0.12 + CGFloat(speed) * 0.08)))
        let delay = 285 - speed * 36

        var height = 0, initialHeight = 0, misses = 0, still = 0
        var stopReason: String?
        var idle = direction == 0 ? ManualIdle() : nil
        while !source.done() {
            try Task.checkCancellation()
            if idle?.shouldFinish(at: .now) == true {
                if misses >= 2 { stopReason = "Lost overlap at \(height) px" }
                break
            }
            guard try await prepare() else { continue }
            try Task.checkCancellation()
            if source.done() { break }
            // Give a delayed frame another chance before posting a second wheel event.
            let scroll = height > 0 && direction != 0 && misses == 0 && still != 1
            let wait = height == 0 ? 0 : (direction == 0 ? 65 : delay)
            let frame: CGImage
            do {
                let wheel = scroll ? Int32(-direction * amount) : nil
                guard let next = try await source.next(wheel: wheel, delay: wait, automatic: direction != 0)
                else { break }
                frame = next
            } catch is CancellationError {
                throw CancellationError()
            } catch let error where height > 0 {
                try Task.checkCancellation()
                guard !cancelled() else { return nil }
                let reason: String
                switch error as? ScrollError {
                case .obstructed: reason = "A window covered the area"
                case .target: reason = "Couldn’t verify window or display"
                case .access: reason = "Lost Accessibility permission"
                case .event: reason = "Couldn’t send another scroll event"
                default: reason = "Couldn’t capture the next frame"
                }
                stopReason = "Stopped at \(height) px · \(reason)"
                break
            }
            try Task.checkCancellation()
            if source.done() { break }
            let expected = direction * Int((CGFloat(amount) * CGFloat(frame.height) / region.height).rounded())
            let result = try await stitcher.append(frame, expected: direction == 0 ? nil : expected)
            try Task.checkCancellation()
            if cancelled() { return nil }
            if initialHeight == 0 { initialHeight = result.height }
            height = result.height
            if result.full {
                stopReason = result.notice
                break
            }
            if source.done() { break }
            idle?.observe(result, at: .now)
            switch result.motion {
            case .added:
                misses = 0
                still = 0
            case .unchanged:
                misses = 0
                still += 1
            case .unaligned:
                misses += 1
                still = 0
            }
            update(height, misses >= 2)
            if direction != 0 {
                if still >= 3 { break }
                if misses >= 4 {
                    // Keep a valid prefix when an animation or a page jump breaks tracking.
                    guard height > initialHeight else { throw ScrollError.noOverlap }
                    stopReason = "Lost overlap at \(height) px"
                    break
                }
            }
        }
        try Task.checkCancellation()
        guard !cancelled(), height > 0 else { return nil }
        let image = try await stitcher.finish()
        try Task.checkCancellation()
        guard !cancelled() else { return nil }
        return (image, stopReason)
    }

    @MainActor
    private final class Controls: NSObject {
        private static weak var lastNotice: NSPanel?
        private let panel: NSPanel
        private let label = NSTextField(labelWithString: "")
        private let hint = NSTextField(labelWithString: "Pause for 3 seconds to finish")
        private let cancel = NSButton(title: "Cancel", target: nil, action: #selector(cancelCapture))
        private let finish = NSButton(title: "Finish", target: nil, action: #selector(finishCapture))
        private var handler: EventHandlerRef?
        private var keys: [EventHotKeyRef] = []
        private(set) var done = false
        private(set) var cancelled = false
        let inside: Bool
        var hovered: Bool { panel.frame.contains(NSEvent.mouseLocation) }

        init(region: CGRect, screen: NSScreen, manual: Bool) {
            Self.lastNotice?.orderOut(nil)
            let size = CGSize(width: 376, height: manual ? 52 : 40)
            let safe = screen.visibleFrame.insetBy(dx: 6, dy: 6)
            let x = max(safe.minX, min(region.midX - size.width / 2, safe.maxX - size.width))
            let y = max(safe.minY, min(region.midY - size.height / 2, safe.maxY - size.height))
            let candidates = [
                CGPoint(x: x, y: region.maxY + 8),
                CGPoint(x: x, y: region.minY - size.height - 8),
                CGPoint(x: region.maxX + 8, y: y),
                CGPoint(x: region.minX - size.width - 8, y: y),
            ].map { CGRect(origin: $0, size: size) }
            let outside = candidates.first { safe.contains($0) }
            inside = outside == nil
            let rect = outside ?? CGRect(origin: CGPoint(x: x, y: safe.maxY - size.height), size: size)
            panel = NSPanel(
                contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered, defer: false)
            super.init()
            panel.isOpaque = false
            panel.animationBehavior = .none
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            panel.appearance = NSAppearance(named: .darkAqua)
            let view = NSView(frame: CGRect(origin: .zero, size: size))
            view.wantsLayer = true
            view.layer?.cornerRadius = 11
            view.layer?.backgroundColor =
                NSColor(srgbRed: 20 / 255, green: 23 / 255, blue: 28 / 255, alpha: 0.97).cgColor
            panel.contentView = view

            label.frame = NSRect(x: 12, y: manual ? 26 : 11, width: 166, height: 18)
            label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            label.textColor = NSColor(srgbRed: 79 / 255, green: 226 / 255, blue: 187 / 255, alpha: 1)
            view.addSubview(label)
            if manual {
                hint.frame = NSRect(x: 12, y: 9, width: 166, height: 16)
                hint.font = .systemFont(ofSize: 11)
                hint.textColor = .secondaryLabelColor
                view.addSubview(hint)
            }
            cancel.target = self
            finish.target = self
            cancel.toolTip = "Discard this capture"
            finish.toolTip = "Keep the image stitched so far"
            let buttonY = (size.height - 32) / 2
            cancel.frame = NSRect(x: 176, y: buttonY, width: 86, height: 32)
            finish.frame = NSRect(x: 260, y: buttonY, width: 108, height: 32)
            view.addSubview(cancel)
            view.addSubview(finish)
        }

        func show(_ title: String) {
            update(title)
            defer { panel.orderFrontRegardless() }
            // Don't take focus from the scrolling app. Scoped hotkeys also work for
            // manual capture without a global keyboard monitor or Accessibility access.
            let target = GetApplicationEventTarget()
            var spec = EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let status = InstallEventHandler(
                target,
                { _, event, info in
                    var key = EventHotKeyID()
                    guard let info,
                        GetEventParameter(
                            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                            nil, MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr,
                        key.signature == 0x53584350
                    else { return OSStatus(eventNotHandledErr) }
                    let controls = Unmanaged<Controls>.fromOpaque(info).takeUnretainedValue()
                    MainActor.assumeIsolated { controls.finishCapture() }
                    return noErr
                }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
            guard status == noErr else { return }
            for code in [kVK_Escape, kVK_Return, kVK_ANSI_KeypadEnter] {
                var ref: EventHotKeyRef?
                let key = EventHotKeyID(signature: 0x53584350, id: UInt32(code))
                if RegisterEventHotKey(UInt32(code), 0, key, target, 0, &ref) == noErr, let ref {
                    keys.append(ref)
                    if code == kVK_Escape { finish.title = "Finish (Esc)" }
                    if code == kVK_Return { finish.title += " ↩" }
                }
            }
        }

        func update(_ title: String) { label.stringValue = title }

        func prepareFrame() async throws -> Bool {
            guard inside else { return true }
            // Full-display selections have no free margin. Hovering the panel's
            // location pauses capture and shows the buttons between frames.
            if hovered {
                setVisible(true)
                try await Task.sleep(for: .milliseconds(70))
                return false
            }
            if setVisible(false) { try await Task.sleep(for: .milliseconds(55)) }
            return true
        }

        @discardableResult
        func setVisible(_ visible: Bool) -> Bool {
            guard panel.isVisible != visible else { return false }
            if visible { panel.orderFrontRegardless() } else { panel.orderOut(nil) }
            CATransaction.flush()
            return true
        }

        @objc private func cancelCapture() {
            cancelled = true
            done = true
        }
        @objc private func finishCapture() { done = true }

        func dismiss(notice: String?) {
            for key in keys { UnregisterEventHotKey(key) }
            if let handler { RemoveEventHandler(handler) }
            guard let notice else {
                panel.orderOut(nil)
                return
            }
            // Return the image immediately. Only the click-through notice remains.
            cancel.isHidden = true
            finish.isHidden = true
            hint.isHidden = true
            label.frame.origin.y = (panel.frame.height - label.frame.height) / 2
            label.frame.size.width = panel.frame.width - 24
            label.alignment = .center
            update(notice)
            panel.ignoresMouseEvents = true
            panel.orderFrontRegardless()
            Self.lastNotice = panel
            Task { @MainActor [panel] in
                try? await Task.sleep(for: .seconds(3))
                panel.orderOut(nil)
            }
        }
    }
}
