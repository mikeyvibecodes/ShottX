import AppKit
import XCTest

@testable import Shottx

@MainActor final class SafetyTests: XCTestCase {
    func testRedactionProtectsImmediateExportAndUndoHistory() async throws {
        _ = NSApplication.shared
        let input = try XCTUnwrap(
            Raster.render(size: CGSize(width: 96, height: 64)) { ctx in
                ctx.setFillColor(CGColor(gray: 1, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: 96, height: 64))
            })
        let doc = Document(input)
        let editor = Editor(doc: doc)
        let a = CGRect(x: 4, y: 4, width: 24, height: 24)
        let b = CGRect(x: 50, y: 4, width: 24, height: 24)
        editor.redact(a, mode: 0)
        editor.redact(b, mode: 1)
        let export = PixelMap(try XCTUnwrap(doc.rendered()))
        XCTAssertLessThan(export.color(at: a.middle).redComponent, 0.2)
        XCTAssertLessThan(export.color(at: b.middle).redComponent, 0.2)
        XCTAssertGreaterThan(export.color(at: CGPoint(x: 40, y: 24)).redComponent, 0.9)
        XCTAssertEqual(doc.page.marks.count, 2)
        let key = try XCTUnwrap(doc.page.marks[0].asset)
        let redacted = try XCTUnwrap(
            Raster.render(size: a.size) { ctx in
                ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
                ctx.fill(input.pixels)
            })
        doc.finishRedaction(key, with: redacted)
        doc.undo()
        XCTAssertEqual(doc.page.marks.count, 1)
        let after = PixelMap(try XCTUnwrap(doc.rendered()))
        XCTAssertGreaterThan(after.color(at: a.middle).redComponent, 0.25)
        XCTAssertLessThan(after.color(at: a.middle).redComponent, 0.85)
        doc.undo()
        XCTAssertTrue(doc.rendered() === input)
        doc.undo(true)
        XCTAssertNotNil(doc.page.marks.first?.asset.flatMap { doc.assets[$0] })
    }
    func testDrawingsStayAboveOverlays() async throws {
        let input = try XCTUnwrap(
            Raster.render(size: CGSize(width: 120, height: 120)) { ctx in
                ctx.setFillColor(CGColor(gray: 1, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
            })
        let doc = Document(input)
        let line = Mark(tool: .line, a: CGPoint(x: 10, y: 60), b: CGPoint(x: 110, y: 60), color: 0xff0000)
        XCTAssertEqual(doc.insert(line), 0)
        let overlay = Mark(tool: .overlay, a: .zero, b: input.pixels.endPoint, asset: doc.page.base)
        XCTAssertEqual(doc.insert(overlay), 0)
        XCTAssertEqual(doc.page.marks.last?.tool, .line)
        let center = PixelMap(try XCTUnwrap(doc.rendered())).color(at: input.pixels.middle)
        XCTAssertLessThan(center.greenComponent, 0.1)
    }
}
