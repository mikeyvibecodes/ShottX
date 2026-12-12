import AppKit
import CoreText

/// All coordinates, including the crop, are in the original image's top-down pixel space.
enum Ink {
    // These indices are persisted in Mark.style.
    static func styles(_ tool: Tool) -> [String] {
        switch tool {
        case .select: return []
        case .arrow: return ["Solid", "Open", "Double", "Reversed", "Bent", "Sketch"]
        case .text: return ["Plain", "Boxed", "Outlined"]
        case .rect: return ["Outline", "Rounded", "Solid", "Sketch", "Dashed"]
        case .pen: return ["Smooth", "Marker", "Sketch"]
        case .magnify: return ["2×", "3×", "4×", "2× Rounded"]
        case .blur: return ["Pixelate", "Erase", "Pixelate Text", "Erase Text"]
        case .highlight: return ["Highlight", "Rounded", "Underline"]
        case .spotlight: return ["Rectangle", "Rounded", "Oval"]
        case .counter: return ["Solid", "Ring"]
        case .oval: return ["Outline", "Solid", "Sketch", "Dashed"]
        case .line: return ["Solid", "Dashed", "Dotted", "Sketch"]
        case .ruler: return ["Ticks", "Double Arrow"]
        case .overlay: return ["Image", "Rounded", "Framed"]
        case .guide: return ["Dashed", "Solid"]
        }
    }

    static func draw(
        _ mark: Mark, in context: CGContext, base: CGImage, asset: CGImage?, bounds: CGRect,
        drawLensSource: ((CGContext) -> Void)? = nil
    ) {
        guard mark.opacity > 0 else { return }
        let rect = mark.rect
        let color = inkColor(mark)
        let weight = strokeWidth(mark)
        let clip: CGRect
        switch mark.tool {
        case .select: return
        case .arrow, .line:
            // Keep a small translucent stroke from allocating a layer the size of a scrolling capture.
            var envelope = rect
            if let bend = controlPoint(mark) {
                envelope = envelope.union(CGRect(origin: bend, size: .zero))
            }
            let pad = mark.tool == .arrow ? 10 + weight * 4 : 2 * weight
            clip = bounds.intersection(envelope.insetBy(dx: -pad, dy: -pad))
        case .guide, .pen, .ruler, .spotlight: clip = bounds
        default: clip = bounds.intersection(rect)
        }
        guard !clip.isEmpty else { return }

        // Quartz omits the current path and text matrix from its graphics state.
        let path = context.path
        let matrix = context.textMatrix
        context.saveGState()
        context.beginPath()
        defer {
            context.restoreGState()
            context.textMatrix = matrix
            context.beginPath()
            if let path { context.addPath(path) }
        }
        context.clip(to: clip)
        context.setShouldAntialias(true)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setLineDash(phase: 0, lengths: [])
        context.setLineWidth(weight)
        context.setStrokeColor(color.cgColor)
        context.setFillColor(color.cgColor)
        context.setBlendMode(.normal)
        context.setShadow(offset: .zero, blur: 0, color: nil)
        context.textMatrix = .identity
        context.setTextDrawingMode(.fill)

        // Apply opacity to the whole annotation once, even where the head and shaft overlap.
        let grouped = mark.opacity < 1 && needsGroup(mark)
        context.setAlpha(min(1, mark.opacity))
        if grouped { context.beginTransparencyLayer(auxiliaryInfo: nil) }
        defer { if grouped { context.endTransparencyLayer() } }

        switch mark.tool {
        case .select: break
        case .arrow:
            arrow(mark, weight: weight, in: context)
        case .line, .guide:
            line(mark, weight: weight, in: context)
        case .pen:
            pen(mark, weight: weight, in: context)
        case .ruler:
            // Cropping clips a badge in place. Older cropped documents have
            // no saved layout frame, so use the original image as a reference.
            let frame = mark.maskFrame ?? (mark.mask == nil ? bounds : base.pixels.union(mark.rect))
            ruler(mark, bounds: frame, weight: weight, in: context)
        case .spotlight:
            context.setFillColor(CGColor(gray: 0, alpha: 0.58))
            context.addRect(bounds)
            if !rect.isEmpty {
                context.addPath(shape(rect, oval: mark.style == 2, radius: mark.style == 1 ? weight * 3 : 0))
            }
            context.fillPath(using: .evenOdd)
        case .rect, .oval:
            outline(mark, weight: weight, in: context)
        case .highlight:
            let rect = rotatedFrame(mark, in: context)
            if mark.style == 2 {
                let height = min(weight, rect.height)
                let bar = CGRect(x: rect.minX, y: rect.maxY - height, width: rect.width, height: height)
                context.addPath(shape(bar, radius: height / 2))
            } else {
                context.setFillColor(color.withAlphaComponent(0.34).cgColor)
                context.addPath(shape(rect, radius: mark.style == 1 ? rect.height / 2 : 0))
            }
            context.fillPath()
        case .magnify:
            magnify(mark, base: base, weight: weight, in: context, drawLensSource: drawLensSource)
        case .blur:
            if let asset {
                // Only isolated text patches have intentional holes outside the edits.
                // In a full patch transparent pixels must replace the original.
                context.setBlendMode(mark.isolatedText == true ? .normal : .copy)
                context.interpolationQuality = .none
                drawImage(asset, in: rotatedFrame(mark, in: context), context: context)
            } else {
                context.fill(rect)
            }
        case .overlay:
            guard let asset else { return }
            let frame = rotatedFrame(mark, in: context)
            if mark.style == 1 {
                context.addPath(shape(frame, radius: weight * 3))
                context.clip()
            }
            context.interpolationQuality = .high
            drawOverlay(asset, mark: mark, in: frame, context: context)
            if mark.style == 2 {
                let border = min(weight, min(frame.width, frame.height) / 5)
                context.stroke(frame.insetBy(dx: border / 2, dy: border / 2), width: border)
            }
        case .text:
            drawText(mark, frame: rotatedFrame(mark, in: context), in: context)
        case .counter:
            counter(mark, color: color, weight: weight, in: context)
        }
    }

