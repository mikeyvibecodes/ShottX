import AppKit
import XCTest

@testable import Shottx

@MainActor
final class EditorSafetyTests: XCTestCase {
    private var editor: Editor!
    private var doc: Document { editor.doc }
    private let patch = CGRect(x: 8, y: 8, width: 24, height: 24)

    override func setUp() async throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 96, height: 64)
        let image = try XCTUnwrap(
            Raster.render(size: bounds.size) { context in
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(bounds)
                context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
                context.fill(patch.insetBy(dx: 8, dy: 8))
            })
        editor = Editor(doc: Document(image))
    }

    override func tearDown() async throws {
        guard let editor else { return }
        editor.contrastJob?.cancel()
        editor.window.delegate = nil
        editor.window.close()
        self.editor = nil
    }

    private func solid(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, size: CGSize) throws -> CGImage {
        try XCTUnwrap(
            Raster.render(size: size) { context in
                context.setFillColor(red: r, green: g, blue: b, alpha: 1)
                context.fill(CGRect(origin: .zero, size: size))
            })
    }

    private func color(at point: CGPoint, excluding index: Int? = nil) throws -> String {
        let pixels = PixelMap(try XCTUnwrap(doc.rendered(excluding: index)))
        return PixelMap.format(pixels.color(at: point), as: "HEX")
    }

    // Create independent cover assets so tests can deliver results in a known order.
    private func addCover(_ rect: CGRect) throws -> UUID {
        let token = doc.add(try solid(0, 0, 0, size: CGSize(width: 1, height: 1)))
        editor.canvas.addMark(Mark(tool: .blur, a: rect.origin, b: rect.endPoint, asset: token))
        return token
    }

    func testRedactionSourceOmitsMovableInkButRetainsPreviousCovers() throws {
        editor.canvas.addMark(Mark(tool: .rect, a: patch.origin, b: patch.endPoint, color: 0x00ff00, style: 2))
        let base = try XCTUnwrap(doc.redactionSource(patch))
        XCTAssertEqual(PixelMap.format(PixelMap(base).color(at: base.pixels.middle), as: "HEX"), "#FF0000")
        _ = try addCover(patch)
        let composite = try XCTUnwrap(doc.redactionSource(patch))
        XCTAssertEqual(
            PixelMap.format(PixelMap(composite).color(at: composite.pixels.middle), as: "HEX"), "#000000")
    }

    func testOverlayMustBeRasterizedBeforePixelEditing() throws {
        editor.canvas.overlay(try solid(0, 0, 1, size: doc.page.crop.size))
        let previous = doc.page.base
        var notice = ""
        editor.warning = { notice = $0 }
        editor.redact(patch, mode: 1)
        XCTAssertTrue(notice.contains("Rasterize"))
        XCTAssertEqual(doc.page.marks.count, 1)
        XCTAssertTrue(doc.rasterize())
        doc.undo()
        doc.undo(true)
        XCTAssertEqual(doc.assets.count, 1)
        XCTAssertNil(doc.assets[previous])
        XCTAssertTrue(doc.page.marks.isEmpty)
        XCTAssertEqual(try color(at: patch.middle), "#0000FF")
        editor.redact(patch, mode: 1)
        XCTAssertEqual(doc.page.marks.last?.tool, .blur)
    }

    func testLensCannotExposeCoveredPixelsInExportOrIndividualMark() throws {
        _ = try addCover(patch)
        let lens = Mark(tool: .magnify, a: .zero, b: CGPoint(x: 40, y: 40))
        editor.canvas.addMark(lens)
        XCTAssertEqual(try color(at: patch.middle), "#000000")
        let copied = try XCTUnwrap(
            Raster.render(size: lens.rect.size) { context in
                doc.draw(lens, in: context, bounds: lens.rect)
            })
        XCTAssertLessThan(PixelMap(copied).color(at: patch.middle).redComponent, 0.01)
        doc.rotate(clockwise: true)
        XCTAssertEqual(try color(at: CGPoint(x: 44, y: 20)), "#000000")
    }

    func testRedactionIgnoresSavedOpacityAndTransparentPatchReplacesPixels() throws {
        let key = try addCover(patch)
        doc.page.marks[0].opacity = 0
        XCTAssertEqual(try color(at: patch.middle), "#000000")
        let empty = try XCTUnwrap(Raster.render(size: patch.size) { _ in })
        doc.finishRedaction(key, with: empty)
        let output = try XCTUnwrap(doc.rendered(patch))
        let flattened = try XCTUnwrap(
            Raster.render(size: patch.size) { ctx in
                ctx.setFillColor(gray: 0, alpha: 1)
                ctx.fill(output.pixels)
                Raster.draw(output, in: output.pixels, context: ctx)
            })
        XCTAssertLessThan(PixelMap(flattened).color(at: CGPoint(x: 12, y: 12)).redComponent, 0.01)
    }

    func testEraseFinishesWhileOnlyRedoReferencesTheCover() async throws {
        editor.canvas.opacity = 0.1
        editor.canvas.area = patch
        editor.run("erase")
        let mark = try XCTUnwrap(editor.canvas.selection)
        let token = try XCTUnwrap(mark.asset)
        XCTAssertEqual(mark.tool, .blur)
        XCTAssertEqual(mark.opacity, 1)
        XCTAssertEqual(mark.rect, patch)
        XCTAssertEqual(doc.assets[token]?.pixels.size, CGSize(width: 1, height: 1))
        let region = PixelMap(try XCTUnwrap(doc.rendered(patch)))
        XCTAssertLessThan(region.color(at: .zero).redComponent, 0.2)
        XCTAssertLessThan(region.color(at: CGPoint(x: 23, y: 23)).redComponent, 0.2)
        XCTAssertEqual(try color(at: .zero), "#FFFFFF")

        // Keep the main actor until the pending edit is back in the redo stack.
        editor.run("undo")
        XCTAssertEqual(try color(at: patch.middle), "#FF0000")
        editor.run("redo")
        XCTAssertEqual(doc.page.marks.first?.asset, token)
        XCTAssertLessThan(PixelMap(try XCTUnwrap(doc.rendered())).color(at: patch.middle).redComponent, 0.2)
        editor.run("undo")
        let finished = expectation(description: "Erase completed")
        doc.onCommit = { finished.fulfill() }
        await fulfillment(of: [finished], timeout: 5)
        doc.onCommit = nil

        XCTAssertTrue(doc.rendered() === doc.base)
        XCTAssertNil(doc.assets[token])
        editor.run("redo")
        let result = try XCTUnwrap(doc.page.marks.first?.asset)
        XCTAssertEqual(doc.assets[result]?.pixels.size, patch.size)
        XCTAssertEqual(try color(at: patch.middle), "#FFFFFF")
        editor.run("undo")
        XCTAssertTrue(doc.rendered() === doc.base)
    }

    func testOutOfOrderResultsFollowSharedMarksThroughEditsAndHistory() throws {
        let other = patch.offsetBy(dx: 56, dy: 0)
        let first = try addCover(patch)
        let second = try addCover(other)
        editor.canvas.selected = 0
        editor.run("duplicate")
        editor.canvas.edit { $0.translate(20, 0) }
        let moved = try XCTUnwrap(editor.canvas.selection).rect
        editor.run("undo")

        doc.finishRedaction(second, with: try solid(0, 0, 1, size: other.size))
        let blue = try XCTUnwrap(doc.page.marks.first { $0.rect == other }?.asset)
        XCTAssertEqual(doc.page.marks.compactMap(\.asset), [first, blue, first])
        XCTAssertEqual(try color(at: patch.middle), "#000000")
        XCTAssertEqual(try color(at: other.middle), "#0000FF")
        doc.finishRedaction(first, with: try solid(0, 1, 0, size: patch.size))
        let green = try XCTUnwrap(doc.page.marks.first?.asset)
        XCTAssertEqual(doc.page.marks.compactMap(\.asset), [green, blue, green])
        XCTAssertEqual(Set(doc.assets.keys), [doc.page.base, green, blue])
        XCTAssertNil(doc.assets[first])
        XCTAssertNil(doc.assets[second])

        let revision = doc.revision
        doc.finishRedaction(first, with: doc.base)
        XCTAssertEqual(doc.revision, revision)
        editor.run("redo")
        XCTAssertEqual(doc.page.marks.map(\.rect), [patch, other, moved])
        XCTAssertEqual(doc.page.marks.compactMap(\.asset), [green, blue, green])
        XCTAssertEqual(try color(at: moved.middle), "#00FF00")
        editor.run("undo")
        editor.run("undo")
        XCTAssertEqual(doc.page.marks.compactMap(\.asset), [green, blue])
        editor.run("undo")
        XCTAssertEqual(doc.page.marks.compactMap(\.asset), [green])
        XCTAssertEqual(try color(at: patch.middle), "#00FF00")
        XCTAssertEqual(try color(at: other.middle), "#FFFFFF")
    }

    func testRejectedOperationsPreserveRedoAndAbandonedCompletionCannotReplaceANewCover() throws {
        let abandoned = try addCover(patch)
        editor.run("undo")
        let before = doc.revision
        editor.redact(.zero, mode: 0)
        editor.redact(patch.offsetBy(dx: -10, dy: 0), mode: 1)
        editor.canvas.area = doc.page.crop
        editor.run("cutArea")
        XCTAssertEqual(doc.revision, before)
        XCTAssertTrue(doc.rendered() === doc.base)
        XCTAssertEqual(Set(doc.assets.keys), [doc.page.base, abandoned])
        editor.run("redo")
        XCTAssertEqual(doc.page.marks.first?.asset, abandoned)

        editor.run("undo")
        let replacement = try addCover(patch)
        XCTAssertNil(doc.assets[abandoned])
        let revision = doc.revision
        doc.finishRedaction(abandoned, with: doc.base)
        editor.run("redo")
        XCTAssertEqual(doc.revision, revision)
        XCTAssertEqual(Set(doc.assets.keys), [doc.page.base, replacement])
        XCTAssertEqual(doc.page.marks.first?.asset, replacement)
        XCTAssertEqual(try color(at: patch.middle), "#000000")
    }

    func testTextOnlyRequestWithNoTextKeepsSolidCoverAndOneUndoStep() async throws {
        // A two-pixel strip takes Recognition's deterministic no-text path.
        let strip = CGRect(x: 19, y: 8, width: 2, height: 24)
        let notice = expectation(description: "No text found")
        editor.warning = { _ in notice.fulfill() }
        editor.canvas.area = strip
        editor.run("eraseText")
        let token = try XCTUnwrap(editor.canvas.selection?.asset)
        await fulfillment(of: [notice], timeout: 5)
        XCTAssertEqual(doc.revision, 1)
        XCTAssertEqual(doc.page.marks.first?.asset, token)
        XCTAssertNotNil(doc.assets[token])
        let covered = try color(at: strip.middle)
        XCTAssertLessThan(PixelMap(try XCTUnwrap(doc.rendered())).color(at: strip.middle).redComponent, 0.2)
        editor.run("undo")
        XCTAssertEqual(try color(at: strip.middle), "#FF0000")
        editor.run("redo")
        XCTAssertEqual(try color(at: strip.middle), covered)
    }

    func testInsertingAndRaisingOverlaysLeavesInkAndRedactionsOnTop() throws {
        let ink = patch.offsetBy(dx: 48, dy: 0)
        editor.canvas.addMark(Mark(tool: .rect, a: ink.origin, b: ink.endPoint, color: 0xff0000, style: 2))
        let cover = try addCover(patch)
        editor.canvas.overlay(try solid(0, 1, 0, size: doc.page.crop.size))
        let green = try XCTUnwrap(editor.canvas.selection?.asset)
        editor.canvas.overlay(try solid(0, 0, 1, size: doc.page.crop.size))
        let blue = try XCTUnwrap(editor.canvas.selection?.asset)
        XCTAssertEqual(editor.canvas.selected, 1)
        XCTAssertEqual(doc.page.marks.map(\.tool), [.overlay, .overlay, .rect, .blur])
        XCTAssertEqual(try color(at: .zero), "#0000FF")
        XCTAssertEqual(try color(at: .zero, excluding: 1), "#00FF00")
        XCTAssertEqual(try color(at: ink.middle), "#FF0000")
        XCTAssertEqual(try color(at: patch.middle), "#000000")

        editor.canvas.selected = 0
        editor.run("front")
        XCTAssertEqual(editor.canvas.selected, 1)
        XCTAssertEqual(doc.page.marks.compactMap(\.asset), [blue, green, cover])
        XCTAssertEqual(try color(at: .zero), "#00FF00")
        XCTAssertEqual(try color(at: ink.middle), "#FF0000")
        XCTAssertEqual(try color(at: patch.middle), "#000000")
        editor.run("undo")
        XCTAssertEqual(doc.page.marks.compactMap(\.asset), [green, blue, cover])
        editor.run("redo")
        XCTAssertEqual(doc.page.marks.compactMap(\.asset), [blue, green, cover])
    }
}
