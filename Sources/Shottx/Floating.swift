import AppKit

@MainActor
enum Floating {
    typealias Completion = @MainActor (Result<Void, Error>) -> Void
    typealias Action = @MainActor (String, CGImage, @escaping Completion) -> Void

    private static var panels: [FloatingPanel] = []

    fileprivate static func synchronous(_ action: @escaping (String) -> Void) -> Action {
        { id, _, complete in
            action(id)
            complete(.success(()))
        }
    }

    @discardableResult
    static func show(
        _ image: CGImage, scale: CGFloat, thumbnail: Bool, autoHide: Bool,
        action: @escaping (String) -> Void
    ) -> FloatingPanel? {
        show(image, scale: scale, thumbnail: thumbnail, autoHide: autoHide, perform: synchronous(action))
    }

    @discardableResult
    static func show(
        _ image: CGImage, scale: CGFloat, thumbnail: Bool, autoHide: Bool,
        perform: @escaping Action
    ) -> FloatingPanel? {
        guard let screen = DisplayPlacement.destination else { return nil }
        let area = screen.visibleFrame.insetBy(dx: 16, dy: 16)
        let panel = FloatingPanel(image, scale: scale, thumbnail: thumbnail, perform: perform)
        let siblings = panels.filter { $0.thumbnail == thumbnail && area.intersects($0.frame) }
        panel.place(in: area, alongside: siblings)
        panels.append(panel)
        present(panel)
        if thumbnail && autoHide { panel.dismissOnOutsideClick() }
        return panel
    }

    private static func present(_ panel: FloatingPanel) {
        if DisplayPlacement.constrained {
            DisplayPlacement.present(panel, activate: false)
        } else {
            panel.orderFrontRegardless()
        }
    }

    static func withPreviewsHidden<T>(
        in currentPanels: @MainActor () -> [FloatingPanel] = { panels },
        _ capture: @MainActor (_ hidPreviews: Bool) async throws -> T
    ) async rethrows -> T {
        let id = UUID()
        var hidPreviews = false
        for panel in currentPanels() where panel.thumbnail && panel.isVisible {
            panel.hiddenForCapture = id
            // A fade-out could leave part of the thumbnail in the first frame.
            let animation = panel.animationBehavior
            panel.animationBehavior = .none
            panel.orderOut(nil)
            panel.animationBehavior = animation
            hidPreviews = true
        }
        defer {
            // A save or explicit close can remove a preview while the picker is open.
            // Only restore panels still registered from this capture.
            for panel in currentPanels() where panel.hiddenForCapture == id {
                panel.hiddenForCapture = nil
                if !panel.isVisible { present(panel) }
            }
        }
        return try await capture(hidPreviews)
    }

    static func closePins() {
        for panel in panels where !panel.thumbnail { panel.close() }
    }

    static func closeAll() {
        panels.forEach { $0.close() }
    }

    fileprivate static func forget(_ panel: FloatingPanel) {
        panels.removeAll { $0 === panel }
    }
}

@MainActor
class FloatingPanel: NSPanel {
    let thumbnail: Bool
    private let action: Floating.Action
    private let canvas: FloatingCanvas
    fileprivate let natural: NSSize
    private(set) var zoom: CGFloat = 1
    private(set) var collapsed = false
    private var monitors: [Any] = []
    private var menuOpen = false
    private var pendingAction: UUID?
    fileprivate var hiddenForCapture: UUID?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    convenience init(_ image: CGImage, scale: CGFloat, thumbnail: Bool, action: @escaping (String) -> Void) {
        self.init(image, scale: scale, thumbnail: thumbnail, perform: Floating.synchronous(action))
    }