    // Avoid allocating an offscreen layer for annotations drawn with a single fill or stroke.
    private static func needsGroup(_ mark: Mark) -> Bool {
        switch mark.tool {
        case .select, .highlight, .blur, .guide, .spotlight: return false
        case .pen, .oval, .overlay: return mark.style == 2
        case .line, .rect: return mark.style == 3
        case .arrow, .ruler, .magnify, .counter, .text: return true
        }
    }

    static func strokeWidth(_ mark: Mark) -> CGFloat {
        min(16, max(1, mark.weight))
    }

    private static func inkColor(_ mark: Mark) -> NSColor {
        func channel(_ shift: Int) -> CGFloat { CGFloat((mark.color >> shift) & 255) / 255 }
        return NSColor(srgbRed: channel(16), green: channel(8), blue: channel(0), alpha: 1)
    }

    private static func contrasting(_ color: NSColor) -> NSColor {
        func linear(_ x: CGFloat) -> CGFloat { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
        let luminance =
            0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
            + 0.0722 * linear(color.blueComponent)
        return luminance > 0.18 ? NSColor(white: 0.055, alpha: 1) : .white
    }

    // MARK: - Images

    private static func drawImage(_ image: CGImage, in rect: CGRect, context: CGContext) {
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()
    }

    /// Clip the source pixels too. A destination clip on its own still lets
    /// interpolation blend an adjacent hidden pixel into the visible edge.
    private static func drawOverlay(_ image: CGImage, mark: Mark, in frame: CGRect, context: CGContext) {
        guard let mask = mark.visibleMask, !mask.contains(mark.rect) else {
            drawImage(image, in: frame, context: context)
            return
        }
        let rect = mark.rect
        let visible = rect.intersection(mask)
        guard !visible.isEmpty else { return }
        var unit = CGRect(
            x: (visible.minX - rect.minX) / rect.width, y: (visible.minY - rect.minY) / rect.height,
            width: visible.width / rect.width, height: visible.height / rect.height)
        for _ in 0..<((mark.turns % 4 + 4) % 4) {
            unit = CGRect(x: unit.minY, y: 1 - unit.maxX, width: unit.height, height: unit.width)
        }
        let size = image.pixels.size
        // A magnified source pixel may span both sides of a crop. Keep every
        // intersecting pixel and let the exact destination clip trim the overlap.
        // Snap floating-point noise at integral edges to exclude hidden neighbors.
        let left = floor(unit.minX * size.width + 1e-8)
        let top = floor(unit.minY * size.height + 1e-8)
        let right = ceil(unit.maxX * size.width - 1e-8)
        let bottom = ceil(unit.maxY * size.height - 1e-8)
        guard right > left, bottom > top,
            let cropped = image.cropping(to: CGRect(x: left, y: top, width: right - left, height: bottom - top))
        else { return }
        let destination = CGRect(
            x: frame.minX + left * frame.width / size.width,
            y: frame.minY + top * frame.height / size.height,
            width: (right - left) * frame.width / size.width,
            height: (bottom - top) * frame.height / size.height)
        drawImage(cropped, in: destination, context: context)
    }

    private static func rotatedFrame(_ mark: Mark, in context: CGContext) -> CGRect {
        let rect = mark.rect
        let turns = mark.turns % 4
        guard turns != 0 else { return rect }
        context.translateBy(x: rect.midX, y: rect.midY)
        context.rotate(by: CGFloat(turns) * .pi / 2)
        let size = oriented(rect.size, turns: turns)
        return CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
    }

    private static func oriented(_ size: CGSize, turns: Int) -> CGSize {
        turns.isMultiple(of: 2) ? size : CGSize(width: size.height, height: size.width)
    }

    private static func magnify(
        _ mark: Mark, base: CGImage, weight: CGFloat, in context: CGContext,
        drawLensSource: ((CGContext) -> Void)?
    ) {
        let rect = mark.rect
        let zoom: CGFloat = mark.style == 1 ? 3 : mark.style == 2 ? 4 : 2
        let lens = shape(rect, oval: mark.style != 3, radius: weight * 3)
        context.addPath(lens)
        context.clip()
        context.interpolationQuality = .none
        // The lens center must stay fixed under zoom, even on a crop with a nonzero origin.
        context.saveGState()
        context.translateBy(x: (1 - zoom) * rect.midX, y: (1 - zoom) * rect.midY)
        context.scaleBy(x: zoom, y: zoom)
        if let drawLensSource {
            drawLensSource(context)
        } else {
            drawImage(base, in: base.pixels, context: context)
        }
        context.restoreGState()
        let rim = min(weight, min(rect.width, rect.height) / 10)
        context.setLineWidth(rim * 2)
        context.addPath(lens)
        context.strokePath()
        context.setStrokeColor(CGColor(gray: 1, alpha: 0.85))
        context.setLineWidth(min(2, rim * 0.65))
        context.addPath(lens)
        context.strokePath()
    }

    // MARK: - Shapes and strokes

    private static func shape(_ rect: CGRect, oval: Bool = false, radius: CGFloat = 0) -> CGPath {
        if oval { return CGPath(ellipseIn: rect, transform: nil) }
        guard radius > 0 else { return CGPath(rect: rect, transform: nil) }
        let r = min(radius, rect.width / 2, rect.height / 2)
        return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
    }

    // At small sizes the stroke consumes the opening, regardless of style.
    // Keep the privacy and hit-testing rules in sync with the rendered shape.
    static func fillsShape(_ mark: Mark) -> Bool {
        guard mark.tool == .rect || mark.tool == .oval else { return false }
        return mark.style == (mark.tool == .oval ? 1 : 2)
            || min(mark.rect.width, mark.rect.height) <= strokeWidth(mark) * 2
    }

    private static func outline(_ mark: Mark, weight: CGFloat, in context: CGContext) {
        let rect = mark.rect
        let oval = mark.tool == .oval
        let radius = !oval && mark.style == 1 ? weight * 3 : 0
        if fillsShape(mark) {
            context.addPath(shape(rect, oval: oval, radius: radius))
            context.fillPath()
            return
        }
        let sketch = mark.style == (oval ? 2 : 3)
        // Rotate saved contours in their original frame. Legacy sketches were always axis-aligned.
        let local = sketch && mark.sketchSeed != nil ? rotatedFrame(mark, in: context) : rect
        let frame = local.insetBy(dx: weight / 2, dy: weight / 2)
        if sketch {
            sketchOutline(frame, oval: oval, weight: weight, seed: mark.sketchSeed, in: context)
            return
        }
        if mark.style == (oval ? 3 : 4) { context.setLineDash(phase: 0, lengths: [weight * 2.5, weight * 2]) }
        context.setLineJoin(.miter)
        context.addPath(shape(frame, oval: oval, radius: radius))
        context.strokePath()
    }

    // Two slightly different passes keep the hand-drawn contour stable between preview and export.
    private static func sketchOutline(
        _ rect: CGRect, oval: Bool, weight: CGFloat, seed: UInt32?, in context: CGContext
    ) {
        let wobble = min(weight * 0.7, min(rect.width, rect.height) * 0.12)
        // Replay a fixed sequence for each mark, independent of its position and draw order.
        var state = seed ?? 0
        func offset(_ original: CGFloat) -> CGFloat {
            guard seed != nil else { return original }
            state = state &* 1_664_525 &+ 1_013_904_223
            return original * 0.25 + (CGFloat(state) / CGFloat(UInt32.max) - 0.5) * 1.5
        }
        for pass in [CGFloat(1), -1] {
            let d = wobble * pass
            func p(_ u: CGFloat, _ v: CGFloat, _ dx: CGFloat = 0, _ dy: CGFloat = 0) -> CGPoint {
                CGPoint(
                    x: rect.minX + rect.width * u + offset(dx) * d, y: rect.minY + rect.height * v + offset(dy) * d)
            }
            if oval {
                context.move(to: p(0.48, 0, 1, 0.4))
                context.addCurve(to: p(1, 0.48), control1: p(0.8, 0, 1, -0.5), control2: p(1, 0.19, 0.6))
                context.addCurve(to: p(0.51, 1), control1: p(1, 0.8, -1), control2: p(0.8, 1, 0, -1))
                context.addCurve(to: p(0, 0.52, 0.2), control1: p(0.2, 1, 0, 0.6), control2: p(0, 0.85, -0.7))
                context.addCurve(to: p(0.58, 0, -1, 0.6), control1: p(0, 0.2, 0.8), control2: p(0.21, 0, 0, -0.4))
            } else {
                let start = p(0, 0, 0.1, 0.4)
                context.move(to: start)
                context.addQuadCurve(to: p(1, 0, -0.3, 0.2), control: p(0.55, 0, 0, -1))
                context.addQuadCurve(to: p(1, 1, -0.7, -0.3), control: p(1, 0.4, 1))
                context.addQuadCurve(to: p(0, 1, 0.5, -0.5), control: p(0.4, 1, 0, 1))
                context.addQuadCurve(to: start, control: p(0, 0.55, -0.9))
            }
            context.setLineWidth(weight * (pass > 0 ? 0.68 : 0.32))
            context.strokePath()
        }
    }

    private static func line(_ mark: Mark, weight: CGFloat, in context: CGContext) {
        var width = weight
        if mark.tool == .guide {
            width = max(1, weight / 3)
            if mark.style == 0 { context.setLineDash(phase: 0, lengths: [width * 4, width * 3]) }
        } else if mark.style == 1 {
            context.setLineDash(phase: 0, lengths: [weight * 3, weight * 2])
        } else if mark.style == 2 {
            context.setLineDash(phase: 0, lengths: [0, weight * 2.25])
        }
        shaft(from: mark.a, to: mark.b, bend: mark.bend, weight: width, sketch: mark.style == 3, in: context)
    }

    private static func shaft(
        from a: CGPoint, to b: CGPoint, bend: CGPoint?, weight: CGFloat,
        sketch: Bool, in context: CGContext
    ) {
        context.setLineWidth(weight)
        if a == b && bend == nil {
            context.fillEllipse(in: CGRect(x: a.x - weight / 2, y: a.y - weight / 2, width: weight, height: weight))
            return
        }
        context.move(to: a)
        if sketch {
            let axis = Axis(a, b)
            let d = min(weight, axis.length / 12)
            if let bend {
                context.addQuadCurve(to: b, control: bend)
            } else {
                context.addCurve(
                    to: b, control1: axis.point(axis.length * 0.3, -d),
                    control2: axis.point(axis.length * 0.75, d * 1.2))
            }
            context.setLineWidth(weight * 0.72)
            context.strokePath()
            context.move(to: axis.point(axis.length * 0.08, d * 0.6))
            let control = bend ?? axis.point(axis.length * 0.55, -d * 0.8)
            context.addQuadCurve(to: b, control: control)
            context.setLineWidth(weight * 0.3)
        } else if let bend {
            context.addQuadCurve(to: b, control: bend)
        } else {
            context.addLine(to: b)
        }
        context.strokePath()
    }

    static let defaultSmoothing = 1

    /// Returns the freehand centerline, or nil for a tap.
    static func penPath(_ mark: Mark) -> CGPath? {
        var points = mark.points.isEmpty ? [mark.a, mark.b] : mark.points
        let first = points[0]
        guard points.contains(where: { $0 != first }) else { return nil }
        let path = CGMutablePath()
        let level = min(5, max(0, mark.smoothing ?? defaultSmoothing))
        if level == 0 {
            path.addLines(between: points)
            return path
        }

        // Level one is the original midpoint curve. Each extra pass softens the interior
        // samples symmetrically, keeping both endpoints and the stored samples intact.
        for _ in 1..<level {
            var left = first
            for i in 1..<(points.count - 1) {
                let point = points[i], right = points[i + 1]
                points[i] = CGPoint(
                    x: (left.x + 6 * point.x + right.x) / 8,
                    y: (left.y + 6 * point.y + right.y) / 8)
                left = point
            }
        }
        path.move(to: first)
        var previous = first
        for point in points.dropFirst() {
            let midpoint = CGPoint(x: (previous.x + point.x) / 2, y: (previous.y + point.y) / 2)
            path.addQuadCurve(to: midpoint, control: previous)
            previous = point
        }
        path.addLine(to: previous)
        return path
    }

    private static func pen(_ mark: Mark, weight: CGFloat, in context: CGContext) {
        let width = mark.style == 1 ? weight * 3 : weight
        if mark.style == 1 {
            let tint = inkColor(mark).withAlphaComponent(0.38).cgColor
            context.setStrokeColor(tint)
            context.setFillColor(tint)
        }
        guard let path = penPath(mark) else {
            let first = mark.points.first ?? mark.a
            shaft(from: first, to: first, bend: nil, weight: width, sketch: false, in: context)
            return
        }
        context.setLineWidth(width)
        context.addPath(path)
        if mark.style == 2 {
            context.setLineWidth(width * 0.68)
            context.strokePath()
            context.translateBy(x: width * 0.44, y: -width * 0.48)
            context.setLineWidth(width * 0.3)
            context.addPath(path)
        }
        context.strokePath()
    }

    // MARK: - Arrows and measurements

    private static func controlPoint(_ mark: Mark) -> CGPoint? {
        guard mark.bend == nil, mark.tool == .arrow, mark.style == 4 else { return mark.bend }
        let axis = Axis(mark.a, mark.b)
        return axis.point(axis.length / 2, -axis.length * 0.4)
    }

    /// Local coordinates measured along a segment and perpendicular to it.
    private struct Axis {
        let origin: CGPoint
        let length: CGFloat
        private let x: CGFloat
        private let y: CGFloat

        init(_ a: CGPoint, _ b: CGPoint) {
            origin = a
            length = hypot(b.x - a.x, b.y - a.y)
            x = length > 0 ? (b.x - a.x) / length : 1
            y = length > 0 ? (b.y - a.y) / length : 0
        }

        func point(_ along: CGFloat, _ across: CGFloat = 0) -> CGPoint {
            CGPoint(x: origin.x + along * x - across * y, y: origin.y + along * y + across * x)
        }
    }

    /// Scale the same arrowheads and shaft used for export into a toolbar icon.
    static func arrowPreview(style: Int, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.scaleBy(x: 0.45, y: 0.45)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setStrokeColor(CGColor(gray: 0, alpha: 1))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        let y: CGFloat = style == 4 ? 22 : 18
        let mark = Mark(tool: .arrow, a: CGPoint(x: 4, y: y), b: CGPoint(x: 36, y: y), weight: 3.5, style: style)
        arrow(mark, weight: mark.weight, in: context)
    }

    private static func arrow(_ mark: Mark, weight: CGFloat, in context: CGContext) {
        let axis = Axis(mark.a, mark.b)
        guard axis.length > 0 else { return }
        let ruler = mark.tool == .ruler
        let both = ruler || mark.style == 2
        let reversed = !ruler && mark.style == 3
        let open = !ruler && (mark.style == 1 || mark.style == 5)
        let bend = controlPoint(mark)
        let head = min(ruler ? 4 + weight * 2 : 7 + weight * 2.9, axis.length * (both ? 0.44 : 0.78))
        let width = min(weight, head * 0.34)
        context.setLineWidth(width)

        // The two tangents of a quadratic meet at its control point.
        func tip(at point: CGPoint, opposite: CGPoint) -> CGPoint {
            let tangent = Axis(point, bend == point ? opposite : bend ?? opposite)
            let left = tangent.point(head, head * 0.45)
            let right = tangent.point(head, -head * 0.45)
            context.move(to: left)
            context.addLine(to: point)
            context.addLine(to: right)
            if open {
                context.strokePath()
                return point
            }
            context.addLine(to: tangent.point(head * 0.78))
            context.closePath()
            context.fillPath()
            return tangent.point(head * 0.62)
        }
        let start = both || reversed ? tip(at: mark.a, opposite: mark.b) : mark.a
        let end = both || !reversed ? tip(at: mark.b, opposite: mark.a) : mark.b
        shaft(from: start, to: end, bend: bend, weight: width, sketch: mark.style == 5, in: context)
    }

    private static func ruler(_ mark: Mark, bounds: CGRect, weight: CGFloat, in context: CGContext) {
        let axis = Axis(mark.a, mark.b)
        let width = max(1, weight * 0.46)
        if mark.style == 1 {
            arrow(mark, weight: width, in: context)
        } else {
            let tick = 4 + width * 1.6
            context.setLineWidth(width)
            context.move(to: mark.a)
            context.addLine(to: mark.b)
            for x in [0, axis.length] {
                context.move(to: axis.point(x, -tick))
                context.addLine(to: axis.point(x, tick))
            }
            context.strokePath()
        }
        guard !mark.text.isEmpty else { return }
        // Lay out the badge in its original orientation. Reflowing a horizontal
        // label after a quarter turn can move cropped text back into the mask.
        let rotation = CGAffineTransform(rotationAngle: CGFloat(mark.turns % 4) * .pi / 2)
        context.concatenate(rotation)
        let span = mark.rect.applying(rotation.inverted())
        let bounds = bounds.applying(rotation.inverted())
        let font = NSFont.monospacedSystemFont(ofSize: 10 + weight, weight: .medium)
        let label = glyphs(mark.text, font: font, color: .white)
        let size = CTLineGetBoundsWithOptions(label, .useGlyphPathBounds).size
        let w = min(bounds.width, ceil(size.width) + 14)
        let h = min(bounds.height, ceil(font.pointSize) + 8)
        let room = span.width > w + 24 || span.height > h + 24
        let mid = span.middle
        var x = mid.x - w / 2, y = mid.y - h / 2
        if !room {
            if span.width >= span.height {
                y = mid.y - h - 10 >= bounds.minY ? mid.y - h - 10 : mid.y + 10
            } else {
                x = mid.x + w + 10 <= bounds.maxX ? mid.x + 10 : mid.x - w - 10
            }
        }
        let badge = CGRect(
            x: max(bounds.minX, min(x.rounded(), bounds.maxX - w)),
            y: max(bounds.minY, min(y.rounded(), bounds.maxY - h)), width: w, height: h)
        context.setFillColor(CGColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1))
        context.addPath(shape(badge, radius: h * 0.28))
        context.fillPath()
        centered(label, in: badge.insetBy(dx: min(5, w / 5), dy: min(3, h / 5)), context: context)
    }

