import AppKit

/// The arrow overlaps a closed target. The small X and ruler share the
/// placement of the corresponding marks in the Dock artwork.
@MainActor
enum ShottxMark {
    static let status = image(size: 18)
    static let reopen = image(size: 16)
    static let palette = image(size: 26)

    private static func image(size: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { bounds in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            defer { context.restoreGState() }
            context.scaleBy(x: bounds.width / 18, y: bounds.height / 18)
            context.setStrokeColor(CGColor(gray: 0, alpha: 1))
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.setLineCap(.round)
            context.setLineJoin(.round)

            context.saveGState()
            context.translateBy(x: 12.5, y: 12.5)
            context.rotate(by: .pi / 6)
            context.setLineWidth(1.6)
            context.strokeEllipse(in: CGRect(x: -4.5, y: -2.8, width: 9, height: 5.6))
            context.restoreGState()

            context.setLineWidth(1.5)
            context.move(to: CGPoint(x: 12.8, y: 5.1))
            context.addLine(to: CGPoint(x: 16, y: 1.8))
            context.move(to: CGPoint(x: 12.5, y: 1.9))
            context.addLine(to: CGPoint(x: 16.1, y: 5.3))
            context.strokePath()

            // Align the dimension line with the lower half of the arrow shaft.
            let start = CGPoint(x: 1.16, y: 5.12)
            let end = CGPoint(x: 5.32, y: 9.28)
            context.setLineWidth(0.66)
            context.move(to: start)
            context.addLine(to: end)
            for cap in [start, end] {
                context.move(to: CGPoint(x: cap.x - 0.68, y: cap.y + 0.68))
                context.addLine(to: CGPoint(x: cap.x + 0.68, y: cap.y - 0.68))
            }
            context.strokePath()

            context.setLineWidth(2)
            context.move(to: CGPoint(x: 2.3, y: 2.3))
            context.addLine(to: CGPoint(x: 9, y: 9))
            context.strokePath()
            context.setLineWidth(0.85)
            context.move(to: CGPoint(x: 11.9, y: 11.9))
            context.addLine(to: CGPoint(x: 6.7, y: 10))
            context.addLine(to: CGPoint(x: 8.7, y: 8.7))
            context.addLine(to: CGPoint(x: 10, y: 6.7))
            context.closePath()
            context.drawPath(using: .fillStroke)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Shottx"
        return image
    }
}
