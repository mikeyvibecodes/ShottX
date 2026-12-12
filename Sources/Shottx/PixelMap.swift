import AppKit

/// A single, top-down sRGB raster shared by the picker, ruler and selection tools.
final class PixelMap: Sendable {
    private typealias Pixel = SIMD4<UInt8>  // premultiplied RGBA
    private let pixels: [Pixel]
    private let width: Int
    private let height: Int

    init(_ image: CGImage) {
        let w = image.width, h = image.height
        width = w
        height = h
        var storage = [Pixel](repeating: .zero, count: w * h)
        storage.withUnsafeMutableBytes { bytes in
            let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard
                let context = CGContext(
                    data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 4 * w,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info
                )
            else { return }
            context.setBlendMode(.copy)
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        pixels = storage
    }

    private func location(_ point: CGPoint) -> (Int, Int) {
        func index(_ value: CGFloat, limit: Int) -> Int {
            value.isFinite ? Int(min(max(value, 0), CGFloat(limit - 1))) : 0
        }
        return (index(point.x, limit: width), index(point.y, limit: height))
    }

    /// Include every touched pixel, clipping before converting to integer indices.
    private func bounds(_ rect: CGRect) -> (Range<Int>, Range<Int>)? {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
            rect.size.width.isFinite, rect.size.height.isFinite
        else { return nil }
        let area = rect.standardized.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !area.isEmpty else { return nil }
        return (Int(area.minX)..<Int(ceil(area.maxX)), Int(area.minY)..<Int(ceil(area.maxY)))
    }

    private static func sample(_ sum: SIMD4<UInt64>, count: Int) -> NSColor {
        let alpha = CGFloat(sum.w)
        guard alpha > 0 else { return NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0) }
        return NSColor(
            srgbRed: CGFloat(sum.x) / alpha, green: CGFloat(sum.y) / alpha,
            blue: CGFloat(sum.z) / alpha, alpha: alpha / (255 * CGFloat(count)))
    }

    func color(at point: CGPoint, darkest: Bool = false) -> NSColor {
        let (x, y) = location(point)
        var best = pixels[y * width + x]
        if darkest {
            let table = Self.wcagTable
            var minimum = Self.luminance(best, table)
            for row in max(0, y - 10)..<min(height, y + 10) {
                let offset = row * width
                for column in max(0, x - 10)..<min(width, x + 10) {
                    let candidate = pixels[offset + column]
                    let value = Self.luminance(candidate, table)
                    if value < minimum {
                        best = candidate
                        minimum = value
                    }
                }
            }
        }
        return Self.sample(SIMD4(truncatingIfNeeded: best), count: 1)
    }

    func average(_ rect: CGRect) -> NSColor {
        guard let (xs, ys) = bounds(rect) else { return .clear }
        var sum = SIMD4<UInt64>.zero
        for y in ys {
            let offset = y * width
            for x in xs {
                sum &+= SIMD4(truncatingIfNeeded: pixels[offset + x])
            }
        }
        // Unpremultiply once, so transparent pixels don't introduce a black fringe.
        return Self.sample(sum, count: xs.count * ys.count)
    }

    // MARK: - Contrast

    private static func linear(_ channel: Double) -> Double {
        channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
    }

    // Precompute each channel's contribution, including the transfer function.
    private static let wcagTable = (0...255).map {
        SIMD3(0.2126, 0.7152, 0.0722) * linear(Double($0) / 255)
    }
    private static let apcaTable = (0...255).map {
        SIMD3(0.2126729, 0.7151522, 0.0721750) * pow(Double($0) / 255, 2.4)
    }

    private static func luminance(_ pixel: Pixel, _ table: [SIMD3<Double>]) -> Double {
        // Composite translucent pixels over white for visual comparisons only.
        let white = 255 - Int(pixel.w)
        return table[min(255, Int(pixel.x) + white)].x
            + table[min(255, Int(pixel.y) + white)].y
            + table[min(255, Int(pixel.z) + white)].z
    }

    func contrast(_ rect: CGRect, apca: Bool) -> String {
        guard let (xs, ys) = bounds(rect) else { return "—" }
        let table = apca ? Self.apcaTable : Self.wcagTable
        var low = Double.infinity, high = 0.0, total = 0.0
        for y in ys {
            let offset = y * width
            for x in xs {
                let value = Self.luminance(pixels[offset + x], table)
                low = min(low, value)
                high = max(high, value)
                total += value
            }
        }
        if !apca {
            return String(format: "%.2f:1", (high + 0.05) / (low + 0.05))
        }

        // A rectangle has no explicit text/background order. Treat the extreme
        // nearest the mean as the background, favoring light backgrounds on ties.
        let lightBackground = total / Double(xs.count * ys.count) >= (low + high) / 2
        let lc = Self.apca(text: lightBackground ? low : high, background: lightBackground ? high : low)
        return String(format: "Lc %.0f", lc)
    }

