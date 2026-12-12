import AppKit

extension CGRect {
    var middle: CGPoint { CGPoint(x: midX, y: midY) }
    var endPoint: CGPoint { CGPoint(x: maxX, y: maxY) }
    init(between a: CGPoint, _ b: CGPoint) {
        self.init(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
}
extension CGPoint {
    func shifted(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: self.x + x, y: self.y + y) }
    func distance(_ other: CGPoint) -> CGFloat { hypot(x - other.x, y - other.y) }
}
extension CGImage {
    var pixels: CGRect { CGRect(x: 0, y: 0, width: width, height: height) }
}
extension Mark {
    mutating func transform(_ f: (CGPoint) -> CGPoint) {
        a = f(a)
        b = f(b)
        bend = bend.map(f)
        points = points.map(f)
    }
    mutating func translate(_ dx: CGFloat, _ dy: CGFloat) {
        transform { $0.shifted(dx, dy) }
        mask = mask?.offsetBy(dx: dx, dy: dy)
        maskFrame = maskFrame?.offsetBy(dx: dx, dy: dy)
    }

    var visibleMask: CGRect? {
        // A ruler keeps its original layout area in maskFrame and clips the badge in place.
        guard tool != .ruler, let mask, let frame = maskFrame, frame != rect else { return mask }
        guard !mask.isEmpty, !frame.isEmpty, !rect.isEmpty else { return .zero }
        let visible = mask.intersection(frame)
        guard !visible.isEmpty else { return .zero }
        let sx = rect.width / frame.width, sy = rect.height / frame.height
        return CGRect(
            x: rect.minX + (visible.minX - frame.minX) * sx,
            y: rect.minY + (visible.minY - frame.minY) * sy,
            width: visible.width * sx, height: visible.height * sy)
    }

    var quadraticControl: CGPoint? {
        // Match the default bend of Ink's Bent arrow until the user edits it.
        guard bend == nil, tool == .arrow, style == 4 else { return bend }
        return rect.middle.shifted((b.y - a.y) * 0.4, (a.x - b.x) * 0.4)
    }

    var segmentPath: CGPath {
        let path = CGMutablePath()
        path.move(to: a)
        if let control = quadraticControl {
            path.addQuadCurve(to: b, control: control)
        } else {
            path.addLine(to: b)
        }
        return path
    }

