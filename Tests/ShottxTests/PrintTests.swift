import AppKit
import XCTest

@testable import Shottx

@MainActor
final class PrintTests: XCTestCase {
    func testRetinaSelectionRetainsOrientationAndOmitsSurroundingImageInPDF() throws {
        _ = NSApplication.shared
        let area = CGRect(x: 40, y: 30, width: 120, height: 80)
        let image = try XCTUnwrap(
            Raster.render(size: CGSize(width: 220, height: 160)) { context in
                context.setFillColor(NSColor.green.cgColor)
                context.fill(CGRect(x: 0, y: 0, width: 220, height: 160))
                context.setFillColor(NSColor.red.cgColor)
                context.fill(area)
                context.setFillColor(NSColor.blue.cgColor)
                context.fill(CGRect(x: 40, y: 70, width: 120, height: 40))
            })
        let editor = Editor(doc: Document(image))
        defer { editor.window.close() }
        editor.doc.page.scale = 2
        editor.canvas.area = area
        var preview: NSImageView?
        editor.output = { action, bitmap, scale, _, _ in
            XCTAssertEqual(action, "print")
            preview = Output.printView(bitmap, scale: scale)
        }
        editor.run("print")
        let view = try XCTUnwrap(preview)
        let pdf = view.dataWithPDF(inside: view.bounds)
        let provider = try XCTUnwrap(CGDataProvider(data: pdf as CFData))
        let document = try XCTUnwrap(CGPDFDocument(provider))
        XCTAssertEqual(document.numberOfPages, 1)
        let page = try XCTUnwrap(document.page(at: 1))
        let box = page.getBoxRect(.mediaBox)
        XCTAssertEqual(box.size, CGSize(width: 60, height: 40))
        let rendered = try XCTUnwrap(
            Raster.render(size: box.size) { context in
                context.translateBy(x: 0, y: box.height)
                context.scaleBy(x: 1, y: -1)
                context.drawPDFPage(page)
            })
        let pixels = PixelMap(rendered)
        for x in [2, 30, 57] {
            XCTAssertGreaterThan(pixels.color(at: CGPoint(x: x, y: 4)).redComponent, 0.9)
            XCTAssertGreaterThan(pixels.color(at: CGPoint(x: x, y: 36)).blueComponent, 0.9)
        }
    }
}
