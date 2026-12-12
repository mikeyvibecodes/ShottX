import CoreGraphics
import CoreImage
import Foundation
import Vision

enum Recognition {
    private enum Failure: LocalizedError {
        case render, noForeground

        var errorDescription: String? {
            switch self {
            case .render: return "Couldn’t render the processed image."
            case .noForeground: return "Vision couldn’t find a foreground subject."
            }
        }
    }

    private static func textRequest(language: String = "") -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        let language = language.trimmingCharacters(in: .whitespacesAndNewlines)
        request.automaticallyDetectsLanguage = language.isEmpty
        if !language.isEmpty { request.recognitionLanguages = [language] }
        return request
    }

    static func read(_ image: CGImage, language: String, joinLines: Bool) async throws -> String {
        try Task.checkCancellation()
        guard min(image.width, image.height) > 2 else { return "" }
        let text = textRequest(language: language)
        let codes = VNDetectBarcodesRequest()
        try VNImageRequestHandler(cgImage: image).perform([text, codes])
        try Task.checkCancellation()

        let decoded = (codes.results ?? []).compactMap { code -> (box: CGRect, payload: String)? in
            let value = code.payloadStringValue ?? code.payloadData.flatMap { String(data: $0, encoding: .utf8) }
            guard let payload = value, !payload.isEmpty else { return nil }
            return (code.boundingBox, payload)
        }
        // Keep Vision's reading order and discard spurious characters inside decoded codes.
        var lines = (text.results ?? []).compactMap { observation -> String? in
            let bounds = observation.boundingBox
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            guard !decoded.contains(where: { $0.box.contains(center) }) else { return nil }
            return observation.topCandidates(1).first?.string
        }
        lines.append(contentsOf: decoded.map { $0.payload })
        return lines.joined(separator: joinLines ? " " : "\n")
    }

    static func redact(_ image: CGImage, erase: Bool, textOnly: Bool, isolateText: Bool = false) async throws
        -> CGImage
    {
        try Task.checkCancellation()
        let width = image.width, height = image.height
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        var regions = [canvas]
        if textOnly {
            guard min(width, height) > 2 else { return image }
            let text = textRequest()
            text.usesLanguageCorrection = false
            try VNImageRequestHandler(cgImage: image).perform([text])
            try Task.checkCancellation()
            regions = (text.results ?? []).compactMap { observation in
                let box = VNImageRectForNormalizedRect(observation.boundingBox, width, height)
                // Cover antialiased edges and accents that extend past the detected line.
                let padding = max(2, box.height * 0.12)
                let rect = box.insetBy(dx: -padding, dy: -padding).integral.intersection(canvas)
                return rect.isEmpty ? nil : rect
            }
            guard !regions.isEmpty else { return image }
        }

        let space =
            image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
            ?? CGColorSpaceCreateDeviceRGB()
        let output = try bitmap(width, height, space)
        output.setBlendMode(.copy)
        output.draw(image, in: canvas)
        for rect in regions {
            try Task.checkCancellation()
            // Quartz and Vision use lower-left coordinates. Crops and bitmap rows start at the top.
            let pixels = CGRect(
                x: rect.minX, y: canvas.height - rect.maxY,
                width: rect.width, height: rect.height)
            if erase {
                try eraseRegion(pixels, in: output)
            } else {
                guard let crop = image.cropping(to: pixels) else { throw Failure.render }
                // Keep even very large lettering to a few blocks per character height.
                let block = textOnly ? max(14, min(crop.width, crop.height) / 3) : 14
                let tile = try bitmap(max(1, crop.width / block), max(1, crop.height / block), space)
                tile.interpolationQuality = .high
                tile.draw(crop, in: CGRect(x: 0, y: 0, width: tile.width, height: tile.height))
                guard let mosaic = tile.makeImage() else { throw Failure.render }
                output.interpolationQuality = .none
                output.draw(mosaic, in: rect)
            }
        }
        guard let result = output.makeImage() else { throw Failure.render }
        guard textOnly, isolateText else { return result }
        // Never store the untouched content around a detected name in a movable
        // redaction. The edited regions must fully cover even a translucent original.
        let patch = try bitmap(width, height, space)
        patch.clear(canvas)
        patch.clip(to: regions)
        patch.setFillColor(gray: 1, alpha: 1)
        patch.fill(canvas)
        patch.draw(result, in: canvas)
        guard let isolated = patch.makeImage() else { throw Failure.render }
        return isolated
    }

    private static func bitmap(_ width: Int, _ height: Int, _ space: CGColorSpace) throws -> CGContext {
        guard
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Failure.render }
        return context
    }

    private static func eraseRegion(_ pixels: CGRect, in output: CGContext) throws {
        typealias Pixel = SIMD4<UInt8>
        guard let source = output.data?.assumingMemoryBound(to: Pixel.self) else { throw Failure.render }
        let stride = output.bytesPerRow / MemoryLayout<Pixel>.stride

        // Prefer the ring just outside text. At crop boundaries only the inner edge is available.
        let left = max(0, Int(pixels.minX) - 1), right = min(output.width - 1, Int(pixels.maxX))
        let top = max(0, Int(pixels.minY) - 1), bottom = min(output.height - 1, Int(pixels.maxY))
        // Balance the two edges so the longer side cannot skew a horizontal or vertical gradient.
        let radius = min(24, min(right - left, bottom - top) / 4)
        func corner(_ x: Int, _ y: Int) -> SIMD4<Float> {
            let dx = x == left ? 1 : -1, dy = y == top ? 1 : -1
            var samples = [Pixel]()
            for offset in 0...radius {
                samples.append(source[y * stride + x + offset * dx])
                samples.append(source[(y + offset * dy) * stride + x])
            }
            // Select an actual border color at median brightness to reject isolated strokes.
            func brightness(_ p: Pixel) -> Int {
                Int(p.x) + 2 * Int(p.y) + Int(p.z) + Int(p.w)
            }
            samples.sort { brightness($0) < brightness($1) }
            return SIMD4<Float>(samples[samples.count / 2])
        }

        // Bilinearly interpolate premultiplied colors, with a fast path for solid rows.
        let topLeft = corner(left, top), topRight = corner(right, top)
        let bottomLeft = corner(left, bottom), bottomRight = corner(right, bottom)
        let width = Int(pixels.width), height = Int(pixels.height)
        for y in 0..<height {
            if y.isMultiple(of: 128) { try Task.checkCancellation() }
            let row = source + (Int(pixels.minY) + y) * stride + Int(pixels.minX)
            let t = Float(y) / Float(max(1, height - 1))
            let start = topLeft + (bottomLeft - topLeft) * t
            let end = topRight + (bottomRight - topRight) * t
            if start == end {
                row.update(repeating: Pixel(start, rounding: .toNearestOrEven), count: width)
            } else {
                let step = (end - start) / Float(max(1, width - 1))
                for x in 0..<width {
                    row[x] = Pixel(start + step * Float(x), rounding: .toNearestOrEven)
                }
            }
        }
    }

    private static let renderer = CIContext()

    static func cutout(_ image: CGImage) async throws -> CGImage {
        try Task.checkCancellation()
        let handler = VNImageRequestHandler(cgImage: image)
        let request = VNGenerateForegroundInstanceMaskRequest()
        try handler.perform([request])
        try Task.checkCancellation()
        guard let mask = request.results?.first, !mask.allInstances.isEmpty else {
            throw Failure.noForeground
        }
        let buffer = try mask.generateMaskedImage(
            ofInstances: mask.allInstances, from: handler,
            croppedToInstancesExtent: false)
        let foreground = CIImage(cvPixelBuffer: buffer)
        guard let result = renderer.createCGImage(foreground, from: foreground.extent) else {
            throw Failure.render
        }
        return result
    }
}