    // APCA-W3 0.0.98G-4g, Andrew Somers
    // https://git.apcacontrast.com/documentation/APCA-W3-LaTeX.html
    private static func apca(text: Double, background: Double) -> Double {
        func softBlack(_ y: Double) -> Double {
            y < 0.022 ? y + pow(0.022 - y, 1.414) : y
        }
        let fg = softBlack(text), bg = softBlack(background)
        guard abs(bg - fg) >= 0.0005 else { return 0 }
        if bg > fg {
            let contrast = 1.14 * (pow(bg, 0.56) - pow(fg, 0.57))
            return contrast < 0.1 ? 0 : 100 * (contrast - 0.027)
        }
        let contrast = 1.14 * (pow(bg, 0.65) - pow(fg, 0.62))
        return contrast > -0.1 ? 0 : 100 * (contrast + 0.027)
    }

    // MARK: - Geometry

    /// Compare to the seed, so small changes cannot chain across a gradient.
    private static func matches(_ a: Pixel, _ b: Pixel, tolerance: Int = 8) -> Bool {
        return a == b
            || (abs(Int(a.x) - Int(b.x)) <= tolerance && abs(Int(a.y) - Int(b.y)) <= tolerance
                && abs(Int(a.z) - Int(b.z)) <= tolerance && abs(Int(a.w) - Int(b.w)) <= tolerance)
    }

    private func run(x: Int, y: Int, vertical: Bool, seed: Pixel, tolerance: Int = 8) -> Range<Int> {
        let start = vertical ? x : y * width
        let step = vertical ? width : 1
        let limit = vertical ? height : width
        var lo = vertical ? y : x
        var hi = lo + 1
        while lo > 0 && Self.matches(pixels[start + (lo - 1) * step], seed, tolerance: tolerance) { lo -= 1 }
        while hi < limit && Self.matches(pixels[start + hi * step], seed, tolerance: tolerance) { hi += 1 }
        return lo..<hi
    }

    func span(at point: CGPoint, vertical: Bool, tolerance: Int = 8) -> CGRect {
        let (x, y) = location(point)
        let range = run(x: x, y: y, vertical: vertical, seed: pixels[y * width + x], tolerance: tolerance)
        if vertical { return CGRect(x: x, y: range.lowerBound, width: 1, height: range.count) }
        return CGRect(x: range.lowerBound, y: y, width: range.count, height: 1)
    }

    /// Mark and skip visited parts of a scanline up to 64 pixels at a time.
    private struct Visited {
        private var words: [UInt64]

        init(count: Int) {
            words = [UInt64](repeating: 0, count: (count + 63) / 64)
        }

        func markedCount(at index: Int) -> Int {
            let bits = words[index >> 6] >> (index & 63)
            return (~bits).trailingZeroBitCount
        }

        mutating func mark(_ range: Range<Int>) {
            var i = range.lowerBound
            while i < range.upperBound {
                let bit = i & 63
                let count = min(64 - bit, range.upperBound - i)
                words[i >> 6] |= (UInt64.max >> (64 - count)) << bit
                i += count
            }
        }
    }

