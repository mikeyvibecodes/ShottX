import AppKit
import ImageIO
import XCTest

@testable import Shottx

final class OverlayPrivacyTests: XCTestCase {
    private func fixture() throws -> Document {
        let base = try XCTUnwrap(
            Raster.render(size: CGSize(width: 96, height: 64)) { context in
                context.setFillColor(NSColor.blue.cgColor)
                context.fill(CGRect(x: 0, y: 0, width: 96, height: 64))
            })
        let overlay = try XCTUnwrap(
            Raster.render(size: CGSize(width: 48, height: 32)) { context in
                context.setFillColor(NSColor.green.cgColor)
                context.fill(CGRect(x: 0, y: 0, width: 48, height: 32))
                context.setFillColor(NSColor.red.cgColor)
                context.fill(CGRect(x: 0, y: 0, width: 16, height: 32))
            })
        let doc = Document(base)
        let mark = Mark(tool: .overlay, a: CGPoint(x: 16, y: 16), b: CGPoint(x: 64, y: 48), asset: doc.add(overlay))
        _ = doc.insert(mark)
        return doc
    }

    // Inspect the decoded export to catch interpolation across a hidden source edge.
    private func check(_ doc: Document, red expected: Int = 0, file: StaticString = #filePath, line: UInt = #line)
        throws
    {
        let data = try Export.png(XCTUnwrap(doc.rendered()))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(Raster.decode(source))
        let map = PixelMap(image)
        var red = 0, green = 0
        for y in 0..<image.height {
            for x in 0..<image.width {
                let color = map.color(at: CGPoint(x: x, y: y))
                if color.redComponent > 0.01 { red += 1 }
                if color.greenComponent > 0.9 { green += 1 }
            }
        }
        XCTAssertEqual(red, expected, file: file, line: line)
        XCTAssertGreaterThan(green, 0, file: file, line: line)
    }

    func testEnlargedOverlayStillCoversEveryPixelOfAnOffGridCrop() throws {
        for side in [8, 64, 128] {
            let frame = CGRect(x: 0, y: 0, width: 128, height: 128)
            let base = try XCTUnwrap(
                Raster.render(size: frame.size) { context in
                    context.setFillColor(NSColor.red.cgColor)
                    context.fill(frame)
                })
            let overlay = try XCTUnwrap(
                Raster.render(size: CGSize(width: side, height: side)) { context in
                    context.setFillColor(NSColor.green.cgColor)
                    context.fill(frame)
                })
            for box in [CGRect(x: 33, y: 33, width: 62, height: 62), CGRect(x: 35, y: 35, width: 8, height: 8)] {
                let doc = Document(base)
                _ = doc.insert(Mark(tool: .overlay, a: .zero, b: frame.endPoint, asset: doc.add(overlay)))
                doc.crop(to: box)
                try check(doc)
                doc.undo()
                doc.undo(true)
                doc.rotate(clockwise: true)
                XCTAssertTrue(doc.rasterize())
                try check(doc)
            }
        }
    }

    func testComparisonGIFBothFramesStayInsideMarqueeAndUseItsOverlay() throws {
        let doc = try fixture()
        let left = CGRect(x: 32, y: 16, width: 32, height: 32)
        let asset = try XCTUnwrap(doc.page.marks.first?.asset)
        _ = doc.insert(Mark(tool: .overlay, a: .init(x: 68, y: 8), b: .init(x: 92, y: 52), asset: asset))
        XCTAssertEqual(doc.comparisonOverlay(), 1)
        XCTAssertEqual(doc.comparisonOverlay(in: left), 0)
        XCTAssertNil(doc.comparisonFrames(in: CGRect(x: 0, y: 0, width: 8, height: 8)))
        XCTAssertNil(doc.comparisonFrames(in: .zero))
        let frames = try XCTUnwrap(doc.comparisonFrames(in: left))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).gif")
        defer { try? FileManager.default.removeItem(at: url) }
        try Export.gif(before: frames.before, after: frames.after, to: url)
        let gif = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(gif), 2)
        for i in 0..<2 {
            let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(gif, i, nil))
            XCTAssertEqual(frame.pixels.size, left.size)
            let pixels = PixelMap(frame)
            for y in 0..<frame.height {
                for x in 0..<frame.width {
                    let color = pixels.color(at: CGPoint(x: x, y: y))
                    XCTAssertLessThan(color.redComponent, 0.05)
                    XCTAssertGreaterThan(i == 0 ? color.blueComponent : color.greenComponent, 0.95)
                }
            }
        }
    }

    func testComparisonSkipsOverlayCoveredByOpaqueInk() throws {
        let doc = try fixture()
        let box = CGRect(x: 70, y: 8, width: 20, height: 40)
        let asset = try XCTUnwrap(doc.page.marks.first?.asset)
        _ = doc.insert(Mark(tool: .overlay, a: box.origin, b: box.endPoint, asset: asset))
        XCTAssertEqual(doc.comparisonOverlay(), 1)
        let before = doc.page
        _ = doc.insert(Mark(tool: .rect, a: box.origin, b: box.endPoint, color: 0xffffff, style: 2))
        doc.commit(before)
        XCTAssertEqual(doc.comparisonOverlay(), 0)
        doc.undo()
        XCTAssertEqual(doc.comparisonOverlay(), 1)
        doc.undo(true)
        XCTAssertEqual(doc.comparisonOverlay(), 0)
    }

    func testComparisonUsesVisibleOverlayAfterCropRotationAndHistoryNavigation() throws {
        let doc = try fixture()
        XCTAssertTrue(doc.appendCapture(doc.base))
        XCTAssertEqual(doc.comparisonOverlay(), 1)
        doc.crop(to: doc.base.pixels)
        XCTAssertEqual(doc.comparisonOverlay(), 0)
        doc.rotate(clockwise: true)
        XCTAssertEqual(doc.comparisonOverlay(), 0)
        doc.undo()
        doc.undo()
        XCTAssertEqual(doc.comparisonOverlay(), 1)
        doc.undo(true)
        doc.undo(true)
        XCTAssertEqual(doc.comparisonOverlay(), 0)
        doc.page.marks[0].opacity = 0
        XCTAssertNil(doc.comparisonOverlay())
        doc.uncrop()
        XCTAssertEqual(doc.comparisonOverlay(), 1)
    }

    func testMoveCroppedLayerThenRotateAndFlatten() throws {
        let doc = try fixture()
        try check(doc, red: 512)
        doc.crop(to: CGRect(x: 32, y: 0, width: 64, height: 64))
        let before = doc.page
        doc.page.marks[0].translate(16, 0)
        doc.commit(before)
        try check(doc)
        doc.undo()
        try check(doc)
        doc.undo(true)
        for _ in 0..<4 {
            doc.rotate(clockwise: true)
            try check(doc)
        }
        doc.uncrop()
        try check(doc, red: 512)
        doc.undo()
        XCTAssertTrue(doc.rasterize())
        doc.undo()
        try check(doc)
        XCTAssertEqual(doc.assets.count, 1)
    }

    func testResizeDuplicateReCropAndRestorePage() throws {
        let doc = try fixture()
        doc.crop(to: CGRect(x: 32, y: 0, width: 64, height: 64))
        doc.page.marks[0].translate(16, 0)
        for width in [29.5, 59.25, 48.0] {
            doc.page.marks[0].b.x = 32 + width
            try check(doc)
        }
        var duplicate = doc.page.marks[0]
        duplicate.translate(8, 4)
        _ = doc.insert(duplicate)
        doc.crop(to: CGRect(x: 52, y: 4, width: 44, height: 60))
        doc.page.marks[0].translate(9, 0)
        doc.rotate(clockwise: false)
        let encoded = try JSONEncoder().encode(doc.page)
        let restored = try JSONDecoder().decode(Page.self, from: encoded)
        try check(Document(page: restored, assets: doc.assets))
    }
}