    // MARK: - Type

    private static func glyphs(_ string: String, font: NSFont, color: NSColor) -> CTLine {
        CTLineCreateWithAttributedString(
            NSAttributedString(
                string: string, attributes: [.font: font, .foregroundColor: color]
            ))
    }

    /// Center on visible glyphs, so a digit with no descender sits optically in the middle.
    private static func centered(_ label: CTLine, in rect: CGRect, context: CGContext) {
        let box = CTLineGetBoundsWithOptions(label, .useGlyphPathBounds)
        guard !box.isEmpty, !rect.isEmpty else { return }
        let scale = min(1, rect.width / box.width, rect.height / box.height)
        context.translateBy(x: rect.midX, y: rect.midY)
        context.scaleBy(x: scale, y: -scale)
        context.textPosition = CGPoint(x: -box.midX, y: -box.midY)
        CTLineDraw(label, context)
    }

    private static func counter(_ mark: Mark, color: NSColor, weight: CGFloat, in context: CGContext) {
        let rect = mark.rect
        let diameter = min(rect.width, rect.height)
        let circle = CGRect(
            x: rect.midX - diameter / 2, y: rect.midY - diameter / 2,
            width: diameter, height: diameter)
        let ring = mark.style == 1
        if ring {
            let inset = min(weight / 2, diameter * 0.065)
            context.setLineWidth(inset * 2)
            context.strokeEllipse(in: circle.insetBy(dx: inset, dy: inset))
        } else {
            context.fillEllipse(in: circle)
        }
        let font = NSFont.monospacedDigitSystemFont(ofSize: diameter * 0.64, weight: .bold)
        let label = glyphs(
            mark.text.isEmpty ? "1" : mark.text, font: font, color: ring ? color : contrasting(color))
        let padding = diameter * (ring ? 0.22 : 0.17)
        centered(label, in: circle.insetBy(dx: padding, dy: padding), context: context)
    }

