import AppKit
import QuartzCore

@MainActor
enum Selector {
    private static var active: Session?
    private static let mint = NSColor(srgbRed: 79 / 255, green: 226 / 255, blue: 187 / 255, alpha: 1).cgColor
    private static let graphite = NSColor(srgbRed: 20 / 255, green: 23 / 255, blue: 28 / 255, alpha: 0.97).cgColor

    enum Selection: Equatable {
        case area(CGRect)
        case window(Int)  // Index in the original front-to-back snapshot, even for identical bounds.
        case legacy

        func rect(in windows: [CGRect]) -> CGRect? {
            switch self {
            case .area(let rect): return rect
            case .window(let index): return windows[index]
            case .legacy: return nil
            }
        }
    }

    struct Picker {
        enum Mode { case area, window }
        var mode: Mode
        let canCycle: Bool
        let windows: [CGRect]
        var scrollLimit: Int?
        private(set) var spaceHeld = false

        func maximumRows(for size: CGSize?) -> Int? {
            guard let scrollLimit, let size, let width = Int(exactly: size.width), width > 0 else { return nil }
            return VerticalStitcher.HeightLimit.effective(requested: scrollLimit, width: width).height
        }

        func selection(in geometry: SelectorGeometry) -> Selection? {
            switch mode {
            case .area: return geometry.selection.map(Selection.area)
            case .window: return windows.firstIndex { $0.contains(geometry.cursor) }.map(Selection.window)
            }
        }

        mutating func space(pressed: Bool, isRepeat: Bool, geometry: inout SelectorGeometry) -> Selection? {
            guard pressed else {
                spaceHeld = false
                geometry.moving = false
                return nil
            }
            guard !isRepeat, !spaceHeld else { return nil }
            spaceHeld = true
            if geometry.anchor != nil {
                geometry.moving = mode == .area
            } else if !canCycle {
                return nil
            } else if mode == .area {
                mode = .window
            } else {
                return .legacy
            }
            return nil
        }

        var action: String {
            switch mode {
            case .area:
                return "Drag to capture     ⇧ Square     " + (canCycle ? "Space Window" : "Space Move")
            case .window:
                let prompt = windows.isEmpty ? "No windows available" : "Click a window"
                return canCycle ? prompt + "     Space Legacy" : prompt
            }
        }
    }

    struct Precision {
        enum Mouse { case absolute, relative, aligned }
        var lens: Bool
        var mouse = Mouse.absolute
        private(set) var zoomKey: UInt16?
        var zoomed: Bool { zoomKey != nil }
        var showsLens: Bool { lens && !zoomed }

        // Track the physical release even if the keyboard layout or modifiers change.
        mutating func key(_ key: String?, code: UInt16, pressed: Bool, isRepeat: Bool) {
            if !pressed {
                if code == zoomKey { zoomKey = nil }
            } else if !isRepeat {
                if key == "z" { zoomKey = code }
                if key == "l" { lens.toggle() }
            }
        }

        func divisor(slow: Bool) -> CGFloat {
            (zoomed ? SelectorLayout.zoomFactor : 1) * (slow ? 5 : 1)
        }

        mutating func update(
            point: CGPoint, delta: CGVector, motion: Bool, slow: Bool, geometry: inout SelectorGeometry
        ) {
            let divisor = divisor(slow: slow)
            if divisor > 1 {
                guard motion, delta.dx != 0 || delta.dy != 0 else { return }
                mouse = .relative
                geometry.move(
                    to: CGPoint(
                        x: geometry.position.x + delta.dx / divisor, y: geometry.position.y - delta.dy / divisor))
            } else if motion || mouse == .absolute {
                // A down/up can be newer than the last movement. After a keyboard
                // nudge or a warp, preserve the exact pixel until actual motion.
                mouse = .absolute
                geometry.move(to: point)
            }
        }
    }

    /// Window bounds and the result use global AppKit points. Nudges and readouts use image pixels.
    static func pick(
        frames: [(NSScreen, CGImage)], windows: [CGRect]? = nil,
        lens: Bool = true, scrollLimit: Int? = nil
    ) async -> CGRect? {
        guard windows?.isEmpty != true else { return nil }
        let picker = Picker(
            mode: windows == nil ? .area : .window, canCycle: false, windows: windows ?? [],
            scrollLimit: scrollLimit)
        return await pick(frames: frames, picker: picker, lens: lens)?.rect(in: picker.windows)
    }