    var footprint: CGRect {
        let pad: CGFloat =
            [.counter, .text, .overlay, .blur, .guide, .ruler, .spotlight].contains(tool) ? 0 : weight * 1.5
        var r = rect
        if tool == .arrow, quadraticControl != nil {
            // A control far outside the image can still put the entire curve inside it.
            r = segmentPath.boundingBoxOfPath
        } else if let bend {
            r = r.union(CGRect(between: a, bend))
        }
        return r.insetBy(dx: -pad, dy: -pad).integral
    }
}
extension Page {
    var keys: Set<UUID> { Set(marks.compactMap(\.asset)).union([base]) }
    mutating func extend(_ r: CGRect) {
        let joined = crop.union(r.integral)
        if let w = Int(exactly: joined.width), let h = Int(exactly: joined.height), Raster.fits(w, h) {
            crop = joined
        }
    }
}

final class Document {
    var page: Page
    var assets: [UUID: CGImage]
    private var past = [Page](), future = [Page]()
    var canUndo: Bool { !past.isEmpty }
    var canRedo: Bool { !future.isEmpty }
    var onCommit: (() -> Void)?
    var revision = 0
    // Completing a pending cover changes pixels, but keeps append geometry
    // and user edits intact. Output snapshots still use the stricter revision.
    private(set) var editRevision = 0
    var base: CGImage { assets[page.base]! }
    init(page: Page, assets: [UUID: CGImage]) {
        self.page = page
        self.assets = assets
    }
    convenience init(_ image: CGImage, scale: CGFloat = 1, source: String = "") {
        let id = UUID()
        self.init(page: Page(base: id, crop: image.pixels, scale: scale, source: source), assets: [id: image])
    }
    func add(_ image: CGImage) -> UUID {
        let key = UUID()
        assets[key] = image
        return key
    }
    // Replace an interim solid cover in all undo states that still refer to it.
    func finishRedaction(_ id: UUID, with image: CGImage) {
        guard assets[id] != nil else { return }
        let key = add(image)
        func update(_ page: inout Page) {
            for i in page.marks.indices where page.marks[i].asset == id { page.marks[i].asset = key }
        }
        update(&page)
        for i in past.indices { update(&past[i]) }
        for i in future.indices { update(&future[i]) }
        assets[id] = nil
        changed(userEdit: false)
    }
    func insert(_ m: Mark) -> Int {
        let i =
            m.tool == .overlay
            ? (page.marks.firstIndex { $0.tool != .overlay } ?? page.marks.count) : page.marks.count
        page.marks.insert(m, at: i)
        return i
    }
    func commit(_ before: Page) {
        past.append(before)
        future.removeAll()
        if past.count > 100 { past.removeFirst() }
        if assets.count > 1 {
            var referenced = page.keys
            var cost = referenced.reduce(0) { $0 + bytes($1) }
            for i in past.indices.reversed() {
                let extra = past[i].keys.subtracting(referenced)
                cost += extra.reduce(0) { $0 + bytes($1) }
                if cost > 192 * 1024 * 1024 && i < past.count - 1 {
                    past.removeFirst(i + 1)
                    break
                }
                referenced.formUnion(extra)
            }
            assets = assets.filter { referenced.contains($0.key) }
        }
        changed()
    }
    private func bytes(_ key: UUID) -> Int {
        guard let i = assets[key] else { return 0 }
        return i.bytesPerRow * i.height
    }
    private var thumbnail: NSImage?
    func menuThumbnail() -> NSImage? {
        if let thumbnail { return thumbnail }
        let scale = min(96 / page.crop.width, 64 / page.crop.height)
        let size = CGSize(
            width: max(1, round(page.crop.width * scale)), height: max(1, round(page.crop.height * scale)))
        guard
            let image = Raster.render(
                size: size,
                draw: { context in
                    // Use the rounded target dimensions, including the minimum one-pixel axis.
                    context.scaleBy(x: size.width / page.crop.width, y: size.height / page.crop.height)
                    context.translateBy(x: -page.crop.minX, y: -page.crop.minY)
                    draw(in: context, zoom: scale)
                })
        else { return nil }
        let icon = NSImage(cgImage: image, size: CGSize(width: size.width / 2, height: size.height / 2))
        thumbnail = icon
        return icon
    }
    private func changed(userEdit: Bool = true) {
        if userEdit { editRevision &+= 1 }
        thumbnail = nil
        revision &+= 1
        onCommit?()
    }
    func undo(_ redo: Bool = false) {
        if redo {
            guard let p = future.popLast() else { return }
            past.append(page)
            page = p
        } else {
            guard let p = past.popLast() else { return }
            future.append(page)
            page = p
        }
        changed()
    }
    func replace(_ image: CGImage) {
        let old = page
        page.base = add(image)
        page.baseMask = nil
        page.marks = []
        page.crop = image.pixels
        commit(old)
    }
    /// Flatten the visible page after confirmation. Drop undo and redo snapshots
    /// together, including any covers still awaiting a recognition callback.
    func rasterize() -> Bool {
        guard let image = rendered() else { return false }
        let id = UUID()
        page.base = id
        page.baseMask = nil
        page.marks.removeAll()
        page.crop = image.pixels
        past.removeAll()
        future.removeAll()
        assets = [id: image]
        changed()
        return true
    }

    /// Pixel edits must never bake movable drawings or pasted overlays into a patch.
    /// Previous redactions remain part of the source to keep overlapping edits safe.
    func redactionSource(_ region: CGRect) -> CGImage? {
        let box = region.integral
        guard !region.isEmpty, page.crop.contains(box) else { return nil }
        return Raster.render(size: box.size) { context in
            context.translateBy(x: -box.minX, y: -box.minY)
            context.saveGState()
            if let mask = page.baseMask { context.clip(to: mask) }
            Raster.draw(base, in: base.pixels, context: context)
            context.restoreGState()
            drawRedactions(in: context)
        }
    }

    /// Append at native pixel size without inheriting the last drawing opacity.
    func appendCapture(_ image: CGImage) -> Bool {
        let before = page
        let rect = image.pixels.offsetBy(dx: page.crop.maxX, dy: page.crop.minY)
        page.extend(rect)
        guard page.crop.contains(rect) else { return false }
        let overlay = Mark(tool: .overlay, a: rect.origin, b: rect.endPoint, asset: add(image))
        _ = insert(overlay)
        commit(before)
        return true
    }

