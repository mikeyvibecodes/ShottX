// Run with "swift Scripts/Icon.swift". Drawing coordinates are relative to the
// center of a 1024-unit square, with positive y pointing up.
import AppKit
import ImageIO

private let space = CGColorSpace(name: CGColorSpace.sRGB)!

private func gray(_ value: CGFloat, alpha: CGFloat = 1) -> CGColor {
    CGColor(gray: value, alpha: alpha)
}

// Tangent handles soften the transition from straight edge to corner.
private func tile(_ half: CGFloat) -> NSBezierPath {
    let path = NSBezierPath()
    let a = half * 0.36, b = half * 0.59, c = half * 0.70
    let d = half * 0.80, e = half * 0.93
    var rotation = AffineTransform()
    path.move(to: CGPoint(x: -a, y: half))
    for _ in 0..<4 {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            rotation.transform(CGPoint(x: x, y: y))
        }
        path.line(to: p(a, half))
        path.curve(to: p(d, e), controlPoint1: p(b, half), controlPoint2: p(c, half))
        path.curve(
            to: p(e, d), controlPoint1: p(0.854 * half, 0.8922 * half),
            controlPoint2: p(0.8922 * half, 0.854 * half))
        path.curve(to: p(half, a), controlPoint1: p(half, c), controlPoint2: p(half, b))
        rotation.rotate(byDegrees: -90)
    }
    path.close()
    return path
}

private struct Artwork {
    let ctx: CGContext
    let points: Int
    let scale: CGFloat