    static func pick(frames: [(NSScreen, CGImage)], picker: Picker, lens: Bool) async -> Selection? {
        guard !Task.isCancelled, !frames.isEmpty else { return nil }
        let panels = frames.map { Panel(screen: $0.0, image: $0.1, action: picker.action) }
        return await run(panels: panels, picker: picker, lens: lens)
    }

    static func pickLive(screens: [NSScreen]) async -> CGRect? {
        guard !Task.isCancelled, !screens.isEmpty else { return nil }
        let picker = Picker(mode: .area, canCycle: false, windows: [])
        let panels = screens.map { Panel(screen: $0, image: nil, action: picker.action) }
        guard case .area(let rect) = await run(panels: panels, picker: picker, lens: false) else { return nil }
        return rect
    }

    private static func run(panels: [Panel], picker: Picker, lens: Bool) async -> Selection? {
        let session = Session(panels: panels, picker: picker, lens: lens)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { session.start($0) }
        } onCancel: {
            Task { @MainActor in session.finish(nil) }
        }
    }

    @MainActor
    private final class Session: NSObject, NSWindowDelegate {
        let panels: [Panel]
        var geometry: SelectorGeometry
        var picker: Picker
        var precision: Precision
        var monitor: Any?
        var continuation: CheckedContinuation<Selection?, Never>?

        init(panels: [Panel], picker: Picker, lens: Bool) {
            self.picker = picker
            self.panels = panels
            precision = Precision(lens: lens)
            geometry = SelectorGeometry(displays: panels.map(\.display), position: NSEvent.mouseLocation)
            geometry.square = picker.mode == .area && NSEvent.modifierFlags.contains(.shift)
            super.init()
        }

        func start(_ continuation: CheckedContinuation<Selection?, Never>) {
            guard !Task.isCancelled else { return continuation.resume(returning: nil) }
            active?.finish(nil)
            active = self
            self.continuation = continuation
            NSCursor.hide()
            NotificationCenter.default.addObserver(
                self, selector: #selector(screensChanged(_:)),
                name: NSApplication.didChangeScreenParametersNotification, object: nil)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [
                .mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown,
                .keyDown, .keyUp, .flagsChanged,
            ]) { [weak self] event in
                guard let self else { return event }
                self.handle(event)
                return nil
            }
            guard monitor != nil else {
                finish(nil)
                return
            }
            redraw()
            let key = panels[geometry.currentDisplay]
            for panel in panels where panel !== key { panel.orderFrontRegardless() }
            key.delegate = self
            key.makeKeyAndOrderFront(nil)
        }

        @objc private func screensChanged(_ notification: Notification) { finish(nil) }
        func windowDidResignKey(_ notification: Notification) { finish(nil) }

        func finish(_ selection: Selection?) {
            guard let continuation else { return }
            self.continuation = nil
            NotificationCenter.default.removeObserver(self)
            if let monitor { NSEvent.removeMonitor(monitor) }
            if selection != nil, precision.mouse == .relative { alignMouse() }
            for panel in panels {
                panel.delegate = nil
                panel.orderOut(nil)
            }
            NSCursor.unhide()
            active = nil
            continuation.resume(returning: selection)
        }

        private var validSelection: Selection? {
            guard let selection = picker.selection(in: geometry),
                let rect = selection.rect(in: picker.windows), geometry.isCapturable(rect)
            else { return nil }
            return selection
        }

        // Keep the hidden system cursor aligned after relative motion. Quartz uses top-left Y.
        private func alignMouse() {
            precision.mouse = .aligned
            guard let primary = NSScreen.screens.first, geometry.canAlignMouse else { return }
            geometry.alignMouse()
            let cursor = geometry.cursor
            CGWarpMouseCursorPosition(CGPoint(x: cursor.x, y: primary.frame.maxY - cursor.y))
        }

        private func handle(_ event: NSEvent) {
            guard continuation != nil else { return }
            if event.type == .rightMouseDown { return finish(nil) }
            if event.type == .keyDown {
                let cancel = event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "."
                if event.keyCode == 53 || cancel { return finish(nil) }
            }
            let modifiers = event.modifierFlags
            geometry.square = picker.mode == .area && modifiers.contains(.shift)
            let slow = modifiers.contains(.command)
            let realigning = precision.mouse == .relative && !slow && !precision.zoomed
            if realigning { alignMouse() }
            switch event.type {
            case .mouseMoved, .leftMouseDragged, .leftMouseDown, .leftMouseUp:
                if !realigning {
                    let point =
                        event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
                    let motion = event.type == .mouseMoved || event.type == .leftMouseDragged
                    let delta = motion ? CGVector(dx: event.deltaX, dy: event.deltaY) : .zero
                    precision.update(point: point, delta: delta, motion: motion, slow: slow, geometry: &geometry)
                }
                if event.type == .leftMouseDown, geometry.anchor == nil {
                    geometry.anchor = geometry.cursor
                } else if event.type == .leftMouseUp, geometry.anchor != nil {
                    if let validSelection { return finish(validSelection) }
                    geometry.anchor = nil
                    geometry.moving = false
                }
            case .keyDown, .keyUp:
                let pressed = event.type == .keyDown
                let key = event.charactersIgnoringModifiers?.lowercased()
                if event.keyCode == 49 {  // Space
                    if geometry.moving && !pressed && geometry.cursor != geometry.position { alignMouse() }
                    let mode = picker.mode
                    if let next = picker.space(pressed: pressed, isRepeat: event.isARepeat, geometry: &geometry) {
                        return finish(next)
                    }
                    if picker.mode != mode {
                        for panel in panels { panel.setAction(picker.action) }
                    }
                } else if panels[0].frozen && (key == "z" || key == "l" || event.keyCode == precision.zoomKey) {
                    precision.key(key, code: event.keyCode, pressed: pressed, isRepeat: event.isARepeat)
                    if precision.mouse == .relative && !precision.zoomed && !slow { alignMouse() }
                } else if pressed {
                    switch event.keyCode {
                    case 36, 76:  // Return / Enter also supports a keyboard-only selection.
                        if event.isARepeat { return }
                        if let validSelection { return finish(validSelection) }
                        if picker.mode == .area {
                            geometry.moving = false
                            geometry.anchor = geometry.cursor
                        }
                    case 123: nudge(-1, 0)
                    case 124: nudge(1, 0)
                    case 125: nudge(0, -1)
                    case 126: nudge(0, 1)
                    default:
                        switch key {
                        case "a": nudge(-1, 0)
                        case "d": nudge(1, 0)
                        case "s": nudge(0, -1)
                        case "w": nudge(0, 1)
                        default: return
                        }
                    }
                }
            default: break
            }
            if continuation != nil { redraw() }
        }

        private func nudge(_ x: CGFloat, _ y: CGFloat) {
            geometry.nudge(x, y)
            alignMouse()
        }

        private func redraw() {
            let rect = picker.selection(in: geometry)?.rect(in: picker.windows)
            let pixels = rect.map(geometry.pixelSize)
            let current = panels[geometry.currentDisplay]
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for panel in panels {
                panel.update(
                    rect: rect, pixels: pixels, cursor: current === panel ? geometry.crosshair : nil,
                    precision: precision, dragging: geometry.anchor != nil,
                    maximumRows: picker.maximumRows(for: pixels))
            }
            CATransaction.commit()
        }
    }
}

