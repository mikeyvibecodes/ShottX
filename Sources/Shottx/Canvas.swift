import AppKit

let prefs = UserDefaults.standard
let mintInk = NSColor(srgbRed: 0.31, green: 0.89, blue: 0.73, alpha: 1)
extension Tool {
    fileprivate var hasBoxHandles: Bool {
        switch self {
        case .rect, .oval, .highlight, .spotlight, .overlay, .magnify: return true
        default: return false
        }
    }
    var label: String {
        switch self {
        case .rect: return "Rectangle"
        case .pen: return "Freehand"
        case .magnify: return "Magnifier"
        case .highlight: return "Highlighter"
        case .blur: return "Blur or erase"
        default: return rawValue.capitalized
        }
    }
    var key: String {
        switch self {
        case .arrow: return "a"
        case .text: return "t"
        case .rect: return "r"
        case .pen: return "d"
        case .magnify: return "m"
        case .highlight: return "h"
        case .spotlight: return "s"
        case .counter: return "c"
        case .oval: return "o"
        case .line: return "l"
        case .blur: return "b"
        case .ruler: return "u"
        case .select: return "v"
        default: return ""
        }
    }
    var symbol: String {
        switch self {
        case .select: return "cursorarrow.and.square.on.square.dashed"
        case .arrow: return "arrow.down.right"
        case .text: return "textformat.size"
        case .rect: return "rectangle"
        case .pen: return "pencil"
        case .magnify: return "plus.magnifyingglass"
        case .blur: return "drop"
        case .highlight: return "highlighter"
        case .spotlight: return "flashlight.on.fill"
        case .counter: return "1.circle"
        case .oval: return "circle"
        case .line: return "line.diagonal"
        case .ruler: return "ruler"
        case .overlay: return "photo.on.rectangle"
        case .guide: return "lines.measurement.horizontal"
        }
    }
}
@MainActor final class Canvas: NSView {
    // AppKit can retain the view for a final layer flush after its editor closes.
    private(set) weak var editor: Editor!
    var doc: Document { editor.doc }
    var crop: CGRect { doc.page.crop }
    var zoom: CGFloat = 1, offset = CGPoint.zero
    var tool: Tool = .select, area: CGRect?
    var selected: Int? {
        didSet {
            if selected != oldValue { pendingDigit = nil }
        }
    }
    var hover = CGPoint.zero, origin = CGPoint.zero, initialOffset = CGPoint.zero
    // Preserve the exact view location. A sampled pixel loses subpixel position on zoom.
    private var pointer: CGPoint?
    var color: UInt32 = 0xff493e, weight: CGFloat = 4, opacity: CGFloat = 1
    var styles: [Tool: Int] = [:] {
        didSet {
            if let tool = draft?.tool, styles[tool] != oldValue[tool] {
                draft?.style = styles[tool] ?? 0
                needsDisplay = true
            }
        }
    }
    var draft: Mark?, hint: Mark?, moving: Page?
    var zoomHeld = false, space = false, pan = false
    var moveArea: CGRect?
    var snap = true, similar = false
    var measuring: Bool?, guideVertical: Bool?
    private var selectionLabel = CGRect.null
    private var hoveredMark: Int? {
        didSet {
            if hoveredMark != oldValue { needsDisplay = true }
        }
    }
    private(set) var rulerTolerance = 8
    private var zoomKey: UInt16?, hintKey: UInt16?
    var digitTime: TimeInterval = -2
    var pendingDigit: Int?
    var pointUnits = false
    var pixels: PixelMap?
    var track: NSTrackingArea?
    private var pixelBase: UUID?

    // Only a mouse-down can start a gesture. In particular, a late drag or
    // mouse-up after Escape, a sheet, or a tool change must be harmless.
    private enum Action {
        case marquee(Edges), moveMarquee, draw, mark(Int, copy: Bool)
        case pan(right: Bool), zoom(out: Bool)
    }
    private enum MarkHandle {
        case box(Edges), start, end, bend
    }
    @MainActor private final class Drag {
        let action: Action
        let start: CGPoint
        let previousArea: CGRect?
        let previousSelection: Int?
        let pageID: UUID
        let revision: Int
        let startZoom: CGFloat
        var last: CGPoint
        var moved = false
        var rawArea: CGRect?
        var handle: MarkHandle?
        var preview: Mark?
        var rebasedMark: Mark?
        var fitRequest: CGRect?
        var fitting = false