    func crop(to rect: CGRect) {
        let box = rect.integral.intersection(page.crop)
        guard !box.isEmpty else { return }
        let before = page
        func constrain(_ mask: CGRect?) -> CGRect {
            let visible = (mask ?? box).intersection(box)
            return visible.isEmpty ? .zero : visible
        }
        page.crop = box
        page.baseMask = constrain(page.baseMask)
        for i in page.marks.indices {
            let mark = page.marks[i]
            page.marks[i].mask = constrain(mark.visibleMask)
            if mark.tool == .overlay || mark.tool == .blur { page.marks[i].maskFrame = mark.rect }
            if mark.tool == .ruler, mark.mask == nil { page.marks[i].maskFrame = before.crop }
        }
        commit(before)
    }
    func uncrop() {
        let old = page
        page.crop = base.pixels
        page.baseMask = nil
        for i in page.marks.indices {
            page.marks[i].mask = nil
            page.marks[i].maskFrame = nil
            page.extend(page.marks[i].footprint)
        }
        commit(old)
    }
    func rotate(clockwise: Bool) {
        let old = page
        let w = CGFloat(base.width), h = CGFloat(base.height)
        guard let rotated = Raster.rotate(base, clockwise: clockwise) else { return }
        func turn(_ p: CGPoint) -> CGPoint { clockwise ? CGPoint(x: h - p.y, y: p.x) : CGPoint(x: p.y, y: w - p.x) }
        func rotatedMask(_ r: CGRect) -> CGRect { CGRect(between: turn(r.origin), turn(r.endPoint)) }
        page.baseMask = old.baseMask.map(rotatedMask)
        page.base = add(rotated)
        page.crop = CGRect(between: turn(old.crop.origin), turn(old.crop.endPoint))
        for i in page.marks.indices {
            page.marks[i].mask = old.marks[i].mask.map(rotatedMask)
            page.marks[i].maskFrame = old.marks[i].maskFrame.map(rotatedMask)
            page.marks[i].transform(turn)
            page.marks[i].turns = (page.marks[i].turns + (clockwise ? 1 : 3)) % 4
        }
        commit(old)
    }
    // A lens and the surrounding canvas must agree on the visible layers,
    // including a moving overlay or an excluded comparison layer.
    private struct Layers {
        var excluding: Int?
        var preview: (index: Int, mark: Mark)?
        var movingOverlay: Mark?
    }

    func draw(_ mark: Mark, in context: CGContext, bounds: CGRect) {
        draw(mark, in: context, bounds: bounds, layers: Layers())
    }

    private func draw(_ mark: Mark, in context: CGContext, bounds: CGRect, layers: Layers) {
        let clip = mark.visibleMask.map { bounds.intersection($0) } ?? bounds
        guard !clip.isEmpty else { return }
        var visible = mark
        if visible.tool == .blur { visible.opacity = 1 }
        let lensSource: ((CGContext) -> Void)? =
            visible.tool == .magnify ? { self.drawLensSource(in: $0, layers: layers) } : nil
        Ink.draw(
            visible, in: context, base: base, asset: visible.asset.flatMap { assets[$0] },
            bounds: clip, drawLensSource: lensSource)
    }

    // Sample only the visible lens area at native resolution. Repainting a
    // vector edge at lens scale can reveal a previously covered pixel.
    private func drawLensSource(in source: CGContext, layers: Layers) {
        let box = page.crop.intersection(source.boundingBoxOfClipPath.integral)
        guard !box.isEmpty,
            let image = Raster.render(
                size: box.size,
                draw: { tile in
                    tile.translateBy(x: -box.minX, y: -box.minY)
                    draw(layers, in: tile, zoom: 1, includeLenses: false)
                })
        else { return }
        // A fully transparent replacement patch still erases the underlying pixels.
        source.setBlendMode(.copy)
        Raster.draw(image, in: box, context: source)
    }

    private func drawRedactions(in context: CGContext) {
        let bounds = page.crop.intersection(context.boundingBoxOfClipPath)
        for mark in page.marks where mark.tool == .blur && mark.rect.intersects(bounds) {
            draw(mark, in: context, bounds: bounds)
        }
    }