private extension Selector {
    /// Both pickers use the same input and overlay. Only frozen panels own an image.
    @MainActor
    final class Panel: SelectionPanel {
        let display: SelectorGeometry.Display
        let frozen: Bool
        private let safeBounds: CGRect
        private let backdrop = CALayer()
        private let shades = (0..<4).map { _ in CALayer() }
        private let outline = CALayer()
        private let pointer = CALayer()
        private let guides = CALayer()
        private let reticle = CALayer()
        private let hint = CALayer()
        private let shortcuts = CATextLayer()
        private let card = CALayer()
        private let label = CATextLayer()
        private let lens = CALayer()
        private let sample = CALayer()
        private let pixel = CALayer()

        init(screen: NSScreen, image: CGImage?, action: String) {
            let rect = screen.frame
            let bounds = CGRect(origin: .zero, size: rect.size)
            let scale = screen.backingScaleFactor
            safeBounds = CGRect(x: 0, y: 0, width: rect.width, height: rect.height - screen.safeAreaInsets.top)
            frozen = image != nil
            display = SelectorGeometry.Display(
                frame: rect, scaleX: image.map { CGFloat($0.width) / rect.width } ?? scale,
                scaleY: image.map { CGFloat($0.height) / rect.height } ?? scale)
            super.init(on: screen)
            if !frozen {
                isOpaque = false
                backgroundColor = .clear
            }
            level = .screenSaver
            collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
            animationBehavior = .none
            hasShadow = false
            hidesOnDeactivate = false
            isReleasedWhenClosed = false
            isMovable = false
            acceptsMouseMovedEvents = true
            setFrame(rect, display: false)

            let view = NSView(frame: bounds)
            let root = CALayer()
            root.frame = bounds
            root.masksToBounds = true
            if let image {
                backdrop.frame = bounds
                backdrop.contents = image
                backdrop.magnificationFilter = .nearest
                root.addSublayer(backdrop)
            }
            view.layer = root
            view.wantsLayer = true
            view.addTrackingArea(
                NSTrackingArea(
                    rect: .zero,
                    options: [
                        .activeAlways, .inVisibleRect, .mouseMoved, .enabledDuringMouseDrag,
                    ], owner: view))
            contentView = view
            for shade in shades {
                shade.backgroundColor = NSColor.black.cgColor
                root.addSublayer(shade)
            }
            outline.borderColor = mint
            outline.borderWidth = 1 / scale
            root.addSublayer(outline)
            pointer.frame = bounds
            root.addSublayer(pointer)
            pointer.addSublayer(guides)
            pointer.addSublayer(reticle)
            // Translate narrow pre-drawn strips. Keep the centre clear of both the
            // dotted guides and the two-tone crosshair on light and dark backgrounds.
            let cross = CGMutablePath()
            for d: CGFloat in [-1, 1] {
                cross.move(to: CGPoint(x: d * 3, y: 0))
                cross.addLine(to: CGPoint(x: d * 12, y: 0))
                cross.move(to: CGPoint(x: 0, y: d * 3))
                cross.addLine(to: CGPoint(x: 0, y: d * 12))
                for horizontal in [true, false] {
                    let path = CGMutablePath()
                    path.move(to: horizontal ? CGPoint(x: d * 17, y: 0) : CGPoint(x: 0, y: d * 17))
                    path.addLine(
                        to: horizontal ? CGPoint(x: d * bounds.width, y: 0) : CGPoint(x: 0, y: d * bounds.height))
                    let line = CAShapeLayer()
                    let box = path.boundingBox.insetBy(dx: -1, dy: -1)
                    line.bounds = box
                    line.position = CGPoint(x: box.midX, y: box.midY)
                    line.path = path
                    line.contentsScale = scale
                    line.strokeColor = NSColor(white: 1, alpha: 0.8).cgColor
                    line.lineWidth = 1
                    line.lineDashPattern = [2, 4]
                    line.shadowOffset = .zero
                    line.shadowOpacity = 1
                    line.shadowRadius = 0.75
                    guides.addSublayer(line)
                }
            }
            for (color, width) in [(NSColor.black.cgColor, CGFloat(3)), (mint, CGFloat(1.5))] {
                let stroke = CAShapeLayer()
                stroke.bounds = CGRect(x: -15, y: -15, width: 30, height: 30)
                stroke.contentsScale = scale
                stroke.path = cross
                stroke.strokeColor = color
                stroke.lineWidth = width
                stroke.lineCap = .round
                reticle.addSublayer(stroke)
            }

            for text in [label, shortcuts] {
                text.contentsScale = screen.backingScaleFactor
                text.foregroundColor = NSColor.white.cgColor
                text.alignmentMode = .center
                text.fontSize = 12
            }
            setAction(action)
            hint.backgroundColor = graphite
            hint.cornerRadius = 8
            hint.addSublayer(shortcuts)
            pointer.addSublayer(hint)

            card.backgroundColor = graphite
            card.cornerRadius = 10
            card.borderWidth = 1 / screen.backingScaleFactor
            card.borderColor = NSColor(white: 1, alpha: 0.4).cgColor
            card.shadowOpacity = 0.32
            card.shadowRadius = 6
            card.shadowOffset = CGSize(width: 0, height: -2)
            pointer.addSublayer(card)
            label.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
            label.frame = CGRect(x: 0, y: 5, width: 148, height: 16)
            card.addSublayer(label)
            guard let image else { return }
            lens.frame = CGRect(x: 4, y: 26, width: 140, height: 140)
            lens.cornerRadius = 7
            lens.masksToBounds = true
            lens.backgroundColor = NSColor(white: 0.22, alpha: 1).cgColor
            card.addSublayer(lens)
            sample.contents = image
            sample.bounds = bounds
            sample.anchorPoint = .zero
            sample.magnificationFilter = .nearest
            lens.addSublayer(sample)
            // Carry the guides through the lens without tinting the sampled pixel.
            let lines = CGMutablePath()
            for sign: CGFloat in [-1, 1] {
                let x = lens.bounds.midX, y = lens.bounds.midY
                lines.move(to: CGPoint(x: x + sign * 6, y: y))
                lines.addLine(to: CGPoint(x: x + sign * x, y: y))
                lines.move(to: CGPoint(x: x, y: y + sign * 6))
                lines.addLine(to: CGPoint(x: x, y: y + sign * y))
            }
            let grid = CAShapeLayer()
            grid.frame = lens.bounds
            grid.path = lines
            grid.strokeColor = NSColor(white: 0.5, alpha: 0.6).cgColor
            grid.lineWidth = 1
            grid.contentsScale = scale
            lens.addSublayer(grid)
            pixel.borderColor = mint
            pixel.borderWidth = 1
            pixel.shadowOffset = .zero
            pixel.shadowOpacity = 1
            pixel.shadowRadius = 1
            lens.addSublayer(pixel)
        }

