import AppKit

private final class EditorHeader: NSView {
    static let height: CGFloat = 52
    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        addCursorRect(visibleRect, cursor: .arrow)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        bounds.intersection(dirtyRect).fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }

    // Leave window dragging to the empty parts of the header.
    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}

private final class InspectorPanel: NSVisualEffectView {
    override func resetCursorRects() {
        addCursorRect(visibleRect, cursor: .arrow)
    }
}

private final class InspectorEdgeButton: NSButton {
    var pointsUp = false

    override func draw(_ dirtyRect: NSRect) {
        if isHighlighted {
            NSColor.selectedControlColor.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
        }
        let x = bounds.midX, y = bounds.midY
        let dy: CGFloat = (pointsUp == isFlipped) ? -1 : 1
        let path = NSBezierPath()
        path.move(to: CGPoint(x: x - 6, y: y + 6 * dy))
        path.line(to: CGPoint(x: x + 6, y: y + 6 * dy))
        path.move(to: CGPoint(x: x, y: y - 6 * dy))
        path.line(to: CGPoint(x: x, y: y + 3 * dy))
        path.move(to: CGPoint(x: x - 4, y: y - dy))
        path.line(to: CGPoint(x: x, y: y + 3 * dy))
        path.line(to: CGPoint(x: x + 4, y: y - dy))
        path.lineWidth = 1.5
        path.lineCapStyle = .round
        NSColor.labelColor.setStroke()
        path.stroke()
    }
}

private final class StrokeSliderCell: NSSliderCell {
    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let bar = NSBezierPath()
        bar.move(to: NSPoint(x: rect.minX, y: rect.midY - 1))
        bar.line(to: NSPoint(x: rect.maxX, y: rect.midY - 5.5))
        bar.line(to: NSPoint(x: rect.maxX, y: rect.midY + 5.5))
        bar.line(to: NSPoint(x: rect.minX, y: rect.midY + 1))
        bar.close()
        NSColor.labelColor.withAlphaComponent(0.05).setFill()
        bar.fill()
        NSColor.tertiaryLabelColor.setStroke()
        bar.stroke()
    }
}

@MainActor final class Editor: NSObject, NSWindowDelegate {
    let window: NSWindow
    var doc: Document
    lazy var canvas = Canvas(self)
    lazy var clipboard = EditorClipboard.general
    var pendingCut: Task<Void, Never>?
    var pasteAfterCut = false
    var open: (CGImage) -> Void = { _ in }
    var appAction: (String) -> Void = { _ in }
    var output: (String, CGImage, CGFloat, String, @escaping () -> Void) -> Void = { _, _, _, _, _ in }
    var escapeActions = EscapeActions(settings: prefs)
    var notify: (String) -> Void = { _ in }
    var warning: (String) -> Void = { _ in }
    var blurMode: Int { canvas.styles[.blur] ?? 0 }
    let top: NSView = EditorHeader()
    let footer: NSVisualEffectView = InspectorPanel()
    let sampleCaption = NSTextField(labelWithString: "Tab to copy")
    let sizeCaption = NSTextField(labelWithString: "Image size")
    let zoomCaption = NSTextField(labelWithString: "Zoom")
    let sampleChip = NSView()
    let dividers = (0..<5).map { _ in NSBox() }
    var tools: [NSButton] = [], quick: [NSButton] = [], selectionButtons: [NSButton] = []
    let swatch = NSColorWell(), weight = StrokeSlider(), alpha = StrokeSlider(), style = NSPopUpButton(),
        sampleButton = NSButton(), sizeButton = NSButton(), zoomButton = NSButton(), contrast = NSButton()
    var strokeTracking: StrokeTracking?
    private var pendingRedactions: [(Document, UUID, CGImage)] = []

    // Hold the opaque placeholder until the current edit no longer depends on
    // the previous document revision. Each job follows its original document.
    func resolveRedaction(in target: Document, token: UUID, result: CGImage) {
        pendingRedactions.append((target, token, result))
        update()
        canvas.needsDisplay = true
    }

