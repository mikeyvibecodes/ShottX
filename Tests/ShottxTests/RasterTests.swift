import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import Shottx

final class RasterTests: XCTestCase {
    // Each red component identifies one pixel. Zero denotes transparent space.
    private func grid() throws -> CGImage {
        try XCTUnwrap(
            Raster.render(size: CGSize(width: 4, height: 3)) { context in
                for y in 0..<3 {
                    for x in 0..<4 {
                        let red = CGFloat(y * 4 + x + 1) / 255
                        context.setFillColor(CGColor(srgbRed: red, green: 0, blue: 0, alpha: 1))
                        context.fill(CGRect(x: x, y: y, width: 1, height: 1))
                    }
                }
            })
    }

    // Read raw top-down rows independently of Raster's drawing transforms.
    private func rows(_ result: CGImage?) throws -> [[Int]] {
        let image = try XCTUnwrap(result)
        let width = image.width, height = image.height
        let context = try XCTUnwrap(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return try withExtendedLifetime(context) {
            let data = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            return (0..<height).map { y in
                (0..<width).map { x in
                    let index = (y * width + x) * 4
                    XCTAssertEqual(data[index + 3], data[index] == 0 ? 0 : 255)
                    return Int(data[index])
                }
            }
        }
    }

    func testRenderAndOffsetDrawRestoreGraphicsState() throws {
        let previous = NSGraphicsContext.current
        let result = Raster.render(size: CGSize(width: 5, height: 4)) { context in
            let current = NSGraphicsContext.current
            XCTAssertTrue(current?.cgContext === context)
            XCTAssertEqual(current?.isFlipped, true)
            let transform = context.ctm
            guard let source = try? grid() else { return XCTFail("Could not render nested grid") }
            XCTAssertTrue(NSGraphicsContext.current === current)
            Raster.draw(source, in: CGRect(x: 1, y: 1, width: 4, height: 3), context: context)
            XCTAssertEqual(context.ctm, transform)
        }
        XCTAssertTrue(NSGraphicsContext.current === previous)
        XCTAssertEqual(result?.colorSpace?.name, CGColorSpace.sRGB)
        XCTAssertEqual(
            try rows(result),
            [
                [0, 0, 0, 0, 0], [0, 1, 2, 3, 4],
                [0, 5, 6, 7, 8], [0, 9, 10, 11, 12],
            ])
    }

    func testQuarterTurns() throws {
        let source = try grid()
        XCTAssertEqual(
            try rows(Raster.rotate(source, clockwise: true)),
            [[9, 5, 1], [10, 6, 2], [11, 7, 3], [12, 8, 4]])
        XCTAssertEqual(
            try rows(Raster.rotate(source, clockwise: false)),
            [[4, 8, 12], [3, 7, 11], [2, 6, 10], [1, 5, 9]])
    }

    func testResizePreservesOrientation() throws {
        let resized = try rows(Raster.resize(grid(), size: CGSize(width: 8, height: 6)))
        XCTAssertEqual(resized.count, 6)
        XCTAssertEqual(resized.first?.count, 8)
        let topLeft = try XCTUnwrap(resized.first?.first)
        XCTAssertLessThan(topLeft, try XCTUnwrap(resized.last?.first))
        XCTAssertLessThan(topLeft, try XCTUnwrap(resized.first?.last))
    }

    func testCutJoinsStripsAndClipsAtEdges() throws {
        let source = try grid()
        XCTAssertEqual(
            try rows(Raster.cut(source, rect: CGRect(x: -1, y: 1, width: 6, height: 1))),
            [[1, 2, 3, 4], [9, 10, 11, 12]])
        XCTAssertEqual(
            try rows(Raster.cut(source, rect: CGRect(x: 1, y: 0, width: 2, height: 3))),
            [[1, 4], [5, 8], [9, 12]])
        XCTAssertEqual(
            try rows(Raster.cut(source, rect: CGRect(x: 0, y: -1, width: 4, height: 2))),
            [[5, 6, 7, 8], [9, 10, 11, 12]])
        XCTAssertEqual(
            try rows(Raster.cut(source, rect: CGRect(x: 2, y: 0, width: 4, height: 3))),
            [[1, 2], [5, 6], [9, 10]])
    }

    func testCutClearsOnlyTouchedPixelsOfInteriorSelection() throws {
        let result = Raster.cut(try grid(), rect: CGRect(x: 1.2, y: 1.1, width: 1.2, height: 0.7))
        XCTAssertEqual(try rows(result), [[1, 2, 3, 4], [5, 0, 0, 8], [9, 10, 11, 12]])
    }

    func testReadAppliesEXIFRotationAndReflection() throws {
        let source = try grid()
        let cases: [(CGImagePropertyOrientation, [[Int]])] = [
            (.up, [[1, 2, 3, 4], [5, 6, 7, 8], [9, 10, 11, 12]]),
            (.upMirrored, [[4, 3, 2, 1], [8, 7, 6, 5], [12, 11, 10, 9]]),
            (.down, [[12, 11, 10, 9], [8, 7, 6, 5], [4, 3, 2, 1]]),
            (.downMirrored, [[9, 10, 11, 12], [5, 6, 7, 8], [1, 2, 3, 4]]),
            (.leftMirrored, [[1, 5, 9], [2, 6, 10], [3, 7, 11], [4, 8, 12]]),
            (.right, [[9, 5, 1], [10, 6, 2], [11, 7, 3], [12, 8, 4]]),
            (.rightMirrored, [[12, 8, 4], [11, 7, 3], [10, 6, 2], [9, 5, 1]]),
            (.left, [[4, 8, 12], [3, 7, 11], [2, 6, 10], [1, 5, 9]]),
        ]
        for (orientation, expected) in cases {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".tiff")
            defer { try? FileManager.default.removeItem(at: url) }
            let destination = try XCTUnwrap(
                CGImageDestinationCreateWithURL(
                    url as CFURL, UTType.tiff.identifier as CFString, 1, nil
                ))
            let properties = [kCGImagePropertyOrientation: orientation.rawValue] as CFDictionary
            CGImageDestinationAddImage(destination, source, properties)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            XCTAssertEqual(try rows(Raster.read(url)), expected)
        }
    }

    func testRejectsInvalidSizesAndCuts() throws {
        for size in [
            CGSize.zero, CGSize(width: -1, height: 1), CGSize(width: CGFloat.nan, height: 2),
            CGSize(width: 2, height: CGFloat.infinity), CGSize(width: CGFloat.greatestFiniteMagnitude, height: 1),
            CGSize(width: 400_001, height: 1), CGSize(width: 10_000, height: 10_000),
        ] {
            XCTAssertNil(Raster.render(size: size) { _ in XCTFail("Invalid size reached drawing") })
        }
        let source = try grid()
        XCTAssertNil(Raster.cut(source, rect: .zero))
        XCTAssertNil(Raster.cut(source, rect: CGRect(x: 1.3, y: 1, width: 0, height: 1)))
        XCTAssertNil(Raster.cut(source, rect: CGRect(x: 1, y: 1, width: CGFloat.nan, height: 1)))
        XCTAssertNil(Raster.cut(source, rect: CGRect(x: 0, y: 0, width: 4, height: 3)))
        XCTAssertNil(Raster.cut(source, rect: CGRect(x: 5, y: 0, width: 1, height: 3)))
    }
}