        func setAction(_ action: String) {
            let tools = frozen ? "     L Lens     Hold Z 10×" : ""
            let help = action + "     ⌘ Slow     WASD / ↑↓←→ Nudge" + tools
            let font = NSFont.systemFont(ofSize: 12, weight: .medium)
            shortcuts.font = font
            for prompt in [help, action, ""] {
                let text = prompt.isEmpty ? "Esc Cancel" : prompt + "     Esc Cancel"
                let width = ceil((text as NSString).size(withAttributes: [.font: font]).width) + 28
                guard width + 16 <= frame.width else { continue }
                shortcuts.string = text
                shortcuts.frame = CGRect(x: 0, y: 6, width: width, height: 16)
                hint.frame = CGRect(x: floor((frame.width - width) / 2), y: 24, width: width, height: 28)
                break
            }
        }

        func update(
            rect: CGRect?, pixels: CGSize?, cursor: CGPoint?, precision: Precision, dragging: Bool,
            maximumRows: Int?
        ) {
            let bounds = pointer.bounds
            let focus = cursor.map { CGPoint(x: $0.x - frame.minX, y: $0.y - frame.minY) }
            let transform = SelectorLayout.zoom(in: bounds, focus: precision.zoomed ? focus : nil)
            if frozen { backdrop.frame = bounds.applying(transform) }
            let local = rect?.offsetBy(dx: -frame.minX, dy: -frame.minY).applying(transform)
            let visible = local?.intersection(bounds) ?? .null
            outline.isHidden = visible.isEmpty
            // A very thin live veil keeps even an empty panel hit-testable.
            let shadeOpacity: Float = rect == nil || rect?.isEmpty == true ? (frozen ? 0 : 0.02) : 0.34
            for shade in shades { shade.opacity = shadeOpacity }
            if visible.isEmpty {
                shades[0].frame = bounds
                for shade in shades.dropFirst() { shade.isHidden = true }
            } else if let local {
                // Put the border outside the pixels being captured. Clip past the screen
                // edge, so a spanning selection never gains an internal border at a seam.
                let line = outline.borderWidth
                outline.frame = local.insetBy(dx: -line, dy: -line).intersection(bounds.insetBy(dx: -2, dy: -2))
                for shade in shades { shade.isHidden = false }
                shades[0].frame = CGRect(x: 0, y: 0, width: bounds.width, height: visible.minY)
                shades[1].frame = CGRect(
                    x: 0, y: visible.maxY, width: bounds.width,
                    height: bounds.height - visible.maxY)
                shades[2].frame = CGRect(x: 0, y: visible.minY, width: visible.minX, height: visible.height)
                shades[3].frame = CGRect(
                    x: visible.maxX, y: visible.minY,
                    width: bounds.width - visible.maxX, height: visible.height)
            }
            pointer.isHidden = cursor == nil
            guard let cursor, let focus else { return }
            let p = focus.applying(transform)
            guides.position = p
            guides.isHidden = dragging
            reticle.position = p
            let index = display.sample(at: cursor, selection: dragging && rect?.isEmpty == false ? rect : nil)
            var text =
                pixels.map { "\(Int($0.width)) × \(Int($0.height)) px" }
                ?? "\(Int(index.x)), \(Int(index.y)) px"
            if let maximumRows { text += "\nMax \(maximumRows) rows" }
            label.string = text
            let extra: CGFloat = maximumRows == nil ? 0 : 18
            label.frame.size.height = 16 + extra
            func placement(lensHeight: CGFloat) -> CGRect? {
                SelectorLayout.card(
                    in: safeBounds, cursor: p,
                    size: CGSize(width: label.bounds.width, height: 28 + extra + lensHeight),
                    avoiding: visible)
            }
            let enlarged = precision.showsLens ? placement(lensHeight: lens.bounds.height + 2) : nil
            let placed = enlarged ?? placement(lensHeight: 0)
            card.isHidden = placed == nil
            if let placed { card.frame = placed }
            lens.isHidden = enlarged == nil
            if enlarged != nil {
                lens.frame.origin.y = 26 + extra
                let magnification: CGFloat = 4
                let w = magnification / display.scaleX, h = magnification / display.scaleY
                let center = CGPoint(x: lens.bounds.midX, y: lens.bounds.midY)
                sample.setAffineTransform(CGAffineTransform(scaleX: magnification, y: magnification))
                sample.position = CGPoint(
                    x: center.x - (index.x + 0.5) * w,
                    y: center.y - bounds.height * magnification + (index.y + 0.5) * h)
                pixel.frame = CGRect(
                    x: center.x - w / 2 - 1, y: center.y - h / 2 - 1,
                    width: w + 2, height: h + 2)
            }

            hint.isHidden = true
            guard !dragging, !precision.zoomed else { return }
            for y in [CGFloat(24), safeBounds.maxY - hint.bounds.height - 24] {
                hint.frame.origin.y = y
                guard safeBounds.contains(hint.frame), !hint.frame.insetBy(dx: -20, dy: -20).contains(p),
                    placed?.intersects(hint.frame.insetBy(dx: -6, dy: -6)) != true
                else { continue }
                hint.isHidden = false
                break
            }
        }
    }
}

