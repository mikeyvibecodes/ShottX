import AppKit

/// Template artwork drawn at the size used by the editor and the overflow menu.
/// The same image is tinted by AppKit in light, dark and selected appearances.
enum ToolbarIcon: String {
    case copy, save, pin, backdrop
    case select = "tool.select"
    case arrow = "tool.arrow"
    case text = "tool.text"
    case pen = "tool.pen"
    case ruler = "tool.ruler"
    case magnify = "tool.magnify"
    case spotlight = "tool.spotlight"
    case blur = "tool.blur"

    func image(description: String) -> NSImage {
        let image = NSImage(size: NSSize(width: 20, height: 20), flipped: true) { _ in
            NSColor.black.set()
            draw()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = description
        return image
    }

    private func draw() {
        func line(_ points: [(CGFloat, CGFloat)], closed: Bool = false, solid: Bool = false) {
            guard let first = points.first else { return }
            let path = NSBezierPath()
            path.move(to: NSPoint(x: first.0, y: first.1))
            for (x, y) in points.dropFirst() { path.line(to: NSPoint(x: x, y: y)) }
            if closed { path.close() }
            path.lineJoinStyle = .round
            path.lineCapStyle = .round
            path.lineWidth = 1.25
            if solid { path.fill() } else { path.stroke() }
        }

        func box(_ rect: NSRect, radius: CGFloat) {
            let outline = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            outline.lineWidth = 1.25
            outline.stroke()
        }

        switch self {
        case .copy:
            line([(7, 6), (4, 6), (4, 17.5), (13, 17.5), (13, 15)])
            line([(7, 2.5), (13, 2.5), (16.5, 6), (16.5, 14.5), (7, 14.5)], closed: true)
            line([(12.5, 3), (12.5, 6.5), (16, 6.5)])
        case .save:
            line([(3, 6), (6, 3), (17, 3), (17, 17), (3, 17)], closed: true)
            line([(6, 16.5), (6, 10.5), (14, 10.5), (14, 16.5)])
            line([(9, 6), (13, 6)])
        case .pin:
            line([(10, 2), (17, 6), (14, 8), (12.5, 11), (13, 14), (4, 9), (7.5, 8), (10, 4.5)], closed: true)
            line([(8.5, 11.5), (4, 18)])
        case .select:
            line([(2, 2), (12, 9), (8, 10), (11, 15), (9, 16), (6, 11), (3, 14)], solid: true)
            line([(12, 12), (19, 12)])
            line([(15.5, 8.5), (15.5, 15.5)])
        case .arrow:
            line([(5, 4), (8, 2), (12, 8), (15, 6), (15, 17), (5.5, 11.5), (9, 10)], closed: true)
        case .pen:
            line([(3, 13), (13.5, 2.5), (17.5, 6.5), (7, 17), (2, 18)], closed: true)
            line([(11, 5), (15, 9)])
            line([(3, 13), (7, 17)])
        case .text:
            line(
                [
                    (4, 7), (4, 4), (16, 4), (16, 7), (14.5, 7), (14.5, 5.5),
                    (11, 5.5), (11, 14.5), (13, 14.5), (13, 16), (7, 16), (7, 14.5),
                    (9, 14.5), (9, 5.5), (5.5, 5.5), (5.5, 7),
                ], solid: true)
        case .ruler:
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 8, weight: .semibold), .foregroundColor: NSColor.black,
            ]
            let label = "12" as NSString
            label.draw(
                at: NSPoint(x: 10 - label.size(withAttributes: attributes).width / 2, y: 1),
                withAttributes: attributes)
            line([(2.5, 13), (17.5, 13)])
            for x: CGFloat in [2.5, 17.5] { line([(x, 10), (x, 16)]) }
        case .magnify:
            box(NSRect(x: 2.5, y: 7, width: 10, height: 10), radius: 5)
            line([(11, 8.5), (15, 4.5)])
            box(NSRect(x: 14, y: 1.5, width: 4, height: 4), radius: 2)
        case .backdrop:
            let frame = NSBezierPath()
            frame.move(to: CGPoint(x: 10, y: 3.5))
            for _ in 0..<4 {
                frame.curve(
                    to: CGPoint(x: 16.5, y: 10),
                    controlPoint1: CGPoint(x: 15.5, y: 0),
                    controlPoint2: CGPoint(x: 20, y: 4.5))
                frame.transform(using: AffineTransform(m11: 0, m12: -1, m21: 1, m22: 0, tX: 0, tY: 20))
            }
            frame.close()
            frame.lineWidth = 1.25
            frame.stroke()
            box(NSRect(x: 6.5, y: 6.5, width: 7, height: 7), radius: 1.5)
        case .spotlight:
            box(NSRect(x: 1.5, y: 3, width: 17, height: 14), radius: 3)
            box(NSRect(x: 6, y: 6, width: 8, height: 8), radius: 4)
        case .blur:
            for row in 0..<4 {
                for column in 0..<4 {
                    NSColor.black.withAlphaComponent((row + column).isMultiple(of: 2) ? 1 : 0.45).setFill()
                    NSRect(x: 2 + 4 * column, y: 2 + 4 * row, width: 3, height: 3).fill()
                }
            }
        }
    }
}