    init(_ image: CGImage, scale: CGFloat, thumbnail: Bool, perform: @escaping Floating.Action) {
        self.thumbnail = thumbnail
        self.action = perform
        let density = scale.isFinite && scale > 0 ? scale : 1
        natural = NSSize(width: CGFloat(image.width) / density, height: CGFloat(image.height) / density)
        canvas = FloatingCanvas(image, thumbnail: thumbnail)
        super.init(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        title = thumbnail ? "Screenshot Preview" : "Pinned Screenshot"
        isReleasedWhenClosed = false
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        appearance = NSAppearance(named: .darkAqua)
        contentView = canvas
        canvas.installControls(target: self)
        autorecalculatesKeyViewLoop = true
        makeFirstResponder(canvas)
    }

    override func becomeKey() {
        super.becomeKey()
        canvas.updateControls()
    }

    override func resignKey() {
        super.resignKey()
        canvas.updateControls()
    }

    fileprivate func place(in area: NSRect, alongside others: [FloatingPanel]) {
        var rect: NSRect
        if thumbnail {
            let height = min(164, max(84, (240 * natural.height / natural.width).rounded())) + 38
            rect = NSRect(x: area.maxX - 240, y: area.minY, width: 240, height: height)
            // Fill from the bottom right, reusing gaps left by dismissed previews.
            while let other = others.first(where: { $0.frame.intersects(rect) }) {
                rect.origin.y = other.frame.maxY + 10
                if rect.maxY > area.maxY {
                    rect.origin.y = area.minY
                    rect.origin.x -= rect.width + 10
                    if rect.minX < area.minX {
                        rect.origin.x = area.maxX - rect.width
                        break
                    }
                }
            }
        } else {
            zoom = min(1, 0.8 * fit(in: area))
            let size = pinSize
            let offset = CGFloat(others.count % 7) * 24
            rect = NSRect(
                x: min(area.maxX - size.width, area.midX - size.width / 2 + offset),
                y: max(area.minY, area.midY - size.height / 2 - offset),
                width: size.width, height: size.height)
        }
        // Rounding the whole rect outwards can enlarge a 1:1 pin by a point.
        rect.origin = NSPoint(x: rect.minX.rounded(), y: rect.minY.rounded())
        setFrame(rect, display: true)
    }

    fileprivate func dismissOnOutsideClick() {
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let local = NSEvent.addLocalMonitorForEvents(
            matching: clicks,
            handler: { [weak self] event in
                if event.window !== self { self?.outsideClick(modalWindow: NSApp.modalWindow) }
                return event
            })
        {
            monitors.append(local)
        }
        if let global = NSEvent.addGlobalMonitorForEvents(
            matching: clicks,
            handler: { [weak self] _ in self?.outsideClick(modalWindow: NSApp.modalWindow) })
        {
            monitors.append(global)
        }
    }

    func outsideClick(modalWindow: NSWindow?) {
        // Selection and scrolling clicks belong to the capture while we're hidden.
        guard hiddenForCapture == nil, !menuOpen, modalWindow == nil else { return }
        dismissPreviewIfIdle()
    }

    fileprivate func dismissPreviewIfIdle() {
        if thumbnail && pendingAction == nil { close() }
    }

    override func close() {
        hiddenForCapture = nil
        pendingAction = nil
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        super.close()
        Floating.forget(self)
    }

    // The image keeps its aspect ratio even when an unusually narrow capture
    // needs a little extra space around it for the controls.
    private var pinSize: NSSize {
        if collapsed { return NSSize(width: canvas.compactWidth, height: 38) }
        return NSSize(
            width: max(canvas.pinToolbarWidth + 16, (natural.width * zoom).rounded()),
            height: max(48, (natural.height * zoom).rounded()))
    }

    private func fit(in area: NSRect) -> CGFloat {
        min(area.width / natural.width, area.height / natural.height)
    }

    private var workArea: NSRect { screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? frame }

    private func resize(around anchor: NSPoint, from original: NSRect) {
        let size = pinSize
        let origin = NSPoint(
            x: (original.minX + (original.width - size.width) * anchor.x).rounded(),
            y: (original.minY + (original.height - size.height) * anchor.y).rounded())
        let next = NSRect(origin: origin, size: size)
        if frame != next { setFrame(next, display: true) }
    }

    fileprivate func zoomTo(_ value: CGFloat, anchor: NSPoint = NSPoint(x: 0.5, y: 0.5), from rect: NSRect? = nil) {
        guard !thumbnail, !collapsed else { return }
        let minimum = min(1, min(108 / natural.width, 48 / natural.height))
        zoom = min(32, 2 * fit(in: workArea), max(minimum, value))
        resize(around: anchor, from: rect ?? frame)
        canvas.showValue("\(Int((zoom * 100).rounded()))%")
    }

    fileprivate func resizeFromEdge(_ edge: NSPoint, delta: NSPoint, initial: NSRect, initialZoom: CGFloat) {
        let dx = delta.x * edge.x, dy = delta.y * edge.y
        let width = edge.x == 0 ? 0 : natural.width
        let height = edge.y == 0 ? 0 : natural.height
        let change = (dx * width + dy * height) / (width * width + height * height)
        zoomTo(initialZoom + change, anchor: NSPoint(x: (1 - edge.x) / 2, y: (1 - edge.y) / 2), from: initial)
    }

    fileprivate func changeOpacity(_ change: CGFloat) {
        guard !thumbnail else { return }
        alphaValue = min(1, max(0.2, alphaValue + change))
        canvas.showValue("\(Int((alphaValue * 100).rounded()))% opacity")
    }

    private func toggleCollapse() {
        collapsed.toggle()
        canvas.updateCollapseButton(collapsed)
        // Keep the top-right controls under the pointer across both sizes.
        resize(around: NSPoint(x: 1, y: 1), from: frame)
        invalidateCursorRects(for: canvas)
        let area = workArea
        setFrameTopLeftPoint(
            NSPoint(
                x: max(area.minX, min(frame.minX, area.maxX - frame.width)),
                y: min(area.maxY, max(frame.maxY, area.minY + frame.height))))
    }

    @objc fileprivate func buttonPressed(_ button: NSButton) {
        if let id = button.identifier?.rawValue {
            if id == "more" {
                showMenu(at: NSPoint(x: button.bounds.minX, y: button.bounds.minY), in: button)
            } else {
                performAction(id)
            }
        }
    }

    @objc private func menuSelected(_ item: NSMenuItem) {
        if let id = item.representedObject as? String { performAction(id) }
    }

    fileprivate func performAction(_ id: String) {
        switch id {
        case "close": close()
        case "collapse": toggleCollapse()
        case "zoomIn": zoomTo(zoom * 1.2)
        case "zoomOut": zoomTo(zoom / 1.2)
        case "reset": zoomTo(1)
        case "half": zoomTo(0.5)
        case "double": zoomTo(2)
        case "dim": changeOpacity(-0.1)
        case "brighten": changeOpacity(0.1)
        case "opaque": changeOpacity(1)
        case "copy" where thumbnail, "ocr" where thumbnail, "pin", "save", "saveAs":
            guard pendingAction == nil else { return }
            // The preview may hold the only copy. Protect it before dispatch, even for synchronous callbacks.
            let attempt = UUID()
            pendingAction = attempt
            action(id, canvas.image) { [weak self] result in
                guard let self, pendingAction == attempt else { return }
                pendingAction = nil
                if case .success = result, thumbnail, id != "saveAs" { close() }
            }
        default:
            if id != "upload" { dismissPreviewIfIdle() }
            action(id, canvas.image) { _ in }
        }
    }

    func actionMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ label: String, _ id: String, _ key: String = "", _ flags: NSEvent.ModifierFlags = .command) {
            let item = menu.addItem(
                withTitle: label, action: #selector(menuSelected),
                keyEquivalent: flags.contains(.shift) ? key.uppercased() : key)
            item.target = self
            item.representedObject = id
            item.keyEquivalentModifierMask = flags
        }
        add("Edit", "edit", "\r", [])
        add("Copy", "copy", "c")
        add("Save", "save", "s")
        add("Save As…", "saveAs", "s", [.command, .shift])
        add("Recognize Text", "ocr", "o")
        add("Upload", "upload", "e")
        menu.addItem(.separator())
        if thumbnail {
            add("Pin", "pin", "p")
        } else {
            add(collapsed ? "Expand" : "Collapse", "collapse", " ", [])
            if !collapsed {
                add("Zoom In", "zoomIn", "+")
                add("Zoom Out", "zoomOut", "-")
                add("50%", "half")
                add("100%", "reset", "0")
                add("200%", "double")
            }
            add("Decrease Opacity", "dim", "[")
            add("Increase Opacity", "brighten", "]")
            add("Full Opacity", "opaque")
            menu.addItem(.separator())
            menu.addItem(withTitle: "Option-scroll for opacity", action: nil, keyEquivalent: "")
            menu.addItem(withTitle: "Option-drag to export PNG", action: nil, keyEquivalent: "")
            menu.addItem(.separator())
        }
        add("Close", "close", "w")
        return menu
    }

    fileprivate func showMenu(at point: NSPoint, in view: NSView) {
        menuOpen = true
        defer { menuOpen = false }
        actionMenu().popUp(positioning: nil, at: point, in: view)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if flags == [.command, .shift], key == "s" {
            performAction("saveAs")
            return true
        }
        if flags == .command || (flags == [.command, .shift] && key == "+") {
            switch key {
            case "w": close()
            case "c": performAction("copy")
            case "s": performAction("save")
            case "o", "t": performAction("ocr")
            case "e", "u": performAction("upload")
            case "p" where thumbnail: performAction("pin")
            case "=", "+": performAction("zoomIn")
            case "-": performAction("zoomOut")
            case "0": performAction("reset")
            case "[": performAction("dim")
            case "]": performAction("brighten")
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else {
            super.keyDown(with: event)
            return
        }
        let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
        switch event.keyCode {
        case 53: close()
        case 36, 76: performAction("edit")
        case 49: performAction(thumbnail ? "edit" : "collapse")
        case 123: setFrameOrigin(NSPoint(x: frame.minX - step, y: frame.minY))
        case 124: setFrameOrigin(NSPoint(x: frame.minX + step, y: frame.minY))
        case 125: setFrameOrigin(NSPoint(x: frame.minX, y: frame.minY - step))
        case 126: setFrameOrigin(NSPoint(x: frame.minX, y: frame.minY + step))
        default: super.keyDown(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) { close() }
}

@MainActor
private final class FloatingButton: NSButton {
    private let id: String

    init(_ id: String, _ symbol: String, _ label: String, target: FloatingPanel) {
        self.id = id
        super.init(frame: .zero)
        self.target = target
        action = #selector(FloatingPanel.buttonPressed)
        identifier = NSUserInterfaceItemIdentifier(id)
        // AppKit applies contentTintColor to borderless buttons only.
        isBordered = false
        imagePosition = .imageOnly
        focusRingType = .exterior
        wantsLayer = true
        layer?.cornerRadius = 6
        setIcon(symbol, label)
        setHover(false)
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited],
                owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func setIcon(_ symbol: String, _ label: String) {
        image =
            ToolbarIcon(rawValue: id)?.image(description: label)
            ?? NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
        toolTip = label
        setAccessibilityLabel(label)
    }

    private func setHover(_ inside: Bool) {
        let mint = FloatingCanvas.mint
        layer?.backgroundColor = inside ? mint.cgColor : nil
        contentTintColor = inside ? .black : (id == "edit" ? mint : .white)
    }

    override func mouseEntered(with event: NSEvent) { setHover(true) }
    override func mouseExited(with event: NSEvent) { setHover(false) }

    override func viewDidHide() {
        super.viewDidHide()
        setHover(false)
    }
}

@MainActor
private final class FloatingCanvas: NSView {
    let image: CGImage
    private let thumbnail: Bool
    private var panel: FloatingPanel? { window as? FloatingPanel }
    private let picture = CALayer()
    private let toolbar = NSView()
    private let readout = NSTextField(labelWithString: "")
    private var compactReadoutWidth: CGFloat = 96
    var pinToolbarWidth: CGFloat { 10 + 27 * CGFloat(toolbar.subviews.count) }
    var compactWidth: CGFloat { 42 + compactReadoutWidth + pinToolbarWidth + 4 }
    private var collapseButton: FloatingButton?
    private var hovering = false
    private var value: String?
    private var exportStart: NSPoint?
    private var resizeStart: (edge: NSPoint, mouse: NSPoint, frame: NSRect, zoom: CGFloat)?

    static let mint = NSColor(srgbRed: 79 / 255, green: 226 / 255, blue: 187 / 255, alpha: 1)
    private static let chrome = NSColor(srgbRed: 20 / 255, green: 23 / 255, blue: 28 / 255, alpha: 0.94)

    init(_ image: CGImage, thumbnail: Bool) {
        self.image = image
        self.thumbnail = thumbnail
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 29 / 255, green: 32 / 255, blue: 38 / 255, alpha: 1).cgColor
        layer?.cornerRadius = thumbnail ? 12 : 5
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.23).cgColor
        picture.contents = image
        picture.contentsGravity = .resizeAspect
        picture.magnificationFilter = .nearest
        layer?.addSublayer(picture)

        toolbar.wantsLayer = true
        toolbar.layer?.cornerRadius = thumbnail ? 0 : 8
        toolbar.layer?.backgroundColor = Self.chrome.cgColor
        toolbar.isHidden = !thumbnail
        addSubview(toolbar)
        readout.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        readout.textColor = Self.mint
        readout.alignment = .center
        readout.wantsLayer = true
        readout.layer?.cornerRadius = 5
        readout.isHidden = true
        addSubview(readout)

        let help =
            thumbnail
            ? "Click to edit or drag to export a PNG."
            : "Drag to move, double-click to collapse, scroll to zoom, Option-scroll for opacity, Option-drag to export."
        setAccessibilityLabel("Screenshot, \(image.width) by \(image.height) pixels")
        setAccessibilityHelp(help)
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited],
                owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func installControls(target: FloatingPanel) {
        func button(_ id: String, _ symbol: String, _ label: String) -> FloatingButton {
            let control = FloatingButton(id, symbol, label, target: target)
            toolbar.addSubview(control)
            return control
        }
        _ = button("edit", "pencil", "Edit (Return)")
        _ = button("copy", "doc.on.doc", "Copy (⌘C)")
        if thumbnail {
            _ = button("save", "square.and.arrow.down", "Save (⌘S)")
            _ = button("ocr", "text.viewfinder", "Recognize Text (⌘O)")
            _ = button("pin", "pin", "Pin (⌘P)")
            _ = button("upload", "icloud.and.arrow.up", "Upload (⌘E)")
        } else {
            collapseButton = button("collapse", "arrow.down.right.and.arrow.up.left", "Collapse (Space)")
        }
        _ = button("more", "ellipsis.circle", "More Actions")
        _ = button("close", "xmark", "Close (Escape)")
        updateControls()
        compactReadoutWidth = max(compactReadoutWidth, ceil(readout.intrinsicContentSize.width))
    }

    func updateCollapseButton(_ compact: Bool) {
        let label = compact ? "Expand" : "Collapse"
        let symbol = compact ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left"
        collapseButton?.setIcon(symbol, "\(label) (Space)")
        updateControls()
    }

    func updateControls() {
        let compact = panel?.collapsed == true
        let hidden = !(thumbnail || compact || hovering || window?.isKeyWindow == true)
        if toolbar.isHidden != hidden {
            toolbar.isHidden = hidden
            window?.invalidateCursorRects(for: self)
        }
        readout.isHidden = !(compact || value != nil)
        readout.stringValue = value ?? "\(image.width) × \(image.height)"
        readout.layer?.backgroundColor = compact ? nil : Self.chrome.cgColor
        needsLayout = true
    }

    func showValue(_ text: String) {
        if value != text {
            value = text
            updateControls()
        }
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(clearValue), object: nil)
        perform(#selector(clearValue), with: nil, afterDelay: 0.9, inModes: [.common])
    }

    @objc private func clearValue() {
        value = nil
        updateControls()
    }

    override func layout() {
        super.layout()
        guard let panel, !bounds.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if thumbnail {
            toolbar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 38)
            picture.frame = NSRect(x: 0, y: 38, width: bounds.width, height: max(0, bounds.height - 38))
        } else if panel.collapsed {
            toolbar.frame = NSRect(x: bounds.maxX - pinToolbarWidth - 4, y: 3, width: pinToolbarWidth, height: 32)
            picture.frame = NSRect(x: 7, y: 6, width: 32, height: 26)
            readout.frame = NSRect(x: 39, y: 11, width: compactReadoutWidth, height: 16)
        } else {
            toolbar.frame = NSRect(
                x: bounds.maxX - pinToolbarWidth - 8, y: bounds.maxY - 40, width: pinToolbarWidth, height: 32)
            let w = min(bounds.width, panel.natural.width * panel.zoom)
            let h = min(bounds.height, panel.natural.height * panel.zoom)
            picture.frame = NSRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
            let width = min(bounds.width - 12, readout.intrinsicContentSize.width + 14)
            readout.frame = NSRect(x: 6, y: 6, width: width, height: 18)
            readout.isHidden = value == nil || (!toolbar.isHidden && readout.frame.intersects(toolbar.frame))
        }
        let spacing = (toolbar.bounds.width - 10) / CGFloat(max(1, toolbar.subviews.count))
        for (index, button) in toolbar.subviews.enumerated() {
            let left = (5 + CGFloat(index) * spacing).rounded()
            let right = (5 + CGFloat(index + 1) * spacing).rounded()
            button.frame = NSRect(
                x: left, y: toolbar.bounds.midY - 14, width: right - left, height: 28)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let view = super.hitTest(point) else { return nil }
        return view is NSButton ? view : self
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        layer?.borderColor = Self.mint.cgColor
        updateControls()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        layer?.borderColor = NSColor.white.withAlphaComponent(0.23).cgColor
        updateControls()
    }

    private let grip: CGFloat = 6
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: thumbnail ? .dragCopy : .openHand)
        if !thumbnail, panel?.collapsed == false {
            for x in [bounds.minX, bounds.maxX - grip] {
                addCursorRect(NSRect(x: x, y: 0, width: grip, height: bounds.height), cursor: .resizeLeftRight)
            }
            for y in [bounds.minY, bounds.maxY - grip] {
                addCursorRect(NSRect(x: 0, y: y, width: bounds.width, height: grip), cursor: .resizeUpDown)
            }
        }
        if !toolbar.isHidden { addCursorRect(toolbar.frame, cursor: .arrow) }
    }

    override func mouseDown(with event: NSEvent) {
        guard let panel else { return }
        resizeStart = nil
        exportStart = nil
        if event.modifierFlags.contains(.control) {
            rightMouseDown(with: event)
            return
        }
        let p = convert(event.locationInWindow, from: nil)
        // A near miss in the preview footer shouldn't open or export the image.
        if thumbnail && !picture.frame.contains(p) { return }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(self)
        if thumbnail || event.modifierFlags.contains(.option) {
            exportStart = p
            return
        }
        if event.clickCount == 2 {
            panel.performAction("collapse")
            return
        }
        let edge = NSPoint(
            x: p.x < grip ? -1 : (p.x > bounds.maxX - grip ? 1 : 0),
            y: p.y < grip ? -1 : (p.y > bounds.maxY - grip ? 1 : 0))
        if !panel.collapsed, edge != .zero {
            resizeStart = (edge, NSEvent.mouseLocation, panel.frame, panel.zoom)
        } else {
            panel.performDrag(with: event)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if let start = resizeStart {
            let mouse = NSEvent.mouseLocation
            let delta = NSPoint(x: mouse.x - start.mouse.x, y: mouse.y - start.mouse.y)
            panel?.resizeFromEdge(start.edge, delta: delta, initial: start.frame, initialZoom: start.zoom)
        } else if let start = exportStart {
            let point = convert(event.locationInWindow, from: nil)
            guard hypot(point.x - start.x, point.y - start.y) >= 4 else { return }
            exportStart = nil
            // Acceptance of a drop does not guarantee a successful file write.
            // Keep image-only drops available for explicit dismissal or retry.
            let promise = EditorPNGPromise(TransferPNG.prepare(image), tiffSource: image) { [weak panel] in
                panel?.dismissPreviewIfIdle()
            }
            let item = NSDraggingItem(pasteboardWriter: promise)
            let factor = min(160 / CGFloat(image.width), 120 / CGFloat(image.height))
            let size = NSSize(
                width: max(1, CGFloat(image.width) * factor), height: max(1, CGFloat(image.height) * factor))
            let rect = NSRect(
                x: point.x - size.width / 2, y: point.y - size.height / 2,
                width: size.width, height: size.height)
            item.setDraggingFrame(rect, contents: NSImage(cgImage: image, size: size))
            beginDraggingSession(with: [item], event: event, source: promise)
        }
    }

    override func mouseUp(with event: NSEvent) {
        resizeStart = nil
        let clicked = exportStart != nil
        exportStart = nil
        if clicked && thumbnail && picture.frame.contains(convert(event.locationInWindow, from: nil)) {
            panel?.performAction("edit")
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        panel?.showMenu(at: convert(event.locationInWindow, from: nil), in: self)
    }

    private func anchor(for event: NSEvent) -> NSPoint {
        let point = convert(event.locationInWindow, from: nil)
        return NSPoint(x: point.x / bounds.width, y: point.y / bounds.height)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let panel, !thumbnail else { return }
        let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.008 : 0.10)
        if event.modifierFlags.contains(.option) {
            panel.changeOpacity(delta)
        } else {
            panel.zoomTo(panel.zoom * exp(delta), anchor: anchor(for: event))
        }
    }

    override func magnify(with event: NSEvent) {
        guard let panel else { return }
        panel.zoomTo(panel.zoom * (1 + event.magnification), anchor: anchor(for: event))
    }
}