enum SelectorLayout {
    static let zoomFactor: CGFloat = 10

    /// Zoom only the active panel. Pin the viewport to the source edges so it
    /// never exposes empty space. Overlay text and pointer strokes stay at 1×.
    static func zoom(in bounds: CGRect, focus: CGPoint?) -> CGAffineTransform {
        guard let focus else { return .identity }
        let scale = zoomFactor
        let x = min(bounds.minX * (1 - scale), max(bounds.maxX * (1 - scale), bounds.midX - focus.x * scale))
        let y = min(bounds.minY * (1 - scale), max(bounds.maxY * (1 - scale), bounds.midY - focus.y * scale))
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: x, ty: y)
    }

    /// Try the outward quadrant first. Near edges use any remaining strip of
    /// unselected desktop before covering the capture, and never cover the pointer.
    static func card(in bounds: CGRect, cursor p: CGPoint, size: CGSize, avoiding rect: CGRect) -> CGRect? {
        let safe = bounds.insetBy(dx: 6, dy: 6)
        guard size.width <= safe.width, size.height <= safe.height else { return nil }
        let gap: CGFloat = 20
        let pointer = CGRect(origin: p, size: .zero).insetBy(dx: -gap, dy: -gap)
        let left = p.x - gap - size.width, right = p.x + gap
        let bottom = p.y - gap - size.height, top = p.y + gap
        let preferLeft = right + size.width > safe.maxX || (!rect.isEmpty && p.x < rect.midX && left >= safe.minX)
        let preferTop = bottom < safe.minY || (!rect.isEmpty && p.y > rect.midY && top + size.height <= safe.maxY)
        let xs = preferLeft ? [left, right] : [right, left]
        let ys = preferTop ? [top, bottom] : [bottom, top]
        var best: CGRect?
        var overlap = CGFloat.infinity
        func consider(_ x: CGFloat, _ y: CGFloat) {
            let candidate = CGRect(
                x: max(safe.minX, min(x, safe.maxX - size.width)),
                y: max(safe.minY, min(y, safe.maxY - size.height)),
                width: size.width, height: size.height)
            guard !candidate.intersects(pointer) else { return }
            let cut = candidate.intersection(rect)
            let area = cut.isEmpty ? 0 : cut.width * cut.height
            if area < overlap {
                best = candidate
                overlap = area
            }
        }
        for x in xs {
            for y in ys {
                consider(x, y)
                if overlap == 0 { return best }
            }
        }
        if !rect.isEmpty {
            consider(xs[0], rect.minY - size.height - 6)
            consider(xs[0], rect.maxY + 6)
            consider(rect.minX - size.width - 6, ys[0])
            consider(rect.maxX + 6, ys[0])
        }
        return best
    }
}