    struct TextLayout {
        let font: NSFont
        let lines: [CTLine]
        let size: CGSize
        let baseline: CGPoint
        let step: CGFloat
        let pointSize: CGFloat

        init(_ mark: Mark) {
            let em = 12 + 3 * strokeWidth(mark)
            font = NSFont(name: mark.font, size: em) ?? NSFont.systemFont(ofSize: em, weight: .semibold)
            let color = inkColor(mark)
            let boxed = mark.style == 1
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: boxed ? contrasting(color) : color,
            ]
            if mark.style == 2 {
                attributes[.strokeWidth] = -4
                attributes[.strokeColor] = contrasting(color)
            }
            let strings = mark.text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines)
            lines = strings.map {
                CTLineCreateWithAttributedString(NSAttributedString(string: $0, attributes: attributes))
            }
            var left: CGFloat = 0, right: CGFloat = 0
            var ascent = font.ascender, descent = -font.descender
            for line in lines {
                let glyphBox = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                right = max(right, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
                if !glyphBox.isEmpty {
                    left = min(left, glyphBox.minX)
                    right = max(right, glyphBox.maxX)
                    ascent = max(ascent, glyphBox.maxY)
                    descent = max(descent, -glyphBox.minY)
                }
            }
            let padX = ceil(em * (boxed ? 0.42 : 0.1))
            let padY = ceil(em * (boxed ? 0.2 : 0.1))
            pointSize = em
            baseline = CGPoint(x: padX - left, y: padY + ascent)
            step = ceil(ascent + descent + font.leading)
            size = CGSize(
                width: ceil(right - left + 2 * padX),
                height: ceil(ascent + descent + 2 * padY + CGFloat(lines.count - 1) * step))
        }
    }

    static func textSize(_ mark: Mark) -> CGSize {
        oriented(TextLayout(mark).size, turns: mark.turns)
    }

    private static func drawText(_ mark: Mark, frame: CGRect, in context: CGContext) {
        guard !mark.text.isEmpty else { return }
        let layout = TextLayout(mark)
        if mark.style == 1 {
            context.addPath(shape(frame, radius: layout.pointSize * 0.32))
            context.fillPath()
        }
        let scale = min(1, frame.width / layout.size.width, frame.height / layout.size.height)
        context.translateBy(x: frame.midX, y: frame.midY)
        context.scaleBy(x: scale, y: -scale)
        let x = layout.baseline.x - layout.size.width / 2
        var y = layout.size.height / 2 - layout.baseline.y
        for line in layout.lines {
            context.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, context)
            y -= layout.step
        }
    }
}