    func draw(
        in ctx: CGContext, excluding: Int? = nil, zoom: CGFloat = 1,
        preview: (index: Int, mark: Mark)? = nil, movingOverlay: Mark? = nil
    ) {
        let layers = Layers(excluding: excluding, preview: preview, movingOverlay: movingOverlay)
        draw(layers, in: ctx, zoom: zoom, includeLenses: true)
    }

    private func draw(_ layers: Layers, in ctx: CGContext, zoom: CGFloat, includeLenses: Bool) {
        ctx.saveGState()
        ctx.clip(to: page.crop)
        ctx.interpolationQuality = zoom > 1 ? .none : .high
        ctx.saveGState()
        if let mask = page.baseMask {
            // A destination clip alone lets the interpolation kernel sample
            // discarded pixels. Restrict the source before downsampling.
            let visible = mask.intersection(base.pixels)
            if !visible.isEmpty, let clipped = base.cropping(to: visible) {
                ctx.clip(to: visible)
                Raster.draw(clipped, in: visible, context: ctx)
            }
        } else {
            Raster.draw(base, in: base.pixels, context: ctx)
        }
        ctx.restoreGState()
        var pendingOverlay = layers.movingOverlay
        for (index, mark) in page.marks.enumerated() where index != layers.excluding {
            if mark.tool != .overlay, let overlay = pendingOverlay {
                draw(overlay, in: ctx, bounds: page.crop)
                pendingOverlay = nil
            }
            // Keep the draft at the original layer while a style control tracks the pointer.
            let visible = layers.preview.flatMap { $0.index == index ? $0.mark : nil } ?? mark
            if !includeLenses && visible.tool == .magnify { continue }
            draw(visible, in: ctx, bounds: page.crop, layers: layers)
        }
        if let overlay = pendingOverlay { draw(overlay, in: ctx, bounds: page.crop) }
        ctx.restoreGState()
    }

    /// The newest overlay may be cropped, transparent or covered by later ink.
    /// Compare only its visible area in bounded tiles and stop at the first change.
    func comparisonOverlay(in area: CGRect? = nil) -> Int? {
        if let area, area.isEmpty { return nil }
        let bounds = area.map { page.crop.intersection($0.integral) } ?? page.crop
        guard !bounds.isEmpty else { return nil }
        for index in page.marks.indices.reversed() {
            let mark = page.marks[index]
            guard mark.tool == .overlay, mark.opacity > 0 else { continue }
            let visible = mark.visibleMask.map { bounds.intersection($0) } ?? bounds
            let box = visible.intersection(mark.rect)
            guard !box.isEmpty else { continue }
            for y in stride(from: Int(floor(box.minY)), to: Int(ceil(box.maxY)), by: 256) {
                for x in stride(from: Int(floor(box.minX)), to: Int(ceil(box.maxX)), by: 256) {
                    let tile = CGRect(x: x, y: y, width: 256, height: 256).intersection(box)
                    let differs = autoreleasepool {
                        guard let a = rendered(tile)?.dataProvider?.data,
                            let b = rendered(tile, excluding: index)?.dataProvider?.data
                        else { return false }
                        return !CFEqual(a, b)
                    }
                    if differs { return index }
                }
            }
        }
        return nil
    }

    func comparisonFrames(in area: CGRect?) -> (before: CGImage, after: CGImage)? {
        guard let overlay = comparisonOverlay(in: area),
            let before = rendered(area, excluding: overlay), let after = rendered(area)
        else { return nil }
        return (before, after)
    }

    func rendered(_ rect: CGRect? = nil, excluding: Int? = nil) -> CGImage? {
        if let rect, rect.isEmpty { return nil }
        let box = rect?.integral.intersection(page.crop) ?? page.crop
        guard !box.isEmpty else { return nil }
        if page.marks.isEmpty && base.pixels.contains(box) && (page.baseMask?.contains(box) ?? true) {
            return box == base.pixels ? base : base.cropping(to: box)
        }
        return Raster.render(size: box.size) { ctx in
            ctx.translateBy(x: -box.minX, y: -box.minY)
            self.draw(in: ctx, excluding: excluding)
        }
    }
}
