import AppKit
import XCTest

@testable import Shottx

final class InkTests: XCTestCase {
    private typealias Pixel = SIMD4<UInt8>
    private let bounds = CGRect(x: 0, y: 0, width: 160, height: 120)
    private let red = Pixel(255, 0, 0, 255)
    private let green = Pixel(0, 255, 0, 255)
    private let blue = Pixel(0, 0, 255, 255)
    private let yellow = Pixel(255, 255, 0, 255)

    func testUnderlineFollowsAllFourEdgesOnRotation() throws {
        let base = try XCTUnwrap(Raster.render(size: bounds.size) { _ in })
        let doc = Document(base)
        _ = doc.insert(
            Mark(
                tool: .highlight, a: CGPoint(x: 24, y: 26), b: CGPoint(x: 124, y: 52),
                color: 0xff0000, weight: 6, style: 2))
        doc.crop(to: CGRect(x: 12, y: 10, width: 128, height: 70))
        var expected = try XCTUnwrap(doc.rendered())
        for _ in 0..<4 {
            expected = try XCTUnwrap(Raster.rotate(expected, clockwise: true))
            doc.rotate(clockwise: true)
            let actual = try XCTUnwrap(doc.rendered())
            let a = PixelMap(actual), b = PixelMap(expected)
            var mismatches = 0
            for y in 0..<expected.height {
                for x in 0..<expected.width {
                    let p = CGPoint(x: x, y: y)
                    if (a.color(at: p).redComponent > 0.15) != (b.color(at: p).redComponent > 0.15) {
                        mismatches += 1
                    }
                }
            }
            XCTAssertEqual(mismatches, 0)
        }
    }