    func background() {
        let half: CGFloat = points <= 32 ? 432 : 412
        let face = tile(half).cgPath
        ctx.saveGState()
        if ctx.width >= 64 {
            ctx.setShadow(
                offset: CGSize(width: 0, height: -14 * scale), blur: 25 * scale, color: gray(0, alpha: 0.33))
        }
        ctx.addPath(face)
        ctx.setFillColor(gray(0.06))
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(face)
        ctx.clip()
        let light = CGGradient(
            colorsSpace: space, colors: [gray(0.165), gray(0.083), gray(0.038)] as CFArray,
            locations: [0, 0.55, 1])!
        ctx.drawLinearGradient(
            light, start: CGPoint(x: -96, y: half), end: CGPoint(x: 96, y: -half),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        ctx.restoreGState()
    }

    func freehand() {
        ctx.setStrokeColor(gray(0.8))
        ctx.setLineWidth(ctx.width == 32 ? 44 : 36)
        ctx.move(to: CGPoint(x: -278, y: 154))
        ctx.addCurve(
            to: CGPoint(x: -169, y: 199), control1: CGPoint(x: -238, y: 194),
            control2: CGPoint(x: -214, y: 249))
        ctx.addCurve(
            to: CGPoint(x: -65, y: 239), control1: CGPoint(x: -126, y: 151),
            control2: CGPoint(x: -105, y: 196))
        ctx.strokePath()
    }

    func handwrittenX() {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        // At 16 pixels, snap both diagonals to a 3 × 3 grid.
        if ctx.width == 16 {
            ctx.setFillColor(gray(0.88))
            for x in 0...2 {
                for y in [x, 2 - x] {
                    ctx.fill(CGRect(x: 128 + 64 * x, y: -320 + 64 * y, width: 64, height: 64))
                }
            }
            return
        }
        let compact = points == 16
        ctx.translateBy(x: compact ? 230 : 198, y: compact ? -232 : -202)
        let size: CGFloat = compact ? 1.1 : 1.02
        ctx.scaleBy(x: size, y: size)
        let weight: CGFloat = ctx.width == 32 ? 39 : 31
        ctx.setStrokeColor(gray(0.9))
        ctx.setLineWidth(weight + 4)
        ctx.move(to: CGPoint(x: -61, y: 56))
        ctx.addCurve(
            to: CGPoint(x: 61, y: -64), control1: CGPoint(x: -24, y: 29), control2: CGPoint(x: 11, y: -38))
        ctx.strokePath()
        ctx.setLineWidth(weight)
        ctx.setStrokeColor(gray(0.95))
        ctx.move(to: CGPoint(x: -75, y: -61))
        ctx.addCurve(
            to: CGPoint(x: 71, y: 69), control1: CGPoint(x: -28, y: -4), control2: CGPoint(x: 22, y: 35))
        ctx.strokePath()
    }

    func ruler() {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.translateBy(x: -212, y: -74)
        ctx.setStrokeColor(gray(0.82))
        ctx.setLineWidth(max(8, 1.2 / scale))
        ctx.rotate(by: .pi / 4)
        let half: CGFloat = ctx.width <= 128 ? 132 : 147
        ctx.move(to: CGPoint(x: -half, y: 0))
        ctx.addLine(to: CGPoint(x: half, y: 0))
        let cap: CGFloat = ctx.width <= 128 ? 22 : 15
        for x in [-half, half] {
            ctx.move(to: CGPoint(x: x, y: -cap))
            ctx.addLine(to: CGPoint(x: x, y: cap))
        }
        ctx.strokePath()

        guard ctx.width == 1024 else { return }
        ctx.rotate(by: -.pi / 4)
        let badge = CGRect(x: -47, y: -17, width: 94, height: 34)
        ctx.setFillColor(gray(0.055))
        ctx.addPath(CGPath(roundedRect: badge, cornerWidth: 9, cornerHeight: 9, transform: nil))
        ctx.fillPath()
        let label = CTLineCreateWithAttributedString(
            NSAttributedString(
                string: "294 px",
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 22, weight: .medium),
                    .foregroundColor: NSColor.white,
                ]))
        let box = CTLineGetBoundsWithOptions(label, .useGlyphPathBounds)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: -box.midX, y: -box.midY)
        CTLineDraw(label, ctx)
    }

    func annotation() {
        // Draw the whole target behind the arrow so their edges overlap.
        let compact = points == 16
        ctx.saveGState()
        ctx.setStrokeColor(gray(0.87))
        let center: CGFloat = compact ? 176 : 160
        ctx.translateBy(x: center, y: center)
        ctx.rotate(by: .pi / 6)
        ctx.setLineWidth(compact ? 72 : 50)
        ctx.strokeEllipse(in: CGRect(x: -165, y: -115, width: 330, height: 230))
        ctx.restoreGState()

        ctx.setStrokeColor(gray(1))
        ctx.setFillColor(gray(1))
        let tail: CGFloat = compact ? -250 : -234
        ctx.setLineWidth(compact ? 91 : 82)
        ctx.move(to: CGPoint(x: tail, y: tail))
        ctx.addLine(to: .zero)
        ctx.strokePath()

        // A slight notch at the base and a softened point, like an ink arrow.
        let tip: CGFloat = compact ? 120 : 139
        let wing: CGFloat = ctx.width == 16 ? -106 : (compact ? -140 : -91)
        let shoulder: CGFloat = ctx.width == 16 ? 52 : 67
        ctx.setLineWidth(compact ? 31 : 23)
        ctx.move(to: CGPoint(x: tip, y: tip))
        ctx.addLine(to: CGPoint(x: wing, y: shoulder))
        ctx.addLine(to: CGPoint(x: 10, y: 10))
        ctx.addLine(to: CGPoint(x: shoulder, y: wing))
        ctx.closePath()
        ctx.drawPath(using: .fillStroke)
    }

    func render() -> CGImage {
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: 512, y: 512)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        background()
        if points > 16 { freehand() }
        if ctx.width >= 64 { ruler() }
        handwrittenX()
        annotation()
        return ctx.makeImage()!
    }
}

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let output = root.appendingPathComponent("Resources/Shottx.icns")
let data = NSMutableData()
let sizes = [16, 32, 128, 256, 512]
guard
    let destination = CGImageDestinationCreateWithData(
        data, "com.apple.icns" as CFString,
        sizes.count * 2, nil)
else {
    fatalError("Cannot create an ICNS image destination")
}
for points in sizes {
    for density in 1...2 {
        let pixels = points * density
        let context = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
            bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let image = Artwork(ctx: context, points: points, scale: CGFloat(pixels) / 1024).render()
        // Image I/O distinguishes e.g. 16pt @2x from 32pt @1x by DPI.
        let dpi = 72 * density
        CGImageDestinationAddImage(
            destination, image,
            [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary)
    }
}
guard CGImageDestinationFinalize(destination) else { fatalError("Cannot encode Shottx.icns") }
try (data as Data).write(to: output, options: .atomic)