    /// Scanline flood fill. Queue complete runs, with just one visited bit per pixel.
    func select(at point: CGPoint) -> CGRect {
        let (x, y) = location(point)
        let seed = pixels[y * width + x]
        var visited = Visited(count: pixels.count)
        var pending: [(Int, Range<Int>)] = []
        var left = x, right = x + 1, top = y, bottom = y + 1

        func scan(row: Int, across columns: Range<Int>) {
            let offset = row * width
            var column = columns.lowerBound
            while column < columns.upperBound {
                let i = offset + column
                let skip = visited.markedCount(at: i)
                if skip > 0 || !Self.matches(pixels[i], seed) {
                    column += max(1, skip)
                    continue
                }
                let xs = run(x: column, y: row, vertical: false, seed: seed)
                visited.mark((offset + xs.lowerBound)..<(offset + xs.upperBound))
                left = min(left, xs.lowerBound)
                right = max(right, xs.upperBound)
                top = min(top, row)
                bottom = max(bottom, row + 1)
                pending.append((row, xs))
                column = xs.upperBound
            }
        }

        scan(row: y, across: x..<(x + 1))
        while let (row, xs) = pending.popLast() {
            if row > 0 { scan(row: row - 1, across: xs) }
            if row + 1 < height { scan(row: row + 1, across: xs) }
        }
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    /// Trim uniform margins only when the perimeter has a majority background.
    func adjust(_ rect: CGRect) -> CGRect {
        guard let (xs, ys) = bounds(rect) else { return .zero }
        var left = xs.lowerBound, right = xs.upperBound
        var top = ys.lowerBound, bottom = ys.upperBound
        let original = CGRect(x: left, y: top, width: xs.count, height: ys.count)
        func pixel(_ x: Int, _ y: Int) -> Pixel { pixels[y * width + x] }
        func visitEdge(_ visit: (Pixel) -> Void) {
            for x in xs {
                visit(pixel(x, top))
                if ys.count > 1 { visit(pixel(x, bottom - 1)) }
            }
            guard ys.count > 2 else { return }
            for y in (top + 1)..<(bottom - 1) {
                visit(pixel(left, y))
                if xs.count > 1 { visit(pixel(right - 1, y)) }
            }
        }

        // Find a majority candidate without a histogram, then verify it. Counting
        // each edge pixel once avoids a bias toward either side of a split image.
        var bg = pixel(left, top), balance = 0
        visitEdge { sample in
            if balance == 0 { bg = sample }
            balance += Self.matches(sample, bg) ? 1 : -1
        }
        balance = 0
        visitEdge { balance += Self.matches($0, bg) ? 1 : -1 }
        guard balance > 0 else { return original }

        func blankRow(_ y: Int) -> Bool { xs.allSatisfy { Self.matches(pixel($0, y), bg) } }
        func blankColumn(_ x: Int) -> Bool { (top..<bottom).allSatisfy { Self.matches(pixel(x, $0), bg) } }
        while top < bottom && blankRow(top) { top += 1 }
        guard top < bottom else { return original }
        while blankRow(bottom - 1) { bottom -= 1 }
        while blankColumn(left) { left += 1 }
        while blankColumn(right - 1) { right -= 1 }
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    // MARK: - Clipboard formats

    static func format(_ color: NSColor, as format: String) -> String {
        guard let rgb = color.usingColorSpace(.sRGB) else { return "—" }
        func unit(_ value: CGFloat) -> Double { min(1, max(0, Double(value))) }
        func byte(_ value: Double) -> Int { Int((value * 255).rounded()) }
        let r = unit(rgb.redComponent), g = unit(rgb.greenComponent), b = unit(rgb.blueComponent)
        let alpha = unit(rgb.alphaComponent)
        let kind = format.uppercased()
        switch kind {
        case "RGB":
            let values = "\(byte(r)), \(byte(g)), \(byte(b))"
            if alpha == 1 { return "rgb(\(values))" }
            return "rgba(\(values), \(String(format: "%.3f", alpha)))"
        case "HSL":
            let high = max(r, g, b), low = min(r, g, b)
            let delta = high - low, lightness = (high + low) / 2
            let saturation = delta == 0 ? 0 : delta / (1 - abs(2 * lightness - 1))
            var hue = 0.0
            if delta > 0 {
                if high == r {
                    hue = (g - b) / delta
                } else if high == g {
                    hue = (b - r) / delta + 2
                } else {
                    hue = (r - g) / delta + 4
                }
            }
            let degrees = (Int((hue * 60).rounded()) + 360) % 360
            let values = String(format: "%d, %.0f%%, %.0f%%", degrees, saturation * 100, lightness * 100)
            if alpha == 1 { return "hsl(\(values))" }
            return "hsla(\(values), \(String(format: "%.3f", alpha)))"
        case "OKLCH":
            let values = oklch(linear(r), linear(g), linear(b))
            let opacity = alpha == 1 ? "" : String(format: " / %.3f", alpha)
            return "oklch(\(values)\(opacity))"
        case "SWIFT":
            return String(
                format: "NSColor(srgbRed: %.3f, green: %.3f, blue: %.3f, alpha: %.3f)",
                r, g, b, alpha)
        default:
            var hex = String(format: "#%02X%02X%02X", byte(r), byte(g), byte(b))
            if alpha < 1 { hex += String(format: "%02X", byte(alpha)) }
            return kind == "CSS" ? "color: \(hex);" : hex
        }
    }

    // Linear sRGB to Oklab (https://bottosson.github.io/posts/oklab/), then polar coordinates.
    private static func oklch(_ red: Double, _ green: Double, _ blue: Double) -> String {
        let l = cbrt(0.4122214708 * red + 0.5363325363 * green + 0.0514459929 * blue)
        let m = cbrt(0.2119034982 * red + 0.6806995451 * green + 0.1073969566 * blue)
        let s = cbrt(0.0883024619 * red + 0.2817188376 * green + 0.6299787005 * blue)
        let lightness = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
        let a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
        let b = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        let chroma = hypot(a, b)
        let hue = chroma < 0.000004 ? 0 : atan2(b, a) * 180 / .pi
        return String(format: "%.1f%% %.3f %.1f", lightness * 100, chroma, hue < 0 ? hue + 360 : hue)
    }
}