    var editInProgress: Bool {
        canvas.isDragging || InlineText.isEditing(in: self) || strokeTracking?.cancelled == false
            || window.attachedSheet != nil
    }

    func windowDidEndSheet(_ notification: Notification) {
        // Allow the sheet's completion to commit against the snapshot it displayed.
        DispatchQueue.main.async { [weak self] in
            guard let self, !pendingRedactions.isEmpty else { return }
            canvas.refresh()
        }
    }

    private func applyPendingRedactions() {
        guard !pendingRedactions.isEmpty else { return }
        let editing = editInProgress || pendingCut != nil
        pendingRedactions.removeAll { target, token, image in
            guard target !== doc || !editing else { return false }
            target.finishRedaction(token, with: image)
            return true
        }
    }

    private let opacityToggle = NSButton(), styleSegments = NSSegmentedControl()
    private var showsOpacity = false
    private let moveInspector = InspectorEdgeButton()
    private var inspectorPrefersBottom = false
    private var manualAnchor: CGRect?
    var colorFormat = "HEX", apca = false
    var contrastKey: CGRect?
    var contrastJob: Task<Void, Never>?
    var drag: DragHandle!
    var active: Tool?
    var lastColor = NSColor.white
    var colorPasteboard: NSPasteboard = .general
    let more = NSButton()
    var toolbar = ToolbarLayout()
    init(doc: Document) {
        self.doc = doc
        let usable = DisplayPlacement.destination?.visibleFrame.size ?? CGSize(width: 1200, height: 800)
        window = NSWindow(
            contentRect: CGRect(
                x: 0, y: 0, width: min(1150, usable.width - 48), height: min(760, usable.height - 64)),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.title = "Shottx"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = .windowBackgroundColor
        window.contentMinSize = CGSize(width: 734, height: 370)
        window.acceptsMouseMovedEvents = true
        guard let root = window.contentView else { return }
        canvas.clipsToBounds = true
        for v in [canvas, top, footer] { root.addSubview(v) }
        // AppKit reclaims its window buttons when the window level changes.
        // Let a native unified toolbar own their layout and full-screen behavior.
        window.toolbarStyle = .unified
        let toolbar = NSToolbar(identifier: "Shottx.Editor")
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        footer.material = .windowBackground
        footer.blendingMode = .withinWindow
        footer.state = .active
        footer.wantsLayer = true
        footer.layer?.cornerRadius = 5
        footer.layer?.masksToBounds = true
        footer.layer?.borderWidth = 1
        footer.layer?.borderColor = NSColor.gray.withAlphaComponent(0.23).cgColor
        for divider in dividers {
            divider.boxType = .separator
            top.addSubview(divider)
        }
        for caption in [sampleCaption, sizeCaption, zoomCaption] {
            caption.font = .systemFont(ofSize: 11)
            caption.textColor = .secondaryLabelColor
            caption.isBezeled = false
            caption.alignment = .center
            top.addSubview(caption)
        }
        sampleChip.wantsLayer = true
        sampleChip.layer?.cornerRadius = 9
        sampleChip.layer?.borderWidth = 1
        sampleChip.layer?.borderColor = NSColor.gray.withAlphaComponent(0.3).cgColor
        top.addSubview(sampleChip)

        func configure(_ button: NSButton, _ name: String, _ hint: String, _ container: NSView) {
            button.identifier = NSUserInterfaceItemIdentifier(name)
            button.target = self
            button.action = #selector(pressed(_:))
            button.toolTip = hint
            button.setAccessibilityLabel(hint)
            button.isBordered = false
            button.focusRingType = .none
            button.title = ""
            button.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
            button.wantsLayer = true
            button.layer?.cornerRadius = 6
            container.addSubview(button)
        }
        func icon(_ id: String, _ symbol: String, _ tip: String) -> NSButton {
            let b = NSButton()
            configure(b, id, tip, top)
            b.image =
                ToolbarIcon(rawValue: id)?.image(description: tip)
                ?? NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?.withSymbolConfiguration(
                    .init(pointSize: 15, weight: .regular))
                ?? NSImage(systemSymbolName: "circle", accessibilityDescription: tip)
            b.imagePosition = .imageOnly
            b.contentTintColor = .labelColor.withAlphaComponent(0.75)
            return b
        }
        func tool(_ t: Tool) -> NSButton {
            icon("tool." + t.rawValue, t.symbol, t.label + "  " + t.key.uppercased())
        }
        tools = [
            tool(.select), tool(.arrow), tool(.text), tool(.ruler), tool(.rect),
            icon("backdrop", "square.on.square", "Backdrop  K"), tool(.pen), tool(.magnify),
            icon("append", "plus.viewfinder", "Add Capture"), tool(.blur), tool(.highlight),
            tool(.spotlight), tool(.counter), tool(.oval), tool(.line),
            icon("pasteOverlay", "photo", "Paste as Image Overlay"),
        ]
        quick = [
            icon("copy", "doc.on.doc", "Copy image  ⌘C"), icon("save", "square.and.arrow.down", "Save  ⌘S"),
            icon("pin", "pin", "Pin to screen  ⌘P"), icon("upload", "icloud.and.arrow.up", "Upload  ⌘E"),
        ]
        configure(more, "more", "More tools", top)
        more.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "More tools")?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
        more.imagePosition = .imageOnly
        more.contentTintColor = .labelColor.withAlphaComponent(0.75)
        configure(sizeButton, "units", "Toggle pixels and points • P", top)
        configure(zoomButton, "fit", "Zoom to fit  ⌘1", top)
        configure(contrast, "contrast", "Switch contrast method", footer)
        configure(sampleButton, "colorFormat", "Color format • Tab copies pixel", top)
        for button in [sampleButton, zoomButton, sizeButton] {
            button.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            button.lineBreakMode = .byTruncatingTail
        }
        for (view, button) in [
            (sampleChip, sampleButton), (sampleCaption, sampleButton), (sizeCaption, sizeButton),
            (zoomCaption, zoomButton),
        ] {
            view.addGestureRecognizer(
                NSClickGestureRecognizer(target: button, action: #selector(NSButton.performClick(_:))))
        }
        for view in [sampleButton, sampleCaption, sizeButton, sizeCaption, zoomButton, zoomCaption] as [NSControl] {
            view.alignment = .left
        }
        sample(.white)
        swatch.colorWellStyle = .minimal
        swatch.isContinuous = true
        swatch.supportsAlpha = false
        swatch.target = self
        swatch.action = #selector(changed(_:))
        swatch.toolTip = "Annotation color"
        footer.addSubview(swatch)
        configure(opacityToggle, "toggleOpacity", "Show opacity", footer)
        opacityToggle.action = #selector(toggleOpacity)
        opacityToggle.contentTintColor = .secondaryLabelColor
        opacityToggle.imagePosition = .imageOnly
        opacityToggle.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)
        configure(moveInspector, "moveInspector", "Move controls to bottom", footer)
        moveInspector.action = #selector(switchInspectorEdge)
        moveInspector.wantsLayer = false
        weight.cell = StrokeSliderCell()
        for slider in [weight, alpha] {
            slider.minValue = 1
            slider.maxValue = slider === weight ? 16 : 100
            slider.target = self
            slider.action = #selector(changed(_:))
            slider.isContinuous = true
            slider.toolTip = slider === weight ? "Stroke and text size" : "Opacity"
            slider.setAccessibilityLabel(slider.toolTip)
            footer.addSubview(slider)
        }
        style.controlSize = .small
        style.target = self
        style.action = #selector(changed(_:))
        footer.addSubview(style)
        styleSegments.identifier = .init("annotationStyles")
        styleSegments.segmentStyle = .rounded
        styleSegments.segmentDistribution = .fillEqually
        styleSegments.trackingMode = .selectOne
        styleSegments.selectedSegmentBezelColor = .controlAccentColor
        styleSegments.target = self
        styleSegments.action = #selector(changed(_:))
        styleSegments.setAccessibilityLabel("Annotation style")
        footer.addSubview(styleSegments)
        for (id, title) in [
            ("crop", "Crop ↩"), ("read", "Text / QR"), ("blur", "Blur"), ("erase", "Erase"), ("imprint", "Size"),
            ("cutArea", "Cut"), ("adjust", "Trim"),
        ] {
            let b = NSButton()
            configure(b, id, title, footer)
            b.title = title
            b.font = .systemFont(ofSize: 12, weight: .medium)
            b.layer?.backgroundColor = NSColor.gray.withAlphaComponent(0.12).cgColor
            selectionButtons.append(b)
        }
        drag = DragHandle(image: { [weak self] in self?.imageForDrag() })
        top.addSubview(drag)
        DisplayPlacement.center(window, force: true)
        window.delegate = self
        layout()
        canvas.fit()
    }
    func show() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        window.level = prefs.bool(forKey: "onTop") ? .floating : .normal
        NSApp.activate(ignoringOtherApps: true)
        DisplayPlacement.present(window)
        if !InlineText.isEditing(in: self) { window.makeFirstResponder(canvas) }
        update()
    }
    func load(_ page: Document) {
        cancelStrokeTracking()
        InlineText.commit(in: self)
        doc = page
        inspectorPrefersBottom = false
        manualAnchor = nil
        canvas.pixels = nil
        canvas.choose(.select)
        contrastKey = nil
        canvas.fit(actual: prefs.bool(forKey: "preferActual"))
        show()
    }
    func windowWillClose(_ notification: Notification) {
        pendingCut?.cancel()
        cancelStrokeTracking()
        InlineText.commit(in: self)
        if !prefs.bool(forKey: "hideIcon") { NSApp.setActivationPolicy(.accessory) }
    }
    func windowDidResize(_ notification: Notification) { layout() }
    func windowDidResignKey(_ notification: Notification) {
        if let slider = strokeTracking?.control as? StrokeSlider {
            cancelStrokeTracking()
            endStrokeTracking(slider)
        }
        canvas.space = false
        canvas.zoomHeld = false
        canvas.measuring = nil
        canvas.guideVertical = nil
        canvas.hint = nil
        canvas.needsDisplay = true
    }
    // Canvas tracking areas also receive motion under the floating inspector.
    // Keep the export handle's native hand cursor when crossing the header.
    func controlCursor(at location: CGPoint) -> NSCursor? {
        if top.frame.contains(location) {
            if let drag, !drag.isHidden, drag.frame.contains(top.convert(location, from: nil)) {
                return .openHand
            }
            return .arrow
        }
        return !footer.isHidden && footer.frame.contains(location) ? .arrow : nil
    }

