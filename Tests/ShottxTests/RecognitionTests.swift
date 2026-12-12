import CoreGraphics
import CoreImage.CIFilterBuiltins
import CoreText
import XCTest

@testable import Shottx

final class RecognitionTests: XCTestCase {
    private typealias Pixel = SIMD4<UInt8>

    private func bitmap(_ width: Int, _ height: Int) throws -> CGContext {
        try XCTUnwrap(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    }

    private func image(_ width: Int, _ height: Int, draw: (CGContext, CGRect) -> Void) throws -> CGImage {
        let context = try bitmap(width, height)
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(canvas)
        draw(context, canvas)
        return try XCTUnwrap(context.makeImage())
    }

    private func pixels(_ image: CGImage) throws -> [Pixel] {
        let context = try bitmap(image.width, image.height)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let data = try XCTUnwrap(context.data).assumingMemoryBound(to: Pixel.self)
        return withExtendedLifetime(context) {
            Array(UnsafeBufferPointer(start: data, count: image.width * image.height))
        }
    }

    private func drawLine(_ string: String, in context: CGContext, y: CGFloat) {
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 48, nil)
        let text = NSAttributedString(string: string, attributes: [.init(kCTFontAttributeName as String): font])
        context.textPosition = CGPoint(x: 55, y: y)
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
    }

    func testAutomaticAndExplicitLanguageWithLineJoining() async throws {
        let input = try image(640, 320) { context, _ in
            drawLine("Blue mountain", in: context, y: 220)
            drawLine("Green valley", in: context, y: 100)
        }
        let separate = try await Recognition.read(input, language: "", joinLines: false)
        let joined = try await Recognition.read(input, language: "en-US", joinLines: true)
        XCTAssertEqual(separate.lowercased(), "blue mountain\ngreen valley")
        XCTAssertEqual(joined.lowercased(), "blue mountain green valley")
    }

    func testQRCodeAndLinearBarcode() async throws {
        let qr = CIFilter.qrCodeGenerator()
        qr.message = Data("local-test:apple".utf8)
        let barcode = CIFilter.code128BarcodeGenerator()
        barcode.message = Data("SHX-6123".utf8)
        barcode.barcodeHeight = 54
        let renderer = CIContext()
        for (output, payload, scale) in [
            (qr.outputImage, "local-test:apple", 12),
            (barcode.outputImage, "SHX-6123", 4),
        ] {
            let code = try XCTUnwrap(output)
            let symbol = try XCTUnwrap(renderer.createCGImage(code, from: code.extent))
            let input = try image(symbol.width * scale + 128, symbol.height * scale + 128) { context, rect in
                context.interpolationQuality = .none
                context.draw(symbol, in: rect.insetBy(dx: 64, dy: 64))
            }
            let value = try await Recognition.read(input, language: "", joinLines: false)
            XCTAssertEqual(value, payload)
        }
    }

    func testMixedTextAndCodePreserveThePayload() async throws {
        let qr = CIFilter.qrCodeGenerator()
        qr.message = Data("item:Blue-72".utf8)
        let code = try XCTUnwrap(qr.outputImage)
        let symbol = try XCTUnwrap(CIContext().createCGImage(code, from: code.extent))
        let input = try image(640, 520) { context, _ in
            drawLine("Blue mountain", in: context, y: 420)
            context.interpolationQuality = .none
            context.draw(symbol, in: CGRect(x: 60, y: 55, width: symbol.width * 10, height: symbol.height * 10))
        }
        let result = try await Recognition.read(input, language: "", joinLines: false)
        let lines = result.components(separatedBy: "\n")
        XCTAssertEqual(lines.first?.lowercased(), "blue mountain")
        XCTAssertEqual(lines.dropFirst(), ["item:Blue-72"])
    }