/// Shared by the frozen and live selectors. All positions are global AppKit points.
struct SelectorGeometry {
    struct Display {
        let frame: CGRect
        let scaleX: CGFloat
        let scaleY: CGFloat

        func snap(_ point: CGPoint) -> CGPoint {
            let p = frame.clamping(point)
            return CGPoint(
                x: frame.minX + ((p.x - frame.minX) * scaleX).rounded() / scaleX,
                y: frame.minY + ((p.y - frame.minY) * scaleY).rounded() / scaleY)
        }

        /// Top-left pixel indices, including the last real pixel at the outer display edges.
        /// When dragging, inspect the pixel just inside the chosen boundary.
        func sample(at point: CGPoint, selection: CGRect?) -> CGPoint {
            func index(_ value: CGFloat, trailing: Bool, extent: CGFloat) -> CGFloat {
                // Subtracting a distant screen origin can leave a snapped coordinate
                // a few ulps short of a boundary. Retain real fractional corners.
                let pixel = abs(value - value.rounded()) < 0.000001 ? value.rounded() : value
                return min(max(trailing ? ceil(pixel) - 1 : floor(pixel), 0), extent.rounded() - 1)
            }
            return CGPoint(
                x: index(
                    (point.x - frame.minX) * scaleX, trailing: point.x == selection?.maxX,
                    extent: frame.width * scaleX),
                y: index(
                    (frame.maxY - point.y) * scaleY, trailing: point.y == selection?.minY,
                    extent: frame.height * scaleY))
        }
    }