    func layout() {
        guard let root = window.contentView else { return }
        let w = root.bounds.width, h = root.bounds.height
        top.frame = CGRect(x: 0, y: h - EditorHeader.height, width: w, height: EditorHeader.height)
        canvas.frame = CGRect(x: 0, y: 0, width: w, height: max(1, top.frame.minY))
        placeToolbar(width: w)
        positionInspector()
    }

    @objc private func toggleOpacity() {
        showsOpacity.toggle()
        let title = showsOpacity ? "Hide opacity" : "Show opacity"
        opacityToggle.toolTip = title
        opacityToggle.setAccessibilityLabel(title)
        opacityToggle.image = NSImage(
            systemSymbolName: showsOpacity ? "chevron.right" : "chevron.left", accessibilityDescription: nil)
        update()
        if !InlineText.isEditing(in: self) { window.makeFirstResponder(canvas) }
    }

    private var inspectorAnchor: CGRect? {
        canvas.area ?? InlineText.draft(in: self)?.rect ?? canvas.selection?.rect
    }

    @objc private func switchInspectorEdge() {
        guard strokeTracking == nil, !canvas.isDragging else { return }
        inspectorPrefersBottom = footer.frame.midY > canvas.frame.midY
        manualAnchor = inspectorAnchor
        positionInspector()
        if !InlineText.isEditing(in: self) { window.makeFirstResponder(canvas) }
    }