        init(_ action: Action, at point: CGPoint, on canvas: Canvas) {
            self.action = action
            start = point
            last = point
            previousArea = canvas.area
            previousSelection = canvas.selected
            rawArea = canvas.area
            pageID = canvas.doc.page.id
            revision = canvas.doc.revision
            startZoom = canvas.zoom
        }
    }
    private var drag: Drag? {
        didSet { hoveredMark = nil }
    }
    var isDragging: Bool { drag != nil }
    var isDraggingMark: Bool {
        if case .mark = drag?.action { return true }
        return false
    }
    var selection: Mark? {
        guard let i = selected, doc.page.marks.indices.contains(i) else { return nil }
        return doc.page.marks[i]
    }
    var current: Tool { selection?.tool ?? tool }
    var unit: CGFloat { pointUnits ? doc.page.scale : 1 }
    func dimensions(_ r: CGRect) -> String {
        "\(Int(round(r.width/unit))) × \(Int(round(r.height/unit))) \(pointUnits ? "pt":"px")"
    }
    func toggleUnits() {
        pointUnits.toggle()
        func relabel(_ mark: inout Mark?) {
            guard let ruler = mark, ruler.tool == .ruler else { return }
            mark?.text = rulerLabel(ruler.a, ruler.b)
        }
        relabel(&hint)
        relabel(&draft)
        if let drag, case .end = drag.handle {
            relabel(&drag.preview)
            relabel(&drag.rebasedMark)
        }
        refresh()
    }
    func map() -> PixelMap {
        if let pixels, pixelBase == doc.page.base { return pixels }
        let source = doc.base
        let map: PixelMap
        if let mask = doc.page.baseMask,
            let clipped = Raster.render(
                size: source.pixels.size,
                draw: { ctx in
                    ctx.clip(to: mask)
                    Raster.draw(source, in: source.pixels, context: ctx)
                })
        {
            map = PixelMap(clipped)
        } else {
            map = PixelMap(source)
        }
        pixels = map
        pixelBase = doc.page.base
        return map
    }
    init(_ owner: Editor) {
        editor = owner
        super.init(frame: .zero)
        registerForDraggedTypes([.fileURL, .png, .tiff])
    }
    required init?(coder: NSCoder) { fatalError() }
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override func resetCursorRects() {
        guard editor != nil, let window else { return }
        let location = window.mouseLocationOutsideOfEventStream
        let point = convert(location, from: nil)
        let current = editor.controlCursor(at: location) ?? cursor(at: point, flags: NSEvent.modifierFlags)
        addCursorRect(visibleRect, cursor: current)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let track { removeTrackingArea(track) }
        let t = NSTrackingArea(
            rect: .zero, options: [.activeInKeyWindow, .mouseMoved, .inVisibleRect, .mouseEnteredAndExited],
            owner: self, userInfo: nil)
        addTrackingArea(t)
        track = t
    }
    func local(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }
    private func imagePosition(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - offset.x) / zoom, y: (point.y - offset.y) / zoom)
    }
    // Sampling uses the containing pixel. Shape edges still snap to the
    // nearest grid line, which may be the next pixel at high magnification.
    private func pixel(at point: CGPoint) -> CGPoint {
        let p = imagePosition(point)
        return CGPoint(x: floor(p.x), y: floor(p.y))
    }
    func image(_ point: CGPoint) -> CGPoint {
        let p = imagePosition(point)
        return CGPoint(x: p.x.rounded(), y: p.y.rounded())
    }
    func screen(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x * zoom + offset.x, y: point.y * zoom + offset.y) }
    func refresh() {
        hoveredMark = nil
        InlineText.reposition(in: editor)
        needsDisplay = true
        editor.update()
    }
    private func endDrag() {
        drag = nil
        draft = nil
        moving = nil
        moveArea = nil
        pan = false
        window?.invalidateCursorRects(for: self)
    }
    private func cancelDrag() {
        guard let drag else { return }
        endDrag()
        switch drag.action {
        case .pan, .zoom:
            offset = initialOffset
            zoom = drag.startZoom
            resamplePointer()
        default: break
        }
        if drag.pageID == doc.page.id && drag.revision == doc.revision {
            area = drag.previousArea
            selected = drag.previousSelection
        }
        refresh()
    }
    func clear() {
        endDrag()
        area = nil
        selected = nil
        hint = nil
    }
    func choose(_ t: Tool) {
        InlineText.commit(in: editor)
        clear()
        tool = t
        refresh()
        window?.makeFirstResponder(self)
    }
    func fit(_ box: CGRect? = nil, actual: Bool = false) {
        let r = box ?? crop
        let ratio = min((bounds.width - 48) / max(1, r.width), (bounds.height - 48) / max(1, r.height))
        let full = 1 / doc.page.scale
        zoom = actual ? full : max(0.001, min(box == nil ? full : 32, ratio))
        center(r.middle)
    }
    func center(_ p: CGPoint) {
        offset = CGPoint(x: bounds.midX - p.x * zoom, y: bounds.midY - p.y * zoom)
        resamplePointer()
        refresh()
    }
    func scale(_ factor: CGFloat, at pt: CGPoint? = nil) {
        let p = pt ?? bounds.middle
        let z = min(64, max(0.001, zoom * factor))
        offset = CGPoint(x: p.x + (offset.x - p.x) * z / zoom, y: p.y + (offset.y - p.y) * z / zoom)
        zoom = z
        resamplePointer()
        refresh()
    }
    override func setFrameSize(_ size: NSSize) {
        guard editor != nil else {
            super.setFrameSize(size)
            return
        }
        let old = frame.size
        // Recentering invalidates the view coordinates recorded at mouse-down.
        if size != old { cancelDrag() }
        super.setFrameSize(size)
        offset = offset.shifted((size.width - old.width) / 2, (size.height - old.height) / 2)
        if size != old { resamplePointer() }
        if !subviews.isEmpty { InlineText.reposition(in: editor) }
    }

    // MARK: - Selection geometry (the view is flipped)

    private struct Edges: OptionSet {
        let rawValue: Int
        static let left = Edges(rawValue: 1), right = Edges(rawValue: 2)
        static let top = Edges(rawValue: 4), bottom = Edges(rawValue: 8)
        static let handles: [Edges] = [
            [.left, .top], .top, [.right, .top], .left, .right, [.left, .bottom], .bottom, [.right, .bottom],
        ]
        var corner: Bool { rawValue.nonzeroBitCount == 2 }

        func position(in r: CGRect) -> CGPoint {
            CGPoint(
                x: contains(.left) ? r.minX : contains(.right) ? r.maxX : r.midX,
                y: contains(.top) ? r.minY : contains(.bottom) ? r.maxY : r.midY)
        }

        var cursor: NSCursor {
            if #available(macOS 15.0, *) {
                let position: NSCursor.FrameResizePosition
                switch self {
                case .left: position = .left
                case .right: position = .right
                case .top: position = .top
                case .bottom: position = .bottom
                case [.left, .top]: position = .topLeft
                case [.right, .top]: position = .topRight
                case [.left, .bottom]: position = .bottomLeft
                default: position = .bottomRight
                }
                return .frameResize(position: position, directions: [.inward, .outward])
            }
            if corner { return .crosshair }
            return self == .top || self == .bottom ? .resizeUpDown : .resizeLeftRight
        }

        // Use only the indicated sides of a smart fit.
        func fitting(_ fit: CGRect, in box: CGRect) -> CGRect {
            if fit.isEmpty { return box }
            if isEmpty { return fit }
            let a = CGPoint(x: contains(.left) ? fit.minX : box.minX, y: contains(.top) ? fit.minY : box.minY)
            let b = CGPoint(x: contains(.right) ? fit.maxX : box.maxX, y: contains(.bottom) ? fit.maxY : box.maxY)
            return CGRect(between: a, b)
        }
    }

    private func screenRect(_ rect: CGRect) -> CGRect {
        CGRect(between: screen(rect.origin), screen(rect.endPoint))
    }

    private func edges(at point: CGPoint, of r: CGRect) -> Edges {
        // Keep the hit target in view points. Even a small selection needs a
        // draggable interior, so let the target extend farther out than in.
        guard r.insetBy(dx: -7, dy: -7).contains(point) else { return [] }
        let x = min(7, r.width / 4), y = min(7, r.height / 4)
        var edges: Edges = []
        if point.x <= r.minX + x { edges.insert(.left) } else if point.x >= r.maxX - x { edges.insert(.right) }
        if point.y <= r.minY + y { edges.insert(.top) } else if point.y >= r.maxY - y { edges.insert(.bottom) }
        return edges
    }

    func cursor(at point: CGPoint, flags: NSEvent.ModifierFlags) -> NSCursor {
        if let drag {
            switch drag.action {
            case .pan, .moveMarquee: return .closedHand
            case .mark(_, true): return .dragCopy
            case .mark:
                if !space, case let .box(edges) = drag.handle { return edges.cursor }
                return .closedHand
            case .marquee(let edges) where !edges.isEmpty: return edges.cursor
            case .draw, .marquee: return .crosshair
            case .zoom: break
            }
        }
        return cursor(for: target(at: point, flags: flags), flags: flags)
    }

    private func cursor(for target: Target, flags: NSEvent.ModifierFlags) -> NSCursor {
        switch target {
        case .pan: return .openHand
        case .zoom:
            if #available(macOS 15.0, *) { return flags.contains(.option) ? .zoomOut : .zoomIn }
            return .crosshair
        case .label: return .pointingHand
        case .hint, .region: return .crosshair
        case .marquee(let edges): return edges.isEmpty ? .openHand : edges.cursor
        case .mark(_, let handle):
            if flags.contains(.option) { return .dragCopy }
            switch handle {
            case .box(let edges): return edges.cursor
            case .start, .end, .bend: return .pointingHand
            case nil: return .openHand
            }
        case .canvas: return tool == .text ? .iBeam : .crosshair
        }
    }

    private func translated(_ rect: CGRect, by dx: CGFloat, _ dy: CGFloat) -> CGRect {
        rect.offsetBy(
            dx: min(crop.maxX - rect.maxX, max(crop.minX - rect.minX, dx)),
            dy: min(crop.maxY - rect.maxY, max(crop.minY - rect.minY, dy)))
    }

    private func square(from a: CGPoint, to b: CGPoint, bounded: Bool) -> CGPoint {
        let dx = b.x - a.x, dy = b.y - a.y
        var side = max(abs(dx), abs(dy))
        if bounded {
            side = min(
                side, dx < 0 ? a.x - crop.minX : crop.maxX - a.x,
                dy < 0 ? a.y - crop.minY : crop.maxY - a.y)
        }
        return a.shifted(dx < 0 ? -side : side, dy < 0 ? -side : side)
    }

    private func resized(_ box: CGRect, edges: Edges, to p: CGPoint, shift: Bool) -> CGRect {
        let dx = p.x - origin.x, dy = p.y - origin.y
        var a = box.origin, b = box.endPoint
        if edges.contains(.left) { a.x = max(crop.minX, min(b.x - 1, a.x + dx)) }
        if edges.contains(.right) { b.x = min(crop.maxX, max(a.x + 1, b.x + dx)) }
        if edges.contains(.top) { a.y = max(crop.minY, min(b.y - 1, a.y + dy)) }
        if edges.contains(.bottom) { b.y = min(crop.maxY, max(a.y + 1, b.y + dy)) }
        if shift && edges.corner {
            let fixed = CGPoint(x: edges.contains(.left) ? b.x : a.x, y: edges.contains(.top) ? b.y : a.y)
            let tip = CGPoint(x: edges.contains(.left) ? a.x : b.x, y: edges.contains(.top) ? a.y : b.y)
            return CGRect(between: fixed, square(from: fixed, to: tip, bounded: true))
        }
        return CGRect(between: a, b)
    }

    // MARK: - Drawing

    private static let checker = Raster.render(size: CGSize(width: 16, height: 16)) { context in
        context.setFillColor(gray: 0.5, alpha: 0.07)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        context.fill(CGRect(x: 8, y: 8, width: 8, height: 8))
    }

    private func drawHover(in ctx: CGContext) {
        guard let i = hoveredMark, i != selected, doc.page.marks.indices.contains(i) else { return }
        let mark = doc.page.marks[i]
        var box = mark.tool == .arrow ? mark.segmentPath.boundingBoxOfPath : mark.rect
        if let mask = mark.visibleMask { box = box.intersection(mask) }
        guard !box.isNull else { return }
        let frame = screenRect(box).insetBy(dx: -3, dy: -3)
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.systemBlue.cgColor)
        ctx.setLineWidth(1.5)
        ctx.addPath(CGPath(roundedRect: frame, cornerWidth: 3, cornerHeight: 3, transform: nil))
        ctx.strokePath()
        ctx.restoreGState()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        dirtyRect.fill()
        guard let editor, let ctx = NSGraphicsContext.current?.cgContext else { return }
        if let tile = Self.checker {
            ctx.draw(tile, in: tile.pixels, byTiling: true)
        }
        ctx.saveGState()
        ctx.translateBy(x: offset.x, y: offset.y)
        ctx.scaleBy(x: zoom, y: zoom)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.15).cgColor)
        ctx.setLineWidth(1 / zoom)
        ctx.stroke(crop)

        // Moving an annotation never mutates the document during tracking.
        let preview = drag?.preview
        var excluded = InlineText.editedIndex(in: editor)
        var stroke = editor.strokePreview
        var previewInPlace = false
        if let preview, case let .mark(i, false) = drag?.action {
            // An older patch must stay beneath every later redaction, even during a drag.
            if preview.tool == .blur {
                stroke = (i, preview)
                previewInPlace = true
            } else {
                excluded = i
            }
        }
        let overlay = preview?.tool == .overlay ? preview : nil
        doc.draw(in: ctx, excluding: excluded, zoom: zoom, preview: stroke, movingOverlay: overlay)
        if let mark = preview ?? draft ?? hint, overlay == nil, !previewInPlace, validGeometry(mark) {
            if mark.tool == .blur && mark.asset == nil {
                ctx.setFillColor(mintInk.withAlphaComponent(0.25).cgColor)
                let clipped = mark.rect.intersection(crop)
                if !clipped.isEmpty { ctx.fill(clipped) }
            } else {
                let frame = mark.tool == .spotlight ? crop : crop.union(mark.footprint)
                doc.draw(mark, in: ctx, bounds: frame)
            }
        }

        if let r = area {
            ctx.addRect(crop)
            ctx.addRect(r)
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.36).cgColor)
            ctx.drawPath(using: .eoFill)
        }
        ctx.restoreGState()

        // Draw in view coordinates so border, grips and text stay legible at any zoom.
        guard !InlineText.isEditing(in: editor) else { return }
        if hint == nil { drawHover(in: ctx) }
        let mark = preview ?? stroke?.mark ?? selection
        guard let rect = area ?? mark?.rect else { return }
        let r = screenRect(rect)
        ctx.saveGState()
        let whiteGrips = area == nil && (mark?.tool.hasBoxHandles == true || mark?.tool == .arrow)
        if !whiteGrips {
            ctx.setLineWidth(1)
            ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.72).cgColor)
            ctx.stroke(r)
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineDash(phase: 0, lengths: [5, 3])
            ctx.stroke(r)
            ctx.setLineDash(phase: 0, lengths: [])
        }
        ctx.setLineWidth(1)
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(whiteGrips ? 0.45 : 0.8).cgColor)
        ctx.setFillColor((whiteGrips ? NSColor.white : mintInk).cgColor)
        func handle(_ p: CGPoint, radius: CGFloat = 4) {
            let box = CGRect(origin: p, size: .zero).insetBy(dx: -radius, dy: -radius)
            if whiteGrips {
                ctx.addPath(CGPath(roundedRect: box, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
            } else {
                ctx.addEllipse(in: box)
            }
            ctx.drawPath(using: .fillStroke)
        }
        if area != nil || mark?.tool.hasBoxHandles == true {
            let radius = min(4, max(1.5, min(r.width, r.height) / 5))
            for edges in Edges.handles { handle(edges.position(in: r), radius: radius) }
        } else if let mark, mark.tool == .arrow {
            let radius = min(4, max(1.5, mark.a.distance(mark.b) * zoom / 5))
            for (_, point) in arrowGrips(mark) { handle(point, radius: radius) }
        } else if let mark, showsHandle(for: mark) {
            handle(screen(mark.b))
        }
        ctx.restoreGState()

        guard let area else { return }
        let ratio = editor.contrast.title
        let text = (dimensions(area) + (ratio.isEmpty ? "" : "  ·  Contrast " + ratio)) as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.black,
        ]
        let w = text.size(withAttributes: attrs).width + 16
        let y = r.minY >= 30 ? r.minY - 30 : r.maxY + 9
        let tag = CGRect(
            x: max(0, min(bounds.maxX - w, r.minX)), y: max(0, min(bounds.maxY - 21, y)), width: w, height: 21)
        selectionLabel = tag
        mintInk.setFill()
        NSBezierPath(roundedRect: tag, xRadius: 5, yRadius: 5).fill()
        text.draw(at: tag.origin.shifted(8, 3), withAttributes: attrs)
    }

    func make(_ t: Tool, _ a: CGPoint, _ b: CGPoint) -> Mark {
        Mark(
            tool: t, a: a, b: b, color: color, weight: weight, opacity: opacity, style: styles[t] ?? 0,
            font: prefs.string(forKey: "fontName") ?? "")
    }
    func addMark(_ m: Mark) {
        let old = doc.page
        if m.tool == .counter { doc.page.lastCounter = Int(m.text) }
        let inserted = doc.insert(m)
        doc.page.extend(m.footprint)
        clear()
        selected = inserted
        // Keep an explicitly chosen drawing tool ready for the next stroke.
        if m.tool != tool { tool = .select }
        doc.commit(old)
        refresh()
    }
    func edit(_ f: (inout Mark) -> Void) {
        guard let i = selected, selection != nil else { return }
        let old = doc.page
        f(&doc.page.marks[i])
        let m = doc.page.marks[i]
        if m.tool == .counter, m.text != old.marks[i].text { doc.page.lastCounter = Int(m.text) }
        doc.page.extend(m.footprint)
        doc.commit(old)
        refresh()
    }
    func remove() {
        guard let i = selected, selection != nil else {
            area = nil
            refresh()
            return
        }
        let old = doc.page
        doc.page.marks.remove(at: i)
        clear()
        doc.commit(old)
        refresh()
    }
    func overlay(_ bitmap: CGImage) {
        InlineText.commit(in: editor)
        var r = bitmap.pixels
        if let area {
            r = area
        } else {
            let ratio = min(1, min(crop.width / r.width, crop.height / r.height))
            r.size = CGSize(width: max(1, round(r.width * ratio)), height: max(1, round(r.height * ratio)))
            r.origin = CGPoint(x: floor(crop.midX - r.width / 2), y: floor(crop.midY - r.height / 2))
        }
        var m = make(.overlay, r.origin, r.endPoint)
        // A bitmap already includes the source opacity. Drawing defaults apply to new strokes.
        m.opacity = 1
        m.asset = doc.add(bitmap)
        addMark(m)
        fit()
    }
    func clamp(_ p: CGPoint) -> CGPoint {
        CGPoint(x: max(crop.minX, min(crop.maxX, p.x)), y: max(crop.minY, min(crop.maxY, p.y)))
    }
    func snapPoint(_ p: CGPoint, for t: Tool, ignore: Int? = nil) -> CGPoint {
        guard snap else { return p }
        var x = p.x, y = p.y, dx = 5 / zoom, dy = dx
        func consider(_ r: CGRect) {
            func target(_ v: CGFloat, _ value: CGFloat, _ best: inout CGFloat, _ distance: inout CGFloat) {
                let d = abs(v - value)
                if d < distance {
                    distance = d
                    best = v
                }
            }
            target(r.minX, p.x, &x, &dx)
            target(r.midX, p.x, &x, &dx)
            target(r.maxX, p.x, &x, &dx)
            target(r.minY, p.y, &y, &dy)
            target(r.midY, p.y, &y, &dy)
            target(r.maxY, p.y, &y, &dy)
        }
        consider(crop)
        for (i, m) in doc.page.marks.enumerated() where i != ignore && (!similar || m.tool == t) {
            consider(m.rect)
            if dx == 0 && dy == 0 { break }
        }
        return CGPoint(x: x, y: y)
    }
    func setHint() {
        hint = nil
        guard doc.base.pixels.contains(hover), crop.contains(hover) else {
            needsDisplay = true
            return
        }
        if let vertical = measuring {
            let span = map().span(at: hover, vertical: vertical, tolerance: rulerTolerance).intersection(crop)
            guard !span.isNull else {
                needsDisplay = true
                return
            }
            var m = make(
                .ruler, vertical ? CGPoint(x: hover.x, y: span.minY) : CGPoint(x: span.minX, y: hover.y),
                vertical ? CGPoint(x: hover.x, y: span.maxY) : CGPoint(x: span.maxX, y: hover.y))
            m.text = rulerLabel(m.a, m.b)
            hint = m
        } else if let v = guideVertical {
            hint = make(
                .guide, v ? CGPoint(x: hover.x, y: crop.minY) : CGPoint(x: crop.minX, y: hover.y),
                v ? CGPoint(x: hover.x, y: crop.maxY) : CGPoint(x: crop.maxX, y: hover.y))
        }
        needsDisplay = true
    }

    // MARK: - Hit testing and gesture start

    private func showsHandle(for mark: Mark) -> Bool {
        // A dot has nothing to scale. While inking, let a new stroke start
        // right where the last one ended.
        if mark.tool == .pen { return tool != .pen && mark.a != mark.b }
        return mark.tool != .text
    }

    private func markHandle(at point: CGPoint) -> MarkHandle? {
        guard area == nil, let mark = selection, showsHandle(for: mark) else { return nil }
        if mark.tool.hasBoxHandles {
            // Leave the rest of the border available for moving the mark.
            let r = screenRect(mark.rect)
            let hit = edges(at: point, of: r)
            guard !hit.isEmpty, hit.position(in: r).distance(point) < 9 else { return nil }
            return .box(hit)
        }
        if mark.tool != .arrow { return screen(mark.b).distance(point) < 9 ? .end : nil }
        let nearest = arrowGrips(mark).min { $0.point.distance(point) < $1.point.distance(point) }
        guard let nearest, nearest.point.distance(point) < 9 else { return nil }
        return nearest.handle
    }

    private func arrowGrips(_ mark: Mark) -> [(handle: MarkHandle, point: CGPoint)] {
        // At t = 1/2 a quadratic is halfway from the chord midpoint to its control.
        let mid = mark.rect.middle, control = mark.quadraticControl ?? mid
        let bend = CGPoint(x: (mid.x + control.x) / 2, y: (mid.y + control.y) / 2)
        return [(.start, screen(mark.a)), (.end, screen(mark.b)), (.bend, screen(bend))]
    }

    private enum Target {
        case pan, zoom, label, hint(Mark), region, marquee(Edges), mark(Int, MarkHandle?), canvas
    }

    // Hover and mouse-down must agree, including when a drawing tool stays
    // active after an edit. Test grips before bodies, and bodies before creation.
    private func target(at point: CGPoint, flags: NSEvent.ModifierFlags, doubleClick: Bool = false) -> Target {
        if space { return .pan }
        if zoomHeld { return .zoom }
        if area != nil, selectionLabel.contains(point) { return .label }
        if let hint { return .hint(hint) }
        if tool == .select {
            if flags.contains(.command) {
                let p = pixel(at: point)
                if crop.contains(p), doc.base.pixels.contains(p) { return .region }
            }
            if let area {
                let r = screenRect(area)
                let hit = edges(at: point, of: r)
                if !hit.isEmpty || r.contains(point) { return .marquee(hit) }
            }
        }
        if let handle = markHandle(at: point), let selected { return .mark(selected, handle) }
        let selecting = tool == .select || flags.contains(.option)
        if tool == .blur && !selecting && !doubleClick { return .canvas }
        // Keep subpixel precision for hit testing. Only the eventual edit
        // snaps to image pixels, even at high magnification.
        if let index = hitMark(at: imagePosition(point), selecting: selecting) {
            return .mark(index, nil)
        }
        return .canvas
    }

    // Match Ink's inset stroke, including the clear corners of an ellipse.
    // Leave room to start a stroke even when the opening is small on screen.
    private func hitsOutline(_ mark: Mark, at point: CGPoint, padding: CGFloat) -> Bool {
        let box = mark.rect, weight = min(16, max(1, mark.weight))
        guard !Ink.fillsShape(mark) else { return true }
        let opening = min(box.width, box.height) - 2 * weight
        let frame = box.insetBy(dx: weight / 2, dy: weight / 2)
        let path: CGPath
        if mark.tool == .oval {
            path = CGPath(ellipseIn: frame, transform: nil)
        } else if mark.style == 1 {
            let r = min(3 * weight, frame.width / 2, frame.height / 2)
            path = CGPath(roundedRect: frame, cornerWidth: r, cornerHeight: r, transform: nil)
        } else {
            path = CGPath(rect: frame, transform: nil)
        }
        let width = weight + 2 * min(padding, opening / 4)
        return path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .miter, miterLimit: 10)
            .contains(point)
    }

    // Render only the clicked pixel so the hit area follows rotation, scaling
    // and clipping exactly, even when a sparse text patch has large holes.
    private func coversPixel(_ mark: Mark, at point: CGPoint) -> Bool {
        guard mark.rect.contains(point),
            let pixel = Raster.render(
                size: CGSize(width: 1, height: 1),
                draw: { context in
                    context.translateBy(x: -floor(point.x), y: -floor(point.y))
                    doc.draw(mark, in: context, bounds: crop)
                })
        else { return false }
        return PixelMap(pixel).color(at: .zero).alphaComponent > 0
    }

    private func hitMark(at p: CGPoint, selecting: Bool) -> Int? {
        var nearby: Int?
        for index in doc.page.marks.indices.reversed() {
            let m = doc.page.marks[index]
            let label = m.tool == .text || m.tool == .counter
            if !selecting {
                // Pasted images and pixel edits are drawing surfaces. Keep
                // Select and Option-drag available to manipulate those layers.
                if m.tool == .overlay || m.tool == .blur { continue }
                // Keep drawing over previous strokes without depositing a
                // stray dot on the first click of a label edit.
                if (tool == .pen || tool == .blur) && !label { continue }
            }
            let mask = m.visibleMask
            if let mask, !mask.contains(p) { continue }
            let padding = (label ? 8 : 6) / zoom
            var box = m.rect
            if m.tool == .arrow, let control = m.quadraticControl {
                box = box.union(CGRect(between: m.a, control))
            }
            switch m.tool {
            case .arrow, .line, .ruler, .guide, .pen:
                let tolerance = max(padding, m.weight * (m.tool == .pen && m.style == 1 ? 1.5 : 1))
                guard box.insetBy(dx: -tolerance, dy: -tolerance).contains(p) else { continue }
                let path: CGPath
                if m.tool == .pen, let first = m.points.first {
                    guard let stroke = Ink.penPath(m) else {
                        if first.distance(p) <= tolerance { return index }
                        continue
                    }
                    path = stroke
                } else {
                    path = m.segmentPath
                }
                let stroke = path.copy(
                    strokingWithWidth: 2 * tolerance, lineCap: .round, lineJoin: .round, miterLimit: 1)
                if stroke.contains(p) { return index }
            default:
                let visible = mask.map { box.intersection($0) } ?? box
                guard !visible.isEmpty, visible.insetBy(dx: -padding, dy: -padding).contains(p) else { continue }
                if m.tool == .blur, m.isolatedText == true, !coversPixel(m, at: p) { continue }
                let outline = (m.tool == .rect && m.style != 2) || (m.tool == .oval && m.style != 1)
                if outline, !selecting, tool == .arrow || tool == .line {
                    guard hitsOutline(m, at: p, padding: padding) else { continue }
                }
                // A label inside a frame wins over its draggable interior or a neighbor's padding.
                let hollow = outline || m.tool == .spotlight
                let inset = m.weight + padding
                if visible.contains(p) && !(hollow && box.insetBy(dx: inset, dy: inset).contains(p)) {
                    if m.tool == .overlay, let nearby { return nearby }
                    return index
                }
                if nearby == nil { nearby = index }
            }
        }
        return nearby
    }

    private func updateCursor(at point: CGPoint, flags: NSEvent.ModifierFlags) {
        // A text view above the canvas manages its own insertion cursor.
        guard !subviews.contains(where: { !$0.isHidden && $0.frame.contains(point) }) else {
            hoveredMark = nil
            return
        }
        if drag != nil {
            cursor(at: point, flags: flags).set()
            return
        }
        let hit = target(at: point, flags: flags)
        if case let .mark(index, nil) = hit, index != selected {
            hoveredMark = index
        } else {
            hoveredMark = nil
        }
        cursor(for: hit, flags: flags).set()
    }
    private func resamplePointer() {
        guard let pointer, bounds.contains(pointer) else { return }
        hover = pixel(at: pointer)
        if measuring != nil || guideVertical != nil { setHint() }
        if !InlineText.isEditing(in: editor), doc.base.pixels.contains(hover) {
            editor.sample(map().color(at: hover))
        }
    }
    override func mouseEntered(with e: NSEvent) {
        mouseMoved(with: e)
    }
    override func mouseMoved(with e: NSEvent) {
        guard let editor, drag == nil else { return }
        let p = local(e)
        if let control = editor.controlCursor(at: e.locationInWindow) {
            control.set()
            clearHover()
            return
        }
        guard visibleRect.contains(p) else { return }
        pointer = p
        resamplePointer()
        updateCursor(at: p, flags: e.modifierFlags)
    }
    override func mouseExited(with event: NSEvent) {
        if drag == nil { (editor?.controlCursor(at: event.locationInWindow) ?? .arrow).set() }
        clearHover()
    }
    private func clearHover() {
        guard pointer != nil || hoveredMark != nil || hint != nil else { return }
        pointer = nil
        hoveredMark = nil
        hint = nil
        needsDisplay = true
    }

    override func mouseDown(with e: NSEvent) {
        guard drag == nil else { return }
        InlineText.commit(in: editor)
        window?.makeFirstResponder(self)
        let point = local(e), flags = e.modifierFlags
        origin = image(point)
        pointer = point
        hover = pixel(at: point)
        let copy = flags.contains(.option)
        switch target(at: point, flags: flags, doubleClick: e.clickCount == 2) {
        case .pan:
            beginPan(e)
            return
        case .zoom:
            initialOffset = offset
            drag = Drag(.zoom(out: copy), at: point, on: self)
            return
        case .label:
            editor.run(copy ? "contrast" : "units")
            return
        case .hint(let hint):
            addMark(hint)
            return
        case .region:
            clear()
            let region = map().select(at: hover).intersection(crop)
            area = region.isEmpty ? nil : region
            refresh()
            return
        case .marquee(let hit):
            moveArea = area
            drag = Drag(hit.isEmpty ? .moveMarquee : .marquee(hit), at: point, on: self)
            cursor(at: point, flags: flags).set()
            return
        case .mark(let i, let handle):
            let type = doc.page.marks[i].tool
            if e.clickCount == 2 && !copy && (type == .text || type == .counter) {
                clear()
                selected = i
                refresh()
                editor.text(at: hover, index: i)
                return
            }
            if copy && !canExtractLayer(at: i) { return }
            drag = Drag(.mark(i, copy: copy), at: point, on: self)
            drag?.handle = copy ? nil : handle
            area = nil
            selected = i
            moving = doc.page
            cursor(at: point, flags: flags).set()
            refresh()
            return
        case .canvas: break
        }

        if tool == .select {
            drag = Drag(.marquee([]), at: point, on: self)
            drag?.rawArea = nil
            origin = clamp(origin)
        } else if tool == .text {
            clear()
            editor.text(at: hover)
            return
        } else if tool == .counter {
            let radius = weight * 4 + 8
            var m = make(.counter, origin.shifted(-radius, -radius), origin.shifted(radius, radius))
            let counters = doc.page.marks.lazy.filter { $0.tool == .counter }.compactMap { Int($0.text) }
            let last =
                doc.page.lastCounter.flatMap { (0...99).contains($0) ? $0 : nil }
                ?? counters.last(where: { (0...99).contains($0) }) ?? 0
            m.text = String((last + 1) % 100)
            addMark(m)
            return
        } else {
            drag = Drag(.draw, at: point, on: self)
            if tool != .pen && !flags.contains(.control) { origin = snapPoint(origin, for: tool) }
            draft = make(tool, origin, origin)
            if tool == .pen { draft?.points = [origin] }
        }
        area = nil
        selected = nil
        refresh()
    }

    // MARK: - Smart marquee

    private func updateMarquee(_ drag: Drag, edges: Edges, end: CGPoint, flags: NSEvent.ModifierFlags) {
        let shift = flags.contains(.shift)
        let box: CGRect
        if let start = moveArea {
            box = resized(start, edges: edges, to: end, shift: shift)
        } else {
            let tip = shift ? square(from: origin, to: end, bounded: true) : clamp(end)
            box = CGRect(between: origin, tip).integral.intersection(crop)
        }
        drag.rawArea = box.isEmpty ? nil : box
        if flags.contains(.option), !box.isEmpty, doc.base.pixels.contains(box) {
            if drag.fitRequest != box {
                drag.fitRequest = box
                previewFit(drag, edges: edges)
            }
        } else {
            drag.fitRequest = nil
            area = drag.rawArea
        }
    }

    private func previewFit(_ drag: Drag, edges: Edges) {
        guard let box = drag.fitRequest else { return }
        let pixels = map()
        if box.width * box.height <= 128_000 {
            area = edges.fitting(pixels.adjust(box), in: box)
            return
        }
        // PixelMap is immutable. Keep at most one large scan in flight and
        // coalesce intermediate requests while the pointer keeps moving.
        area = box
        guard !drag.fitting else { return }
        drag.fitting = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak drag] in
            let fit = pixels.adjust(box)
            DispatchQueue.main.async {
                guard let self, self.editor != nil, let drag, self.drag === drag else { return }
                drag.fitting = false
                guard let requested = drag.fitRequest else { return }
                if requested != box {
                    self.previewFit(drag, edges: edges)
                } else {
                    self.area = edges.fitting(fit, in: box)
                }
                self.needsDisplay = true
            }
        }
    }

    private func finishMarquee(_ drag: Drag, edges: Edges) {
        if !drag.moved, !edges.isEmpty, !edges.corner, let box = moveArea, doc.base.pixels.contains(box) {
            area = edges.fitting(map().adjust(box), in: box)
        } else if drag.fitting, let box = drag.fitRequest {
            // The next command (for example Return to crop) needs the exact fit.
            area = edges.fitting(map().adjust(box), in: box)
        }
    }

    override func flagsChanged(with e: NSEvent) {
        if drag == nil {
            window?.invalidateCursorRects(for: self)
            let point = local(e)
            if let control = editor.controlCursor(at: e.locationInWindow) {
                control.set()
            } else if visibleRect.contains(point) {
                updateCursor(at: point, flags: e.modifierFlags)
            }
        }
        if let drag, drag.moved, !space {
            let end = image(drag.last)
            switch drag.action {
            case let .marquee(edges): updateMarquee(drag, edges: edges, end: end, flags: e.modifierFlags)
            case .draw where draft?.tool != .pen: updateDraft(to: end, flags: e.modifierFlags)
            case let .mark(i, _): updateMark(drag, index: i, end: end, flags: e.modifierFlags)
            default: break
            }
            needsDisplay = true
        }
        super.flagsChanged(with: e)
    }

    // MARK: - Drawing and editing annotations

    private func constrained(_ p: CGPoint, from a: CGPoint, tool: Tool, shift: Bool) -> CGPoint {
        guard shift || tool == .magnify else { return p }
        if tool == .arrow || tool == .line || tool == .ruler {
            let dx = p.x - a.x, dy = p.y - a.y
            let angle = (atan2(dy, dx) / (.pi / 4)).rounded() * (.pi / 4)
            let length = hypot(dx, dy)
            return a.shifted(cos(angle) * length, sin(angle) * length)
        }
        return square(from: a, to: p, bounded: false)
    }

    private func rulerLabel(_ a: CGPoint, _ b: CGPoint) -> String {
        "\(Int(round(a.distance(b) / unit))) \(pointUnits ? "pt" : "px")"
    }

    private func validGeometry(_ m: Mark) -> Bool {
        switch m.tool {
        case .pen: return true
        case .line, .arrow, .ruler, .guide: return m.a.distance(m.b) >= 1
        default: return !m.rect.isEmpty
        }
    }

    private func updateDraft(to end: CGPoint, flags: NSEvent.ModifierFlags) {
        if draft?.tool == .pen {
            guard let r = draft?.rect, draft?.points.last != end else { return }
            draft?.points.append(end)
            draft?.a = CGPoint(x: min(r.minX, end.x), y: min(r.minY, end.y))
            draft?.b = CGPoint(x: max(r.maxX, end.x), y: max(r.maxY, end.y))
            return
        }
        guard let type = draft?.tool else { return }
        let p = flags.contains(.control) ? end : snapPoint(end, for: type)
        let tip = constrained(p, from: origin, tool: type, shift: flags.contains(.shift))
        draft?.b = tip
        if type == .ruler { draft?.text = rulerLabel(origin, tip) }
    }

    private func resizeBox(
        _ mark: inout Mark, start: Mark, edges: Edges, dx: CGFloat, dy: CGFloat, shift: Bool,
        snapped: (CGPoint) -> CGPoint
    ) {
        // Bind each coordinate at mouse-down. Either endpoint can own the
        // left/top side, even after crossing the anchor and moving with Space.
        let xOnA = edges.contains(.left) == (start.a.x < start.b.x)
        let yOnA = edges.contains(.top) == (start.a.y < start.b.y)
        var fixed = CGPoint(x: xOnA ? mark.b.x : mark.a.x, y: yOnA ? mark.b.y : mark.a.y)
        let handle = CGPoint(x: xOnA ? mark.a.x : mark.b.x, y: yOnA ? mark.a.y : mark.b.y)
        let movesX = !edges.isDisjoint(with: [.left, .right])
        let movesY = !edges.isDisjoint(with: [.top, .bottom])
        let p = snapped(handle.shifted(dx, dy))
        var tip = CGPoint(x: movesX ? p.x : handle.x, y: movesY ? p.y : handle.y)
        guard tip != handle else { return }

        if mark.tool == .magnify || shift {
            // Corners keep the opposite corner fixed. A side grip keeps
            // the opposite midpoint fixed and grows evenly across that axis.
            let ratio = mark.tool == .magnify || start.rect.isEmpty ? 1 : start.rect.width / start.rect.height
            let w = tip.x - fixed.x, h = tip.y - fixed.y
            if !movesX {
                let half = abs(h) * ratio / 2
                fixed.x = mark.rect.midX - half
                tip.x = mark.rect.midX + half
            } else if !movesY {
                let half = abs(w) / ratio / 2
                fixed.y = mark.rect.midY - half
                tip.y = mark.rect.midY + half
            } else if tip.y == handle.y || (tip.x != handle.x && abs(w) >= abs(h) * ratio) {
                // A purely horizontal or vertical corner drag can also shrink.
                tip.y = fixed.y + copysign(abs(w) / ratio, h)
            } else {
                tip.x = fixed.x + copysign(abs(h) * ratio, w)
            }
        }
        mark.a = CGPoint(x: xOnA ? tip.x : fixed.x, y: yOnA ? tip.y : fixed.y)
        mark.b = CGPoint(x: xOnA ? fixed.x : tip.x, y: yOnA ? fixed.y : tip.y)
    }

    private func updateMark(_ drag: Drag, index: Int, end: CGPoint, flags: NSEvent.ModifierFlags) {
        guard let moving, moving.marks.indices.contains(index) else { return }
        let original = drag.rebasedMark ?? moving.marks[index]
        var mark = original
        let dx = end.x - origin.x, dy = end.y - origin.y
        drag.preview = drag.rebasedMark
        guard dx != 0 || dy != 0 else { return }
        func snapped(_ p: CGPoint) -> CGPoint {
            if flags.contains(.control) { return p }
            let q = snapPoint(p, for: original.tool, ignore: index)
            return CGPoint(x: dx == 0 ? p.x : q.x, y: dy == 0 ? p.y : q.y)
        }

        switch drag.handle {
        case .bend:
            // The control contributes half the displacement at the middle grip.
            let control = original.quadraticControl ?? original.rect.middle
            mark.bend = control.shifted(2 * dx, 2 * dy)
        case let .box(edges):
            resizeBox(
                &mark, start: moving.marks[index], edges: edges, dx: dx, dy: dy,
                shift: flags.contains(.shift), snapped: snapped)
            guard mark.a != original.a || mark.b != original.b else { return }
        case .start:
            mark.a = constrained(
                snapped(mark.a.shifted(dx, dy)), from: mark.b,
                tool: mark.tool, shift: flags.contains(.shift))
            guard mark.a != original.a else { return }
        case .end:
            var b = constrained(
                snapped(mark.b.shifted(dx, dy)), from: mark.a,
                tool: mark.tool, shift: flags.contains(.shift))
            if mark.tool == .pen {
                let w = mark.b.x - mark.a.x, h = mark.b.y - mark.a.y
                if w == 0 { b.x = mark.b.x }
                if h == 0 { b.y = mark.b.y }
                let sx = w == 0 ? 1 : (b.x - mark.a.x) / w
                let sy = h == 0 ? 1 : (b.y - mark.a.y) / h
                let a = mark.a
                mark.points = original.points.map { a.shifted(($0.x - a.x) * sx, ($0.y - a.y) * sy) }
            }
            guard b != original.b else { return }
            mark.b = b
            if mark.tool == .ruler { mark.text = rulerLabel(mark.a, mark.b) }
        case nil:
            let a = snapped(mark.a.shifted(dx, dy))
            guard a != original.a else { return }
            mark.translate(a.x - mark.a.x, a.y - mark.a.y)
        }
        if validGeometry(mark) { drag.preview = mark }
    }

    // Space after mouse-down translates the in-progress geometry, including
    // all freehand points. Rebase the anchor so drawing can resume in place.
    private func reposition(_ drag: Drag, from previous: CGPoint, to end: CGPoint) {
        let dx = end.x - previous.x, dy = end.y - previous.y
        guard dx != 0 || dy != 0 else { return }
        if draft != nil {
            draft?.translate(dx, dy)
            origin = origin.shifted(dx, dy)
        } else {
            let box = drag.rawArea ?? CGRect(origin: origin, size: .zero)
            let moved = translated(box, by: dx, dy)
            if moveArea != nil {
                moveArea = moved
                origin = end
            } else {
                origin = origin.shifted(moved.minX - box.minX, moved.minY - box.minY)
            }
            drag.fitRequest = nil
            drag.rawArea = moved.isEmpty ? nil : moved
            area = drag.rawArea
        }
    }

    private func trackDrag(_ drag: Drag, to point: CGPoint, flags: NSEvent.ModifierFlags) {
        guard point != drag.last else { return }
        if !drag.moved {
            let distance = point.distance(drag.start)
            switch drag.action {
            case .pan(right: true), .zoom: guard distance >= 3 else { return }
            case let .mark(index, _):
                guard distance >= 2 else { return }
                // Selecting a covered layer is harmless. Moving its pixels out
                // from under the cover would expose them in the preview and export.
                let resizingCounter = drag.handle != nil && selection?.tool == .counter
                guard resizingCounter ? canEditCaption(at: index) : canExtractLayer(at: index) else {
                    endDrag()
                    refresh()
                    return
                }
            default: break
            }
            drag.moved = true
        }
        let previous = image(drag.last)
        drag.last = point
        pointer = point
        let end = image(point)
        switch drag.action {
        case .pan:
            offset = initialOffset.shifted(point.x - drag.start.x, point.y - drag.start.y)
        case let .zoom(out):
            let dx = point.x - drag.start.x, dy = drag.start.y - point.y
            let distance = abs(dx) >= abs(dy) ? dx : dy
            let factor = pow(2, (out ? -distance : distance) / 160)
            let z = min(64, max(0.001, drag.startZoom * factor))
            let scale = z / drag.startZoom
            offset = drag.start.shifted(
                (initialOffset.x - drag.start.x) * scale, (initialOffset.y - drag.start.y) * scale)
            zoom = z
        case .moveMarquee:
            if let moveArea { area = translated(moveArea, by: end.x - origin.x, end.y - origin.y) }
        case let .mark(i, _):
            if space && drag.handle != nil, var mark = drag.preview ?? selection {
                mark.translate(end.x - previous.x, end.y - previous.y)
                drag.preview = mark
                drag.rebasedMark = mark
                origin = end
            } else {
                updateMark(drag, index: i, end: end, flags: flags)
            }
        case let .marquee(edges):
            if space {
                reposition(drag, from: previous, to: end)
            } else {
                updateMarquee(drag, edges: edges, end: end, flags: flags)
            }
        case .draw:
            if space { reposition(drag, from: previous, to: end) } else { updateDraft(to: end, flags: flags) }
        }
        switch drag.action {
        case .pan, .zoom: resamplePointer()
        default: hover = pixel(at: point)
        }
        // The canvas draws live dimensions. Update the toolbar and contrast
        // only once at the end of the gesture.
        needsDisplay = true
    }

    override func mouseDragged(with e: NSEvent) {
        guard let drag else { return }
        if case .pan(right: true) = drag.action { return }
        trackDrag(drag, to: local(e), flags: e.modifierFlags)
    }

    override func mouseUp(with e: NSEvent) {
        guard let drag else { return }
        if case .pan(right: true) = drag.action { return }
        guard drag.pageID == doc.page.id, drag.revision == doc.revision else {
            endDrag()
            refresh()
            return
        }
        let point = local(e)
        trackDrag(drag, to: point, flags: e.modifierFlags)
        let drawing = draft
        let old = moving
        if case let .marquee(edges) = drag.action { finishMarquee(drag, edges: edges) }
        endDrag()
        switch drag.action {
        case let .mark(i, copy):
            guard let old, selected == i, old.marks.indices.contains(i), doc.page.marks.indices.contains(i)
            else { break }
            let original = old.marks[i]
            let mark = drag.preview ?? original
            let moved = mark.a != original.a || mark.b != original.b || mark.bend != original.bend
            if !copy, mark.tool == .blur {
                guard moved else { break }
                doc.page.marks[i] = mark
                doc.page.extend(mark.footprint)
                doc.commit(old)
                break
            }
            // Only a click on the body of a lower mark can raise it without
            // moving it. A click or cancelled resize on a grip is a no-op.
            let raise =
                !drag.moved && !copy && drag.handle == nil && mark.tool != .text && mark.tool != .counter
                && canRaiseLayer(at: i)
            guard moved || raise else { break }
            if !copy { doc.page.marks.remove(at: i) }
            selected = doc.insert(mark)
            if moved { doc.page.extend(mark.footprint) }
            doc.commit(old)
        case .draw:
            if var m = drawing, validGeometry(m) {
                if m.tool == .arrow && e.modifierFlags.contains(.command) { (m.a, m.b) = (m.b, m.a) }
                if m.tool == .blur {
                    let r = m.rect.integral.intersection(crop)
                    if !r.isEmpty { editor.redact(r, mode: editor.blurMode) }
                } else {
                    addMark(m)
                    return
                }
            }
        case let .zoom(out):
            if !drag.moved {
                scale(out ? 0.5 : 2, at: point)
                return
            }
        default: break
        }
        refresh()
    }

    // MARK: - Pan, zoom and cancellation

    func beginPan(_ e: NSEvent) {
        guard drag == nil else { return }
        InlineText.commit(in: editor)
        pan = true
        origin = local(e)
        initialOffset = offset
        drag = Drag(.pan(right: e.type == .rightMouseDown), at: origin, on: self)
        window?.invalidateCursorRects(for: self)
    }

    override func rightMouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        beginPan(e)
    }
    override func rightMouseDragged(with e: NSEvent) {
        guard let drag, case .pan(right: true) = drag.action else { return }
        trackDrag(drag, to: local(e), flags: e.modifierFlags)
    }
    override func rightMouseUp(with e: NSEvent) {
        guard let drag, case .pan(right: true) = drag.action else { return }
        let point = local(e)
        trackDrag(drag, to: point, flags: e.modifierFlags)
        endDrag()
        if drag.moved {
            refresh()
            return
        }
        selectContextTarget(at: point)
        editor.contextMenu().popUp(positioning: nil, at: point, in: self)
    }

    func selectContextTarget(at point: CGPoint) {
        if let area, screenRect(area).contains(point) { return }
        area = nil
        selected = hitMark(at: imagePosition(point), selecting: true)
        refresh()
        displayIfNeeded()
    }

    override func cancelOperation(_ sender: Any?) {
        if drag != nil { cancelDrag() } else { super.cancelOperation(sender) }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
        if let newWindow {
            center.addObserver(
                self, selector: #selector(windowResigned), name: NSWindow.didResignKeyNotification,
                object: newWindow)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    @objc private func windowResigned(_ note: Notification) {
        guard editor != nil else { return }
        hoveredMark = nil
        space = false
        zoomHeld = false
        cancelDrag()
        window?.invalidateCursorRects(for: self)
    }

    override func magnify(with e: NSEvent) { scale(max(0.1, 1 + e.magnification), at: local(e)) }
    override func scrollWheel(with e: NSEvent) {
        if measuring != nil && e.scrollingDeltaY != 0 {
            let delta = e.scrollingDeltaY > 0 ? 1 : -1
            rulerTolerance = min(255, max(0, rulerTolerance + delta))
            setHint()
            editor.notify("Ruler tolerance " + String(rulerTolerance))
            return
        }
        if e.modifierFlags.contains(.command) || (prefs.bool(forKey: "wheelZoom") && !e.hasPreciseScrollingDeltas) {
            scale(pow(1.09, max(-6, min(6, e.scrollingDeltaY))), at: local(e))
        } else {
            offset = offset.shifted(e.scrollingDeltaX, e.scrollingDeltaY)
            resamplePointer()
            refresh()
        }
    }
    func nudge(_ e: NSEvent) {
        let n: CGFloat = e.modifierFlags.contains(.shift) ? 10 : 1
        let dx: CGFloat = e.keyCode == 123 ? -n : e.keyCode == 124 ? n : 0
        let dy: CGFloat = e.keyCode == 126 ? -n : e.keyCode == 125 ? n : 0
        let resize = e.modifierFlags.contains(.command)
        if let r = area {
            let next =
                resize
                ? CGRect(x: r.minX, y: r.minY, width: max(1, r.width + dx), height: max(1, r.height + dy))
                : r.offsetBy(dx: dx, dy: dy)
            if crop.contains(next) { area = next }
            refresh()
        } else if let original = selection {
            let resizingLabel = resize && (original.tool == .text || original.tool == .counter)
            guard let selected,
                resizingLabel ? canEditCaption(at: selected) : canExtractLayer(at: selected)
            else { return }
            var m = original
            if resize {
                if m.tool.hasBoxHandles {
                    // Resize the visible right/bottom edges even after a reverse draw or rotation.
                    let box = original.rect
                    resizeBox(
                        &m, start: original, edges: [.right, .bottom],
                        dx: max(dx, min(0, 1 - box.width)), dy: max(dy, min(0, 1 - box.height)),
                        shift: false, snapped: { $0 })
                } else {
                    let end = m.b.shifted(dx, dy)
                    if m.tool == .pen {
                        let a = m.a, w = m.b.x - a.x, h = m.b.y - a.y
                        let sx = w == 0 ? 1 : (end.x - a.x) / w, sy = h == 0 ? 1 : (end.y - a.y) / h
                        m.points = m.points.map { a.shifted(($0.x - a.x) * sx, ($0.y - a.y) * sy) }
                        m.b = CGPoint(x: w == 0 ? m.b.x : end.x, y: h == 0 ? m.b.y : end.y)
                    } else {
                        m.b = end
                    }
                    if m.tool == .ruler { m.text = rulerLabel(m.a, m.b) }
                }
                guard validGeometry(m), m.a != original.a || m.b != original.b else { return }
            } else {
                m.translate(dx, dy)
            }
            edit { $0 = m }
        } else {
            hintKey = e.keyCode
            guideVertical = nil
            measuring = dy != 0
            setHint()
        }
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command],
            event.charactersIgnoringModifiers?.lowercased() == "r", let mark = selection,
            [Tool.rect, .oval].contains(mark.tool)
        {
            guard !isDraggingMark else { return true }
            edit {
                $0.style = $0.tool == .rect ? 3 : 2
                $0.sketchSeed = UInt32.random(in: 1...UInt32.max)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
    override func keyDown(with e: NSEvent) {
        let k = e.charactersIgnoringModifiers?.lowercased() ?? ""
        let flags = e.modifierFlags
        if (123...126).contains(e.keyCode) {
            // A key repeat must not edit the saved mark underneath a drag preview.
            guard drag == nil else { return }
            if flags.contains(.option), selection?.tool == .pen, [125, 126].contains(e.keyCode) {
                edit { $0.smoothing = max(0, min(5, ($0.smoothing ?? 1) + (e.keyCode == 126 ? 1 : -1))) }
                editor.notify("Smoothing " + String(selection?.smoothing ?? 1))
            } else {
                nudge(e)
            }
            return
        }
        if e.keyCode == 53 {
            guard !e.isARepeat else { return }
            if editor.cancelStrokeTracking() { return }
            if drag != nil {
                cancelDrag()
            } else if selection != nil || area != nil || tool != .select || draft != nil {
                choose(.select)
            } else {
                editor.run("escape")
            }
            return
        }
        if e.keyCode == 51 || e.keyCode == 117 {
            // An erase selects its new cover. A held key must not immediately remove it.
            guard !e.isARepeat else { return }
            if let area { editor.redact(area, mode: 1) } else { remove() }
            return
        }
        if e.keyCode == 48 {
            editor.copyColor(darkest: flags.contains(.shift))
            return
        }
        if e.keyCode == 36 || e.keyCode == 76 {
            if flags.contains(.command) {
                editor.nextStyle()
            } else if area != nil {
                editor.run("crop")
            } else if let i = selected, selection?.tool == .text {
                editor.text(at: hover, index: i)
            }
            return
        }
        if flags.contains(.option) && ["s", "d"].contains(k) {
            hintKey = e.keyCode
            measuring = nil
            guideVertical = k == "s"
            setHint()
            return
        }
        if flags.contains(.command) {
            super.keyDown(with: e)
            return
        }
        if let number = Int(k), let m = selection {
            guard !isDraggingMark else { return }
            if m.tool == .counter {
                guard let selected, canEditCaption(at: selected) else { return }
                let value = e.timestamp - digitTime < 1 ? (pendingDigit ?? 0) * 10 + number : number
                digitTime = e.timestamp
                pendingDigit = value >= 10 ? nil : number
                edit { $0.text = String(value) }
                return
            }
            if m.tool == .spotlight || m.tool == .overlay {
                let change = StrokeChange.opacity(number == 0 ? 1 : CGFloat(number) / 10)
                if let mark = change.preview(of: m) { edit { $0 = mark } }
                return
            }
        }
        switch k {
        case " ":
            hoveredMark = nil
            space = true
            window?.invalidateCursorRects(for: self)
        case "z":
            hoveredMark = nil
            zoomKey = e.keyCode
            zoomHeld = true
            window?.invalidateCursorRects(for: self)
        case "q", "w":
            if let r = area {
                zoom = 8
                center(k == "q" ? r.origin : r.endPoint)
            }
        case "p": toggleUnits()
        case "[", "]", "{", "}":
            if let r = area {
                let d: CGFloat = (e.keyCode == 33 ? 1 : -1) * (flags.contains(.shift) ? 10 : 1)
                if r.width > 2 * d && r.height > 2 * d {
                    area = r.insetBy(dx: d, dy: d).intersection(crop)
                    refresh()
                }
            }
        case "k": editor.run("backdrop")
        case "b" where area != nil: editor.run("blur")
        case "a" where area != nil: editor.run("adjust")
        case "c" where area != nil: editor.copyColor(average: true)
        case "1", "2":
            hintKey = e.keyCode
            guideVertical = nil
            measuring = k == "2"
            setHint()
        case "x": editor.run("ocr")
        default:
            if e.keyCode == 120 {
                editor.run("upload")
            } else if let t = Tool.allCases.first(where: { !k.isEmpty && $0.key == k }) {
                choose(t)
            } else {
                super.keyDown(with: e)
            }
        }
    }
    override func keyUp(with e: NSEvent) {
        if e.keyCode == 49 {
            space = false
            window?.invalidateCursorRects(for: self)
        }
        if e.keyCode == zoomKey {
            zoomKey = nil
            zoomHeld = false
            window?.invalidateCursorRects(for: self)
        }
        if e.keyCode == hintKey {
            hintKey = nil
            measuring = nil
            guideVertical = nil
            hint = nil
            needsDisplay = true
        }
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let image = readPasteboard(sender.draggingPasteboard) else { return false }
        if NSEvent.modifierFlags.contains(.option) { overlay(image) } else { editor.open(image) }
        return true
    }
}