    private let displays: [Display]
    private let desktop: CGRect
    // During a Space drag the mouse can be far from the constrained corner.
    private(set) var position: CGPoint
    private(set) var cursor: CGPoint = .zero
    var anchor: CGPoint?
    var square = false
    var moving = false {
        willSet {
            // Space picks up the actual square, even when Shift is released before
            // the first movement or the unconstrained mouse is far from the corner.
            if newValue && !moving { cursor = corner }
        }
    }

    init(displays: [Display], position: CGPoint) {
        precondition(!displays.isEmpty)
        self.displays = displays
        desktop = displays.reduce(CGRect.null) { $0.union($1.frame) }
        self.position = position
        move(to: position)
    }

    private func displayIndex(at point: CGPoint) -> Int {
        if let hit = displays.firstIndex(where: { $0.frame.contains(point) }) { return hit }
        // Outer edges and gaps between staggered displays still need a panel.
        return displays.indices.min {
            displays[$0].frame.distance(to: point) < displays[$1].frame.distance(to: point)
        }!
    }

    private var corner: CGPoint {
        guard square, !moving, let anchor, let rect = selection else { return cursor }
        return CGPoint(
            x: anchor.x == rect.minX ? rect.maxX : rect.minX,
            y: anchor.y == rect.minY ? rect.maxY : rect.minY)
    }

    var currentDisplay: Int {
        let p = corner
        // At a seam the display just inside the active corner owns the lens.
        if let rect = selection, !rect.isEmpty,
            let index = displays.firstIndex(where: {
                $0.frame.distance(to: p) == 0 && !$0.frame.intersection(rect).isEmpty
            })
        {
            return index
        }
        return displayIndex(at: p)
    }

    // A constrained corner can be in the gap between staggered displays.
    // Keep the readout on-screen without changing the global capture rectangle.
    var crosshair: CGPoint { displays[currentDisplay].frame.clamping(corner) }
    var canAlignMouse: Bool { displays.contains { $0.frame.distance(to: cursor) == 0 } }

    func isCapturable(_ rect: CGRect) -> Bool {
        !rect.isEmpty && displays.contains { !$0.frame.intersection(rect).isEmpty }
    }

