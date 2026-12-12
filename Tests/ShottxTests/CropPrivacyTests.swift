import AppKit
import XCTest

@testable import Shottx

@MainActor
final class CropPrivacyTests: XCTestCase {
    private var editor: Editor!
    private let crop = CGRect(x: 40, y: 0, width: 56, height: 64)

    override func setUp() async throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 96, height: 64)
        let bitmap = try XCTUnwrap(
            Raster.render(size: bounds.size) { context in
                context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
                context.fill(bounds)
            })
        editor = Editor(doc: Document(bitmap))
    }

    override func tearDown() async throws {
        guard let editor else { return }
        editor.contrastJob?.cancel()
        editor.window.delegate = nil
        editor.window.close()
        self.editor = nil
    }

    func testExpandingUnmarkedCanvasToOriginalSizeDoesNotRevealBase() throws {
        editor.canvas.area = crop
        editor.run("crop")
        editor.doc.page.extend(editor.doc.base.pixels)

        let image = try XCTUnwrap(editor.doc.rendered())
        XCTAssertEqual(image.pixels, editor.doc.base.pixels)
        let pixels = PixelMap(image)
        XCTAssertEqual(pixels.color(at: CGPoint(x: 16, y: 8)).alphaComponent, 0)
        XCTAssertEqual(pixels.color(at: CGPoint(x: 72, y: 8)).blueComponent, 1)
        editor.run("uncrop")
        let restored = PixelMap(try XCTUnwrap(editor.doc.rendered()))
        XCTAssertEqual(restored.color(at: CGPoint(x: 16, y: 8)).blueComponent, 1)
    }

    func testRecroppingEntirelyInHiddenAreaKeepsBaseAndInkMaskedAfterExpansion() throws {
        editor.canvas.addMark(
            Mark(
                tool: .rect, a: CGPoint(x: 8, y: 12), b: CGPoint(x: 56, y: 28),
                color: 0xff0000, style: 2))
        let full = editor.doc.base.pixels
        let hidden = CGRect(x: 0, y: 0, width: 32, height: 64)

        func check(left: Bool, right: Bool, line: UInt = #line) throws {
            let image = try XCTUnwrap(editor.doc.rendered())
            XCTAssertEqual(image.pixels, full, line: line)
            let pixels = PixelMap(image)
            for (x, visible) in [(CGFloat(16), left), (CGFloat(48), right)] {
                let base = pixels.color(at: CGPoint(x: x, y: 8))
                let ink = pixels.color(at: CGPoint(x: x, y: 20))
                XCTAssertEqual(PixelMap.format(base, as: "HEX"), visible ? "#0000FF" : "#00000000", line: line)
                XCTAssertEqual(PixelMap.format(ink, as: "HEX"), visible ? "#FF0000" : "#00000000", line: line)
            }
        }

        try check(left: true, right: true)
        editor.canvas.area = crop
        editor.run("crop")
        editor.doc.page.extend(full)
        try check(left: false, right: true)

        editor.canvas.area = hidden
        editor.run("crop")
        XCTAssertEqual(editor.doc.page.crop, hidden)
        editor.doc.page.extend(full)
        try check(left: false, right: false)
    }

    func testDrawingAndRotationKeepBaseAndEarlierInkClippedUntilUncrop() throws {
        // Red straddles the crop edge, yellow is entirely outside, and green is drawn later.
        editor.canvas.addMark(
            Mark(
                tool: .rect, a: CGPoint(x: 8, y: 12), b: CGPoint(x: 56, y: 28),
                color: 0xff0000, style: 2))
        editor.canvas.addMark(
            Mark(
                tool: .rect, a: CGPoint(x: 8, y: 30), b: CGPoint(x: 24, y: 38),
                color: 0xffff00, style: 2))
        editor.canvas.area = crop
        editor.run("crop")
        XCTAssertEqual(editor.doc.page.crop, crop)
        editor.canvas.addMark(
            Mark(
                tool: .rect, a: CGPoint(x: 8, y: 40), b: CGPoint(x: 48, y: 52),
                color: 0x00ff00, style: 2))

        func check(rotated: Bool = false, restored: Bool = false, line: UInt = #line) throws {
            let image = try XCTUnwrap(editor.doc.rendered())
            let pixels = PixelMap(image)
            let frame = editor.doc.page.crop
            func sample(_ x: CGFloat, _ y: CGFloat) -> String {
                let point = rotated ? CGPoint(x: 63 - y, y: x) : CGPoint(x: x, y: y)
                let local = point.shifted(-frame.minX, -frame.minY)
                XCTAssertTrue(image.pixels.contains(local), line: line)
                return PixelMap.format(pixels.color(at: local), as: "HEX")
            }
            XCTAssertEqual(sample(16, 8), restored ? "#0000FF" : "#00000000", line: line)
            XCTAssertEqual(sample(16, 20), restored ? "#FF0000" : "#00000000", line: line)
            XCTAssertEqual(sample(16, 34), restored ? "#FFFF00" : "#00000000", line: line)
            XCTAssertEqual(sample(48, 20), "#FF0000", line: line)
            XCTAssertEqual(sample(16, 46), "#00FF00", line: line)
            XCTAssertEqual(sample(72, 8), "#0000FF", line: line)
        }

        try check()
        editor.run("undo")
        XCTAssertEqual(editor.doc.page.crop, crop)
        editor.run("redo")
        try check()
        editor.run("rotate")
        try check(rotated: true)
        editor.run("undo")
        try check()
        editor.run("redo")
        try check(rotated: true)
        editor.run("uncrop")
        try check(rotated: true, restored: true)
        editor.run("undo")
        try check(rotated: true)
        editor.run("redo")
        try check(rotated: true, restored: true)
    }
}