    private func positionInspector() {
        if let tracking = strokeTracking, !tracking.cancelled { return }
        guard let root = window.contentView else { return }
        let height: CGFloat = 46, gap: CGFloat = 4
        func place(_ view: NSView, _ x: CGFloat, _ width: CGFloat, _ h: CGFloat = 26) {
            view.frame = CGRect(x: x, y: (height - h) / 2, width: width, height: h)
        }
        let width: CGFloat
        if canvas.area != nil {
            var x: CGFloat = 10
            for button in selectionButtons {
                let bw = ceil(button.intrinsicContentSize.width) + 14
                place(button, x, bw)
                x += bw + gap
            }
            place(contrast, x, 98)
            width = contrast.frame.maxX + 10
        } else if active == .blur {
            // Redactions use a mode picker. The patch has no editable stroke.
            place(style, 12, 136)
            width = style.frame.maxX + 10
        } else {
            place(opacityToggle, 13, 26)
            place(alpha, 43, 82)
            let offset: CGFloat = alpha.isHidden ? 0 : 92
            place(swatch, offset + 51, 20, 20)
            place(weight, offset + 87, 96)
            let segmented = !styleSegments.isHidden
            let segmentWidth: CGFloat = active == .arrow ? 29 : 25
            let styleWidth = segmented ? CGFloat(styleSegments.segmentCount) * segmentWidth : 110
            place(segmented ? styleSegments : style, offset + 200, styleWidth)
            width = offset + 213 + styleWidth
        }
        place(moveInspector, width - 4, 24)
        let panelWidth = width + 26
        let x = max(gap, root.bounds.width - panelWidth - gap)
        let upper = CGRect(x: x, y: top.frame.minY - height - gap, width: panelWidth, height: height)
        let lower = CGRect(x: x, y: gap, width: panelWidth, height: height)
        var bottom = inspectorPrefersBottom

        // Respect an explicit move until the next selection or edit. After that,
        // avoid covering the active subject when the opposite edge has more room.
        if manualAnchor != inspectorAnchor { manualAnchor = nil }
        if manualAnchor == nil, let box = inspectorAnchor {
            let bounds = CGRect(between: canvas.screen(box.origin), canvas.screen(box.endPoint))
            let visible = canvas.convert(bounds, to: root).insetBy(dx: -gap, dy: -gap)
            let topOverlap = visible.intersection(upper).height
            let bottomOverlap = visible.intersection(lower).height
            if topOverlap != bottomOverlap { bottom = topOverlap > bottomOverlap }
        }
        footer.frame = bottom ? lower : upper
        moveInspector.needsDisplay = true
        let hint = bottom ? "Move controls to top" : "Move controls to bottom"
        moveInspector.pointsUp = bottom
        moveInspector.toolTip = hint
        moveInspector.setAccessibilityLabel(hint)
    }

