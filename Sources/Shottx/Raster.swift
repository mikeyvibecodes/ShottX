import AppKit
import ImageIO

enum Raster {
    // Match the document's canvas limits. Budget for four channels even on import.
    static let maximumDimension = 400_000
    static let maximumPixels = 90_000_000

    static func fits(_ width: Int, _ height: Int, depth: Int = 8) -> Bool {
        guard (1...maximumDimension).contains(width), (1...maximumDimension).contains(height), depth > 0 else {
            return false
        }
        let bytesPerChannel = (depth - 1) / 8 + 1
        return width * height <= maximumPixels / bytesPerChannel
    }

    private static func valid(_ rect: CGRect) -> Bool {
        !rect.isEmpty && !rect.isInfinite && rect.minX.isFinite && rect.maxX.isFinite
            && rect.minY.isFinite && rect.maxY.isFinite
    }

    /// Both Quartz and AppKit draw in pixels measured from the top left.
    static func render(size: CGSize, draw: (CGContext) -> Void) -> CGImage? {
        guard let width = Int(exactly: size.width.rounded()),
            let height = Int(exactly: size.height.rounded()), fits(width, height),
            let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: space,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                    | CGImageAlphaInfo.premultipliedFirst.rawValue
            )
        else { return nil }

        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        defer { NSGraphicsContext.current = previous }
        draw(context)
        return context.makeImage()
    }

    static func draw(_ image: CGImage, in rect: CGRect, context: CGContext) {
        guard valid(rect) else { return }
        let rect = rect.standardized
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()
    }

    static func rotate(_ image: CGImage, clockwise: Bool) -> CGImage? {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        return render(size: CGSize(width: bounds.height, height: bounds.width)) { context in
            context.interpolationQuality = .none
            context.translateBy(x: clockwise ? bounds.height : 0, y: clockwise ? 0 : bounds.width)
            context.rotate(by: clockwise ? .pi / 2 : -.pi / 2)
            draw(image, in: bounds, context: context)
        }
    }

    static func resize(_ image: CGImage, size: CGSize) -> CGImage? {
        guard fits(image.width, image.height) else { return nil }
        if size == CGSize(width: image.width, height: image.height) { return image }
        return render(size: size) { context in
            context.interpolationQuality = .high
            draw(image, in: CGRect(x: 0, y: 0, width: context.width, height: context.height), context: context)
        }
    }

    static func read(_ url: URL) -> CGImage? {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = decode(source) {
            return image
        }
        guard url.isFileURL, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
            size <= HistoryLimits.pngBytes, let data = try? Data(contentsOf: url, options: .mappedIfSafe)
        else { return nil }
        return LongPNG.decode(data)
    }

    static func decode(_ source: CGImageSource) -> CGImage? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int,
            fits(width, height, depth: properties[kCGImagePropertyDepth] as? Int ?? 8)
        else { return nil }

        if (properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1 {
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        // Ask ImageIO to apply the EXIF rotation and reflection at full resolution.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    static func cut(_ image: CGImage, rect: CGRect) -> CGImage? {
        guard fits(image.width, image.height), valid(rect) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let selection = bounds.intersection(rect.standardized).integral
        guard !selection.isEmpty, selection != bounds else { return nil }

        let horizontal = selection.width == bounds.width
        guard horizontal || selection.height == bounds.height else {
            return render(size: bounds.size) { context in
                draw(image, in: bounds, context: context)
                context.clear(selection)
            }
        }

        let edge: CGRectEdge = horizontal ? .minYEdge : .minXEdge
        let before = bounds.divided(atDistance: horizontal ? selection.minY : selection.minX, from: edge).slice
        let after = bounds.divided(atDistance: horizontal ? selection.maxY : selection.maxX, from: edge).remainder
        if before.isEmpty { return image.cropping(to: after) }
        if after.isEmpty { return image.cropping(to: before) }

        guard let first = image.cropping(to: before), let last = image.cropping(to: after) else { return nil }
        let joined = after.offsetBy(dx: horizontal ? 0 : -selection.width, dy: horizontal ? -selection.height : 0)
        return render(size: before.union(joined).size) { context in
            draw(first, in: before, context: context)
            draw(last, in: joined, context: context)
        }
    }
}