    private func surface() -> CGContext {
        let context = CGContext(
            data: nil, width: 160, height: 120, bitsPerComponent: 8, bytesPerRow: 640,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        context.clear(bounds)
        return context
    }

    // Off-center seams distinguish crop-relative sampling, a flipped image, and a missing zoom.
    private lazy var source: CGImage = {
        let context = surface()
        for (x, y, rgb) in [(0, 0, red), (72, 0, green), (0, 52, blue), (72, 52, yellow)] {
            context.setFillColor(
                red: CGFloat(rgb.x) / 255, green: CGFloat(rgb.y) / 255,
                blue: CGFloat(rgb.z) / 255, alpha: 1)
            context.fill(CGRect(x: x, y: y, width: 160, height: 120))
        }
        return context.makeImage()!
    }()

    private func draw(_ mark: Mark, crop: CGRect? = nil, asset: CGImage? = nil) -> CGContext {
        let context = surface()
        let previous = NSGraphicsContext.current
        let flipped = NSGraphicsContext(cgContext: context, flipped: true)
        NSGraphicsContext.current = flipped
        defer { NSGraphicsContext.current = previous }
        context.textMatrix = CGAffineTransform(scaleX: 2, y: 3).translatedBy(x: 7, y: 9)
        context.addRect(CGRect(x: 2, y: 4, width: 5, height: 8))
        context.interpolationQuality = .low
        let path = context.path, ctm = context.ctm, matrix = context.textMatrix
        Ink.draw(mark, in: context, base: source, asset: asset, bounds: crop ?? bounds)
        XCTAssertTrue(NSGraphicsContext.current === flipped)
        XCTAssertEqual(context.ctm, ctm)
        XCTAssertEqual(context.textMatrix, matrix)
        XCTAssertEqual(context.path, path)
        XCTAssertEqual(context.boundingBoxOfClipPath, bounds)
        XCTAssertEqual(context.interpolationQuality, .low)
        return context
    }

    private func pixel(_ context: CGContext, _ x: Int, _ y: Int) -> Pixel {
        context.data!.load(fromByteOffset: y * context.bytesPerRow + 4 * x, as: Pixel.self)
    }

    private func bitmap(_ context: CGContext) -> Data {
        Data(bytes: context.data!, count: context.height * context.bytesPerRow)
    }

    private func count(
        _ context: CGContext, _ xs: Range<Int>, _ ys: Range<Int>,
        where matches: (Pixel) -> Bool = { $0.w > 0 }
    ) -> Int {
        var result = 0
        for y in ys {
            for x in xs where matches(pixel(context, x, y)) { result += 1 }
        }
        return result
    }

    func testEveryStyleProducesInkWithoutLeakingGraphicsState() {
        for tool in Tool.allCases {
            let styles = Ink.styles(tool)
            XCTAssertEqual(Set(styles).count, styles.count)
            if tool != .select { XCTAssertFalse(styles.isEmpty) }
            for style in 0..<max(1, styles.count) {
                let mark = Mark(
                    tool: tool, a: CGPoint(x: 19, y: 20), b: CGPoint(x: 140, y: 100),
                    opacity: 0.5, style: style, text: "42", turns: 1)
                let context = draw(mark, asset: source)
                let name = "\(tool) style \(style)"
                XCTAssertEqual(count(context, 0..<160, 0..<120) > 0, tool != .select, name)
                XCTAssertEqual(count(context, 0..<160, 0..<120) { $0.w > 129 }, 0, name)
            }
        }
    }

    func testOverlayTurnsClockwiseWithinItsFrameAndBlurUsesOnlySuppliedPixels() {
        var mark = Mark(tool: .overlay, a: CGPoint(x: 140, y: 90), b: CGPoint(x: 20, y: 30))
        for (turns, expected) in [(0, red), (1, blue), (2, yellow), (3, green), (-1, green)] {
            mark.turns = turns
            let context = draw(mark, asset: source)
            XCTAssertEqual(pixel(context, 35, 40), expected)
            XCTAssertEqual(pixel(context, 80, 25), .zero)
            XCTAssertEqual(pixel(context, 141, 70), .zero)
        }
        XCTAssertEqual(count(draw(mark), 0..<160, 0..<120), 0)
        mark.tool = .blur
        mark.turns = 0
        for style in Ink.styles(.blur).indices {
            mark.style = style
            let processed = draw(mark, asset: source)
            XCTAssertEqual(pixel(processed, 35, 40), red)
            XCTAssertEqual(pixel(processed, 115, 80), yellow)
        }
        mark.turns = 1
        XCTAssertEqual(pixel(draw(mark, asset: source), 35, 40), blue)
        XCTAssertEqual(pixel(draw(mark), 35, 40), Pixel(255, 73, 62, 255))
    }

    func testMagnifierZoomsAroundMarkCenterInAbsoluteImageSpace() {
        let crop = CGRect(x: 20, y: 12, width: 130, height: 100)
        let mark = Mark(tool: .magnify, a: CGPoint(x: 34, y: 14), b: CGPoint(x: 134, y: 114))
        let context = draw(mark, crop: crop)
        // At 2× around (84,64), the source seams at (72,52) move to (60,40).
        XCTAssertEqual(pixel(context, 58, 38), red)
        XCTAssertEqual(pixel(context, 62, 38), green)
        XCTAssertEqual(pixel(context, 58, 42), blue)
        XCTAssertEqual(pixel(context, 62, 42), yellow)
        XCTAssertEqual(pixel(context, 84, 64), yellow)
        XCTAssertEqual(pixel(context, 36, 18), .zero)
        XCTAssertEqual(pixel(context, 84, 113), .zero)
    }

    func testSpotlightLeavesHoleAndOutsideCropUntouched() {
        let crop = CGRect(x: 25, y: 15, width: 110, height: 90)
        let mark = Mark(tool: .spotlight, a: CGPoint(x: 10, y: 30), b: CGPoint(x: 85, y: 90))
        let context = draw(mark, crop: crop)
        XCTAssertEqual(pixel(context, 24, 25), .zero)
        XCTAssertEqual(pixel(context, 11, 50), .zero)
        XCTAssertEqual(pixel(context, 84, 89), .zero)
        XCTAssertEqual(pixel(context, 86, 89).w, 148, accuracy: 1)
        XCTAssertEqual(pixel(context, 95, 106), .zero)
    }

    func testCounterFitsShorterDimensionAndCentersMultipleDigits() {
        let mark = Mark(
            tool: .counter, a: CGPoint(x: 10, y: 30), b: CGPoint(x: 150, y: 90),
            color: 0x0000ff, text: "123")
        let context = draw(mark)
        XCTAssertEqual(pixel(context, 49, 60), .zero)
        XCTAssertEqual(pixel(context, 52, 60), blue)
        XCTAssertEqual(pixel(context, 80, 32), blue)
        XCTAssertEqual(pixel(context, 52, 32), .zero)
        XCTAssertEqual(pixel(context, 111, 60), .zero)
        XCTAssertGreaterThan(count(context, 59..<79, 45..<75) { $0.x > 100 }, 15)
        XCTAssertGreaterThan(count(context, 81..<101, 45..<75) { $0.x > 100 }, 15)
    }

    func testArrowHeadsFollowDirectionAndControlPoint() throws {
        var mark = Mark(tool: .arrow, a: CGPoint(x: 20, y: 70), b: CGPoint(x: 140, y: 70))
        for (style, start, end) in [("Solid", false, true), ("Reversed", true, false), ("Double", true, true)] {
            mark.style = try XCTUnwrap(Ink.styles(.arrow).firstIndex(of: style))
            let context = draw(mark)
            XCTAssertEqual(count(context, 25..<40, 62..<67) > 2, start, style)
            XCTAssertEqual(count(context, 120..<135, 62..<67) > 2, end, style)
            XCTAssertEqual(pixel(context, 80, 70).w, 255)
        }
        mark.style = 0
        mark.bend = CGPoint(x: 80, y: 10)
        let bent = draw(mark)
        XCTAssertEqual(pixel(bent, 80, 70), .zero)
        XCTAssertGreaterThan(count(bent, 75..<85, 36..<46), 20)
        XCTAssertGreaterThan(count(bent, 131..<136, 53..<60), 3)
    }

    func testRulerUsesBothArrowHeadsAndTheSuppliedLabel() {
        var mark = Mark(tool: .ruler, a: CGPoint(x: 10, y: 60), b: CGPoint(x: 150, y: 60), style: 1)
        let plain = draw(mark)
        XCTAssertGreaterThan(count(plain, 14..<19, 56..<59), 1)
        XCTAssertGreaterThan(count(plain, 141..<146, 56..<59), 1)
        mark.text = "7"
        let short = draw(mark)
        mark.text = "140 px"
        let long = draw(mark)
        XCTAssertGreaterThan(count(long, 40..<120, 48..<72) { $0.y > 180 }, 20)
        XCTAssertGreaterThan(count(long, 40..<120, 48..<72), count(short, 40..<120, 48..<72))
    }

    func testTextMeasurementMatchesWeightMultilineBoxAndClockwiseRotation() {
        var mark = Mark(tool: .text, a: .zero, b: .zero, weight: 1, text: "Ink", font: "Missing Test Font")
        let small = Ink.textSize(mark)
        mark.weight = 6
        let single = Ink.textSize(mark)
        XCTAssertGreaterThan(single.width, small.width)
        XCTAssertGreaterThan(single.height, small.height)
        mark.text += "\r\nInk"
        let twoLines = Ink.textSize(mark)
        XCTAssertGreaterThan(twoLines.height, single.height * 1.5)
        XCTAssertLessThan(twoLines.height, single.height * 2.25)
        mark.style = 1
        let boxed = Ink.textSize(mark)
        XCTAssertGreaterThan(boxed.width, twoLines.width)
        XCTAssertGreaterThan(boxed.height, twoLines.height)
        mark.turns = 1
        XCTAssertEqual(Ink.textSize(mark), CGSize(width: boxed.height, height: boxed.width))

        mark.style = 0
        mark.text = "L"
        mark.font = "Helvetica-Bold"
        mark.weight = 16
        let size = Ink.textSize(mark)
        mark.b = CGPoint(x: size.width, y: size.height)
        let rotated = draw(mark)
        // A clockwise L has its long bar along the top and the short stroke at the left.
        let w = Int(size.width), h = Int(size.height)
        let top = count(rotated, 0..<w, 0..<(h / 2))
        let bottom = count(rotated, 0..<w, (h / 2)..<h)
        XCTAssertGreaterThan(top, bottom * 2)
        XCTAssertGreaterThan(count(rotated, 0..<(w / 2), (h / 2)..<h), 15)
        XCTAssertEqual(count(rotated, (w / 2)..<w, (h / 2)..<h), 0)
    }

    func testSketchSeedRestoresTheSameContourAfterCopyAndUndo() throws {
        for tool in [Tool.rect, .oval] {
            let style = try XCTUnwrap(Ink.styles(tool).firstIndex(of: "Sketch"))
            var mark = Mark(
                tool: tool, a: CGPoint(x: 20, y: 30), b: CGPoint(x: 100, y: 90), weight: 6, style: style)
            let legacy = bitmap(draw(mark))
            mark.sketchSeed = 0
            let original = bitmap(draw(mark))
            XCTAssertNotEqual(original, legacy)
            let saved = mark
            mark.sketchSeed = 1
            XCTAssertNotEqual(bitmap(draw(mark)), original)
            mark = saved
            XCTAssertEqual(bitmap(draw(mark)), original)

            var duplicate = try JSONDecoder().decode(Mark.self, from: JSONEncoder().encode(mark))
            duplicate.a.x += 32
            duplicate.b.x += 32
            let translated = surface()
            translated.translateBy(x: 32, y: 0)
            Ink.draw(saved, in: translated, base: source, asset: nil, bounds: bounds)
            XCTAssertEqual(bitmap(draw(duplicate)), bitmap(translated))

            mark.style = 0
            let plain = bitmap(draw(mark))
            mark.sketchSeed = nil
            XCTAssertEqual(bitmap(draw(mark)), plain)
        }
    }

    func testSeededSketchRotatesWithinItsFrameAndRespectsClip() throws {
        for tool in [Tool.rect, .oval] {
            let style = try XCTUnwrap(Ink.styles(tool).firstIndex(of: "Sketch"))
            var mark = Mark(
                tool: tool, a: CGPoint(x: 20, y: 30), b: CGPoint(x: 100, y: 90),
                weight: 6, opacity: 0.5, style: style, sketchSeed: .max)
            let expected = surface()
            expected.translateBy(x: bounds.height, y: 0)
            expected.rotate(by: .pi / 2)
            Ink.draw(mark, in: expected, base: source, asset: nil, bounds: bounds)

            mark.a = CGPoint(x: 90, y: 20)
            mark.b = CGPoint(x: 30, y: 100)
            mark.turns = 1
            let rotated = draw(mark)
            XCTAssertEqual(bitmap(rotated), bitmap(expected))
            XCTAssertEqual(count(rotated, 0..<160, 0..<120) { $0.w > 129 }, 0)
            let clipped = draw(mark, crop: CGRect(x: 0, y: 0, width: 60, height: 120))
            XCTAssertGreaterThan(count(clipped, 30..<60, 20..<100), 100)
            XCTAssertEqual(count(clipped, 60..<160, 0..<120), 0)
        }
    }

    func testPenUsesSampledPointsAndDrawsATap() {
        let sample = CGPoint(x: 35, y: 70)
        var mark = Mark(tool: .pen, a: .zero, b: .zero, points: [sample], weight: 8)
        let tap = draw(mark)
        XCTAssertEqual(pixel(tap, 35, 70).w, 255)
        XCTAssertEqual(pixel(tap, 40, 70), .zero)
        mark.points += [CGPoint(x: 70, y: 10), CGPoint(x: 105, y: 70)]
        let stroke = draw(mark)
        XCTAssertEqual(pixel(stroke, 35, 70).w, 255)
        XCTAssertEqual(pixel(stroke, 105, 70).w, 255)
        XCTAssertGreaterThan(count(stroke, 60..<80, 20..<35), 40)
        XCTAssertEqual(pixel(stroke, 70, 70), .zero)
        mark.style = 2
        let sketch = draw(mark)
        XCTAssertGreaterThan(count(sketch, 60..<80, 20..<35), 40)
        XCTAssertEqual(count(sketch, 65..<75, 5..<16), 0, "Both strokes should round the control point.")
    }

    func testPenSmoothingProgressivelyRoundsCornersAndPinsEndpoints() throws {
        let samples = [CGPoint(x: 20, y: 94), CGPoint(x: 80, y: 14), CGPoint(x: 140, y: 94)]
        for style in Ink.styles(.pen).indices {
            var mark = Mark(tool: .pen, a: .zero, b: .zero, points: samples, style: style)
            let legacy = bitmap(draw(mark))
            var previousTop = -1
            for level in 0...5 {
                mark.smoothing = level
                let stroke = draw(mark)
                let top = try XCTUnwrap((0..<94).first { pixel(stroke, 80, $0).w > 0 })
                XCTAssertGreaterThan(top, previousTop)
                previousTop = top
                XCTAssertGreaterThan(pixel(stroke, 20, 94).w, 0)
                XCTAssertGreaterThan(pixel(stroke, 140, 94).w, 0)
                if level == 0 { XCTAssertGreaterThan(pixel(stroke, 80, 14).w, 0) }
                if level == 1 { XCTAssertEqual(bitmap(stroke), legacy) }
            }
            XCTAssertEqual(mark.points, samples)
        }
    }

    func testPenSmoothingClampsAndPreservesShortStrokes() {
        let a = CGPoint(x: 20, y: 20), b = CGPoint(x: 120, y: 20)
        var mark = Mark(tool: .pen, a: a, b: b, points: [a, CGPoint(x: 60, y: 90), b])
        for (value, limit) in [(Int.min, 0), (Int.max, 5)] {
            mark.smoothing = value
            let clamped = bitmap(draw(mark))
            mark.smoothing = limit
            XCTAssertEqual(bitmap(draw(mark)), clamped)
            var short = mark
            short.points = [a, a]
            XCTAssertEqual(pixel(draw(short), 20, 20).w, 255)
            short.points = []
            XCTAssertEqual(pixel(draw(short), 70, 20).w, 255)
        }
    }

    func testOptionalInkSettingsRoundTripWithExistingMask() throws {
        let mask = CGRect(x: 12, y: 23, width: 67, height: 20)
        var mark = Mark(mask: mask, tool: .pen, a: .zero, b: mask.origin)
        let legacy = try JSONEncoder().encode(mark)
        let decoded = try JSONDecoder().decode(Mark.self, from: legacy)
        XCTAssertNil(decoded.sketchSeed)
        XCTAssertNil(decoded.smoothing)
        mark.sketchSeed = .max
        mark.smoothing = 5
        let restored = try JSONDecoder().decode(Mark.self, from: JSONEncoder().encode(mark))
        XCTAssertEqual(restored.sketchSeed, .max)
        XCTAssertEqual(restored.smoothing, 5)
        XCTAssertEqual(restored.mask, mask)
    }

    func testZeroOpacityAndClampedWeights() {
        var mark = Mark(tool: .line, a: CGPoint(x: 15, y: 60), b: CGPoint(x: 145, y: 60), opacity: 0)
        XCTAssertEqual(count(draw(mark), 0..<160, 0..<120), 0)
        mark.opacity = 2
        mark.weight = 100
        let thick = draw(mark)
        XCTAssertEqual(count(thick, 80..<81, 0..<120), 16)
        XCTAssertEqual(pixel(thick, 80, 60).w, 255)
        mark.weight = 0
        let thin = draw(mark)
        XCTAssertEqual(count(thin, 80..<81, 0..<120), 2)
        XCTAssertEqual(pixel(thin, 80, 60).w, 128, accuracy: 1)
    }

    func testHighlightAndOutlineAreConfinedToTheirFrame() {
        var mark = Mark(tool: .highlight, a: CGPoint(x: 20, y: 30), b: CGPoint(x: 140, y: 90))
        let plain = draw(mark)
        XCTAssertEqual(pixel(plain, 20, 30).w, 87, accuracy: 1)
        mark.style = 1
        let rounded = draw(mark)
        XCTAssertEqual(pixel(rounded, 20, 30), .zero)
        XCTAssertEqual(pixel(rounded, 80, 60), pixel(plain, 80, 60))
        mark.style = 2
        let underline = draw(mark)
        XCTAssertEqual(pixel(underline, 80, 60), .zero)
        XCTAssertEqual(pixel(underline, 80, 88).w, 255)
        XCTAssertEqual(pixel(underline, 80, 90), .zero)
        mark.tool = .rect
        mark.style = 0
        mark.weight = 16
        let outline = draw(mark)
        XCTAssertEqual(pixel(outline, 19, 60), .zero)
        XCTAssertEqual(pixel(outline, 20, 60).w, 255)
        XCTAssertEqual(pixel(outline, 80, 60), .zero)
        mark.style = 2
        XCTAssertEqual(pixel(draw(mark), 80, 60).w, 255)
    }
}