// Share the cover test between standalone layer transfer and pixel edits.
// The latter sample the base image, where movable artwork is absent.
extension Mark {
    func coversContent(in bounds: CGRect, includeStrokes: Bool = true) -> Bool {
        let region = visibleMask.map { bounds.intersection($0) } ?? bounds
        guard opacity >= 1, !region.isEmpty else { return false }
        if Ink.fillsShape(self) || (tool == .text && style == 1 && !text.isEmpty)
            || (tool == .counter && style == 0) || (tool == .highlight && style == 2)
        {
            return rect.intersects(region)
        }
        guard includeStrokes, tool == .line || (tool == .pen && style != 1) else { return false }
        // Avoid treating an entire diagonal's bounding box as opaque. Include
        // dash gaps and the extra offset stroke of sketched lines conservatively.
        let width = Ink.strokeWidth(self)
        let path = tool == .line ? segmentPath : Ink.penPath(self)
        guard let path, !(tool == .line && a == b && bend == nil) else {
            let dot = CGRect(origin: points.first ?? a, size: .zero)
            return dot.insetBy(dx: -width / 2, dy: -width / 2).intersects(region)
        }
        let sketch = tool == .line ? style == 3 : style == 2
        let stroke = path.copy(
            strokingWithWidth: sketch ? width * 3 : width, lineCap: .round, lineJoin: .round, miterLimit: 10)
        return stroke.intersects(CGPath(rect: region, transform: nil))
    }
}