    private func setStylePreviews(_ tool: Tool, options: [String]) {
        // Keep the popup's persisted indices for both keyboard and mouse edits.
        guard [.rect, .oval, .line, .arrow].contains(tool) else {
            styleSegments.segmentCount = 0
            return
        }
        styleSegments.segmentCount = options.count
        for (index, name) in options.enumerated() {
            let size = NSSize(width: tool == .arrow ? 18 : 16, height: 16)
            let image = NSImage(size: size, flipped: tool == .arrow) { bounds in
                if tool == .arrow, let context = NSGraphicsContext.current?.cgContext {
                    Ink.arrowPreview(style: index, in: context)
                    return true
                }
                let box = bounds.insetBy(dx: 2, dy: 3)
                let path: NSBezierPath
                if tool == .line {
                    path = NSBezierPath()
                    path.move(to: box.origin)
                    path.line(to: box.endPoint)
                } else if tool == .oval {
                    path = NSBezierPath(ovalIn: box)
                } else {
                    let radius: CGFloat = name == "Rounded" ? 4 : 1
                    path = NSBezierPath(roundedRect: box, xRadius: radius, yRadius: radius)
                }
                path.lineWidth = 1.35
                path.lineCapStyle = .round
                if name == "Dashed" { path.setLineDash([3, 2.5], count: 2, phase: 0) }
                if name == "Dotted" { path.setLineDash([0, 3], count: 2, phase: 0) }
                NSColor.black.set()
                if name == "Sketch" {
                    path.lineWidth = 0.9
                    path.stroke()
                    path.transform(using: AffineTransform(translationByX: -1, byY: 1))
                }
                if name == "Solid" && tool != .line { path.fill() } else { path.stroke() }
                return true
            }
            image.isTemplate = true
            image.accessibilityDescription = name
            styleSegments.setImage(image, forSegment: index)
            styleSegments.setToolTip(name, forSegment: index)
        }
    }