    var selection: CGRect? {
        guard let anchor else { return nil }
        return desktop.region(from: anchor, to: cursor, square: square && !moving)
    }

    func pixelSize(_ rect: CGRect) -> CGSize {
        // Match Grab.composite, including fractional origins and transparent desktop gaps.
        let scale =
            displays.lazy.filter { !$0.frame.intersection(rect).isEmpty }
            .map(\.scaleX).max() ?? displays[currentDisplay].scaleX
        let pixels = rect.applying(CGAffineTransform(scaleX: scale, y: scale))
        if rect.isEmpty {
            return CGSize(width: pixels.width.rounded(), height: pixels.height.rounded())
        }
        return pixels.integral.size
    }

    mutating func alignMouse() {
        position = cursor
    }

    mutating func move(to point: CGPoint) {
        let display = displays[displayIndex(at: point)]
        let previous = moving ? displays[displayIndex(at: position)].snap(position) : cursor
        position = display.frame.clamping(point)
        update(from: previous, to: display.snap(position))
    }

    mutating func nudge(_ x: CGFloat, _ y: CGFloat) {
        // At a seam, take one pixel on the side we are entering. A half-point
        // step into a 1× display can otherwise round straight back to the seam.
        let start = corner
        let source = displays[currentDisplay]
        let probe = CGPoint(
            x: start.x + x / (2 * source.scaleX),
            y: start.y + y / (2 * source.scaleY))
        let target = displays[displayIndex(at: probe)]
        var next = CGPoint(x: start.x + x / target.scaleX, y: start.y + y / target.scaleY)
        if square, !moving, let anchor, start != anchor {
            // Shrinking either side must shrink the square. Otherwise the unchanged
            // axis wins the max-distance constraint and the nudge appears to do nothing.
            let side = x != 0 ? abs(next.x - anchor.x) : abs(next.y - anchor.y)
            if x == 0 { next.x = anchor.x + (start.x < anchor.x ? -side : side) }
            if y == 0 { next.y = anchor.y + (start.y < anchor.y ? -side : side) }
        }
        // A translated corner can be between pixels on the new display.
        // Snapping it again would also move the axis we didn't nudge.
        let destination = moving && selection?.isEmpty == false ? next : target.snap(next)
        update(from: start, to: destination)
    }

    private mutating func update(from previous: CGPoint, to next: CGPoint) {
        guard moving, let anchor, let rect = selection else {
            cursor = next
            return
        }
        let shifted = desktop.translating(rect, from: previous, to: next)
        guard shifted.isEmpty || isCapturable(shifted) else { return }
        // Translate the actual corners. Reusing the unconstrained drag endpoint
        // would let a square grow as soon as it moved away from a desktop edge.
        let left = anchor.x == rect.minX, bottom = anchor.y == rect.minY
        self.anchor = CGPoint(x: left ? shifted.minX : shifted.maxX, y: bottom ? shifted.minY : shifted.maxY)
        cursor = CGPoint(x: left ? shifted.maxX : shifted.minX, y: bottom ? shifted.maxY : shifted.minY)
    }
}

private extension CGRect {
    func region(from anchor: CGPoint, to p: CGPoint, square: Bool) -> CGRect {
        var dx = p.x - anchor.x
        var dy = p.y - anchor.y
        if square {
            let left = dx < 0 || (dx == 0 && anchor.x == maxX)
            let down = dy < 0 || (dy == 0 && anchor.y == maxY)
            let side = min(
                max(abs(dx), abs(dy)),
                left ? anchor.x - minX : maxX - anchor.x,
                down ? anchor.y - minY : maxY - anchor.y)
            dx = left ? -side : side
            dy = down ? -side : side
        }
        return CGRect(origin: anchor, size: CGSize(width: dx, height: dy)).standardized
    }

    func translating(_ rect: CGRect, from old: CGPoint, to new: CGPoint) -> CGRect {
        let dx = min(max(new.x - old.x, minX - rect.minX), maxX - rect.maxX)
        let dy = min(max(new.y - old.y, minY - rect.minY), maxY - rect.maxY)
        return rect.offsetBy(dx: dx, dy: dy)
    }

    func clamping(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(max(minX, p.x), maxX), y: min(max(minY, p.y), maxY))
    }

    func distance(to p: CGPoint) -> CGFloat {
        let q = clamping(p)
        return hypot(q.x - p.x, q.y - p.y)
    }
}