    func testPixelationAveragesIntoBlocks() async throws {
        let input = try image(112, 56) { context, _ in
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 7, height: 56))
        }
        let output = try await Recognition.redact(input, erase: false, textOnly: false)
        XCTAssertEqual(output.width, input.width)
        XCTAssertEqual(output.height, input.height)
        let result = try pixels(output)
        XCTAssertEqual(result[1], result[12])
        XCTAssertTrue((20...235).contains(result[1].x))
        XCTAssertEqual(result[100].x, 255)
    }

    func testEraseReconstructsGradientDespiteNoisyBorder() async throws {
        let input = try image(160, 120) { context, rect in
            for y in 0..<120 {
                context.setFillColor(gray: CGFloat(y) / 120, alpha: 1)
                context.fill(CGRect(x: 0, y: y, width: 160, height: 1))
            }
            context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            context.fill(rect.insetBy(dx: 6, dy: 6))
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        let output = try await Recognition.redact(input, erase: true, textOnly: false)
        XCTAssertEqual(output.width, input.width)
        XCTAssertEqual(output.height, input.height)
        let result = try pixels(output)
        for row in [10, 30, 60, 90, 110] {
            let sample = result[row * 160 + 80]
            XCTAssertEqual(Int(sample.x), (119 - row) * 255 / 120, accuracy: 10)
            XCTAssertEqual(sample.x, sample.y)
            XCTAssertEqual(sample.w, 255)
        }
    }

    func testErasePreservesTransparentGradient() async throws {
        let input = try image(101, 64) { context, rect in
            context.setBlendMode(.copy)
            for x in 0...100 {
                context.setFillColor(red: 0, green: 0, blue: 1, alpha: CGFloat(x) / 100)
                context.fill(CGRect(x: x, y: 0, width: 1, height: 64))
            }
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(rect.insetBy(dx: 8, dy: 8))
        }
        let output = try await Recognition.redact(input, erase: true, textOnly: false)
        let result = try pixels(output)
        for x in [0, 25, 50, 75, 100] {
            let sample = result[32 * 101 + x]
            XCTAssertEqual(Int(sample.w), x * 255 / 100, accuracy: 2)
            XCTAssertEqual(sample.z, sample.w)
        }
    }

    func testTextOnlyEditsPreserveArtworkBelowText() async throws {
        let input = try image(640, 320) { context, _ in
            context.setFillColor(red: 0.8, green: 0.9, blue: 1, alpha: 1)
            context.fill(CGRect(x: 20, y: 190, width: 550, height: 105))
            drawLine("Blue mountain", in: context, y: 220)
            context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            context.fillEllipse(in: CGRect(x: 100, y: 40, width: 80, height: 80))
        }
        let original = try pixels(input)
        let top = 55 * 640..<110 * 640
        let bottom = 160 * 640..<original.count
        for erase in [true, false] {
            let output = try await Recognition.redact(input, erase: erase, textOnly: true)
            XCTAssertEqual(output.width, input.width)
            XCTAssertEqual(output.height, input.height)
            let result = try pixels(output)
            XCTAssertTrue(result[bottom].elementsEqual(original[bottom]))
            XCTAssertFalse(result[top].elementsEqual(original[top]))
            if erase {
                let background = original[60 * 640 + 30]
                XCTAssertTrue(
                    (60..<105).allSatisfy { y in
                        result[(y * 640 + 40)..<(y * 640 + 420)].allSatisfy { $0 == background }
                    })
            } else {
                XCTAssertTrue(result[top].contains { $0.z < 200 })
            }
        }
    }

    func testTextPatchCarriesNoArtworkFromAroundRecognizedText() async throws {
        let input = try image(640, 320) { context, _ in
            drawLine("Blue mountain", in: context, y: 220)
            context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: 100, y: 40, width: 80, height: 80))
        }
        for erase in [true, false] {
            let patch = try await Recognition.redact(input, erase: erase, textOnly: true, isolateText: true)
            let data = try pixels(patch)
            XCTAssertTrue(data[(160 * 640)...].allSatisfy { $0 == .zero })
            XCTAssertTrue(data[(55 * 640)..<(110 * 640)].contains { $0.w == 255 })
            let doc = Document(input)
            doc.page.marks = [
                Mark(
                    tool: .blur, a: .zero, b: input.pixels.endPoint,
                    style: erase ? 3 : 2, asset: doc.add(patch), isolatedText: true)
            ]
            let rendered = try pixels(XCTUnwrap(doc.rendered()))
            XCTAssertEqual(rendered[240 * 640 + 140], Pixel(255, 0, 0, 255))
        }
    }

    func testBlankAndTinyTextSelections() async throws {
        for size in [1, 256] {
            let input = try image(size, size) { _, _ in }
            let text = try await Recognition.read(input, language: "", joinLines: false)
            XCTAssertEqual(text, "")
            let output = try await Recognition.redact(input, erase: true, textOnly: true)
            XCTAssertTrue(output === input)
        }
    }

    func testForegroundRetainsCanvasAndRemovesBackground() async throws {
        let input = try image(512, 512) { context, rect in
            context.setFillColor(red: 0.9, green: 0.1, blue: 0.15, alpha: 1)
            context.fillEllipse(in: rect.insetBy(dx: 105, dy: 105))
        }
        let output = try await Recognition.cutout(input)
        XCTAssertEqual(output.width, input.width)
        XCTAssertEqual(output.height, input.height)
        let result = try pixels(output)
        XCTAssertLessThan(result[0].w, 10)
        XCTAssertGreaterThan(result[256 * 512 + 256].w, 245)
    }
}