    func update() {
        applyPendingRedactions()
        let c = canvas
        let showing = c.area != nil
        let dark = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let foreground = dark ? NSColor.white : NSColor.black
        for button in tools + quick + [more] {
            let active = button.identifier?.rawValue == "tool." + c.tool.rawValue
            switch button.identifier?.rawValue {
            case "tool.arrow": button.toolTip = showing ? "Arrow • Esc, then A" : "Arrow  A"
            case "tool.counter": button.toolTip = showing ? "Counter • Esc, then C" : "Counter  C"
            case "tool.blur": button.toolTip = showing ? "Blur selection  B" : "Blur or erase  B"
            default: break
            }
            button.contentTintColor = foreground.withAlphaComponent(dark ? 0.84 : 0.71)
            button.layer?.backgroundColor = active ? foreground.withAlphaComponent(0.1).cgColor : nil
        }
        updateOverflowIndicator()
        if let copy = quick.first(where: { $0.identifier?.rawValue == "copy" }) {
            let label: String
            if showing {
                label = "Copy selection  ⌘C"
            } else if c.selection != nil || InlineText.isEditing(in: self) {
                label = "Copy entire image  ⇧⌘C"
            } else {
                label = "Copy image  ⌘C"
            }
            copy.toolTip = label
            copy.setAccessibilityLabel(label)
        }
        sizeButton.title = c.dimensions(c.area ?? c.crop).replacingOccurrences(of: " ", with: "")
        sizeCaption.stringValue = showing ? "Selection" : "Image size"
        zoomButton.title = String(format: "%.0f%%", c.zoom * doc.page.scale * 100)
        if let tracking = strokeTracking, !tracking.cancelled {
            if tracking.isCurrent(in: self) { return }
            tracking.cancelled = true
        }
        let mark = InlineText.draft(in: self) ?? c.selection
        let t = mark?.tool ?? c.tool
        let options = Ink.styles(t)
        if active != t {
            style.removeAllItems()
            style.addItems(withTitles: options)
            setStylePreviews(t, options: options)
            active = t
        }
        let index = mark?.style ?? c.styles[t] ?? 0
        if options.indices.contains(index) {
            style.selectItem(at: index)
            if index < styleSegments.segmentCount { styleSegments.selectedSegment = index }
        }
        styleSegments.isHidden = showing || t == .blur || styleSegments.segmentCount == 0
        style.isHidden = showing || options.isEmpty || !styleSegments.isHidden
        style.isEnabled = mark?.tool != .blur
        for control in [swatch, weight, opacityToggle] as [NSControl] {
            control.isHidden = showing || t == .blur
            control.isEnabled = t != .blur
        }
        alpha.isHidden = showing || !showsOpacity || t == .blur
        for b in selectionButtons { b.isHidden = !showing }
        weight.doubleValue = Double(mark?.weight ?? c.weight)
        alpha.isEnabled = t != .blur
        alpha.doubleValue = alpha.isEnabled ? (mark?.opacity ?? c.opacity) * 100 : 100
        let n = mark?.color ?? c.color
        swatch.color = NSColor(
            srgbRed: CGFloat(n >> 16 & 255) / 255, green: CGFloat(n >> 8 & 255) / 255, blue: CGFloat(n & 255) / 255,
            alpha: 1)
        contrast.isHidden = !showing
        footer.isHidden = !showing && t == .select
        if !footer.isHidden { positionInspector() }
        if let r = c.area, contrastKey != r {
            contrastKey = r
            contrastJob?.cancel()
            let metric = apca
            let map = c.map()
            contrast.title = "…"
            contrastJob = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(60))
                guard !Task.isCancelled else { return }
                let value = await Task.detached(priority: .userInitiated) { map.contrast(r, apca: metric) }.value
                if !Task.isCancelled {
                    self?.contrast.title = value
                    self?.canvas.needsDisplay = true
                }
            }
        }
    }
    func sample(_ color: NSColor) {
        lastColor = color
        sampleButton.title = PixelMap.format(color, as: colorFormat)
        sampleCaption.stringValue = InlineText.isEditing(in: self) ? "Tab to insert" : "Tab to copy"
        sampleButton.toolTip = sampleButton.title + " • " + sampleCaption.stringValue
        sampleButton.setAccessibilityLabel(sampleButton.toolTip)
        sampleChip.layer?.backgroundColor = color.cgColor
    }
    func copyColor(darkest: Bool = false, average: Bool = false) {
        let c = canvas
        let color = average ? c.map().average(c.area ?? c.crop) : c.map().color(at: c.hover, darkest: darkest)
        let value = PixelMap.format(color, as: colorFormat)
        colorPasteboard.clearContents()
        guard colorPasteboard.setString(value, forType: .string) else {
            warning("Couldn’t copy the color.")
            return
        }
        escapeActions.didCopy(in: doc)
        notify("Copied " + value)
    }
    @objc func pressed(_ sender: NSButton) { run(sender.identifier?.rawValue ?? "") }
    @objc func chosen(_ item: NSMenuItem) { if let id = item.representedObject as? String { run(id) } }

    func showMore() {
        more.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.1).cgColor
        defer { updateOverflowIndicator() }
        moreMenu().popUp(positioning: nil, at: CGPoint(x: more.frame.minX - 11, y: 5), in: top)
    }

    func updateOverflowIndicator() {
        let active = tools.first { $0.isHidden && $0.identifier?.rawValue == "tool." + canvas.tool.rawValue }
        more.layer?.backgroundColor = active?.layer?.backgroundColor
        more.toolTip = active.map { "More tools · " + ($0.toolTip ?? "") } ?? "More tools"
    }

    func moreMenu() -> NSMenu {
        let menu = NSMenu()
        let hidden = tools.filter(\.isHidden)
        let ids = hidden.compactMap { $0.identifier?.rawValue }
        let buttons = Dictionary(uniqueKeysWithValues: zip(ids, hidden))
        for id in toolbar.sorted(ids) {
            guard let button = buttons[id] else { continue }
            let title: String, key: String
            switch id {
            case "append":
                let shortcut = Hotkeys.shared.label(id)
                title = shortcut.isEmpty ? "Add Capture" : "Add Capture    " + shortcut
                key = ""
            case "pasteOverlay": (title, key) = ("Paste as Image Overlay", "")
            case "backdrop": (title, key) = ("Backdrop…", "k")
            default:
                guard let tool = Tool(rawValue: String(id.dropFirst("tool.".count))) else { continue }
                title = tool == .blur ? "Blur/Erase" : tool.label
                let selectionKey = canvas.area != nil && (tool == .arrow || tool == .counter)
                key = selectionKey ? "" : tool.key
            }
            let item = menu.addItem(withTitle: title, action: #selector(chosen(_:)), keyEquivalent: key)
            item.keyEquivalentModifierMask = []
            item.target = self
            item.representedObject = id
            item.state = id == "tool." + canvas.tool.rawValue ? .on : .off
            item.image = button.image
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let customize = menu.addItem(
            withTitle: "Customize Toolbar…", action: #selector(chosen(_:)), keyEquivalent: "")
        customize.target = self
        customize.representedObject = "toolbar"
        customize.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: nil)
        return menu
    }

    func contextMenu() -> NSMenu {
        let m = NSMenu()
        func add(_ id: String, _ title: String) {
            let item = m.addItem(withTitle: title, action: #selector(chosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = id
        }
        if canvas.area != nil {
            for (id, name) in [
                ("crop", "Crop"), ("read", "Recognize Text or QR"), ("blur", "Pixelate"), ("erase", "Erase"),
                ("blurText", "Pixelate Text"), ("eraseText", "Erase Text"), ("imprint", "Imprint Size"),
                ("cutArea", "Cut"), ("adjust", "Adjust Selection"),
            ] { add(id, name) }
            m.addItem(.separator())
        }
        if canvas.selection != nil {
            add("duplicate", "Duplicate")
            if canvas.selection?.tool != .blur { add("front", "Bring to Front") }
            add("delete", "Delete Annotation")
            m.addItem(.separator())
        }
        for t in Tool.allCases where !t.key.isEmpty {
            let prefix = canvas.area != nil && (t == .arrow || t == .counter) ? "Esc, then " : ""
            add("tool." + t.rawValue, t.label + "     " + prefix + t.key.uppercased())
        }
        m.addItem(.separator())
        for (id, title) in [
            ("backdrop", "Backdrop…"), ("append", "Add Capture"), ("pasteOverlay", "Paste Overlay"),
            ("merge", "Merge Layers"), ("rasterize", "Rasterize Image…"),
            ("gif", "Export Comparison GIF…"), ("resize", "Resize Image…"), ("cutout", "Remove Background"),
            ("units", "Toggle Pixels / Points"), ("toolbar", "Customize Toolbar…"),
            ("help", "Keyboard Shortcuts"),
        ] { add(id, title) }
        return m
    }
    @objc func changed(_ sender: NSControl) {
        guard sender.isEnabled else { return }
        if sender === swatch, let s = swatch.color.usingColorSpace(.sRGB) {
            func channel(_ value: CGFloat) -> UInt32 { UInt32((min(1, max(0, value)) * 255).rounded()) }
            let rgb = channel(s.redComponent) << 16 | channel(s.greenComponent) << 8 | channel(s.blueComponent)
            applyStrokeChange(.color(rgb), from: sender)
        } else if sender === weight {
            applyStrokeChange(.weight(weight.doubleValue), from: sender)
        } else if sender === alpha, alpha.isEnabled, canvas.current != .blur {
            applyStrokeChange(.opacity(alpha.doubleValue / 100), from: sender)
        } else if sender === style || sender === styleSegments {
            if sender === styleSegments { style.selectItem(at: styleSegments.selectedSegment) }
            let index = style.indexOfSelectedItem
            guard index >= 0, style.isEnabled else { return }
            applyStrokeChange(.style(index), from: sender)
        }
    }
    func nextStyle() {
        guard style.isEnabled, style.numberOfItems > 1 else { return }
        style.selectItem(at: (style.indexOfSelectedItem + 1) % style.numberOfItems)
        changed(style)
    }
}
