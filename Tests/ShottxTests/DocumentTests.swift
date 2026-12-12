import CoreGraphics
import XCTest

@testable import Shottx

final class DocumentTests: XCTestCase {
    // Top-down RGBA fixtures. Each nonzero label is an opaque red value, zero is transparent.
    private typealias Pixel = SIMD4<UInt8>
    private let grid: [[UInt8]] = [[1, 2, 3], [4, 5, 6]]

    private func bitmap(_ width: Int, _ height: Int) throws -> CGContext {
        try XCTUnwrap(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ))
    }

    private func image(_ rows: [[UInt8]]) throws -> CGImage {
        let context = try bitmap(rows[0].count, rows.count)
        let data = try XCTUnwrap(context.data).assumingMemoryBound(to: Pixel.self)
        for (i, value) in rows.joined().enumerated() {
            data[i] = Pixel(value, 0, 0, value == 0 ? 0 : 255)
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func pixels(_ result: CGImage?) throws -> [[UInt8]] {
        let image = try XCTUnwrap(result)
        let context = try bitmap(image.width, image.height)
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let data = try XCTUnwrap(context.data).assumingMemoryBound(to: Pixel.self)
        return withExtendedLifetime(context) {
            (0..<image.height).map { y in
                (0..<image.width).map { x in
                    let pixel = data[y * image.width + x]
                    XCTAssertEqual(pixel, Pixel(pixel.x, 0, 0, pixel.x == 0 ? 0 : 255))
                    return pixel.x
                }
            }
        }
    }

    func testCropAndExpansionRecoverHiddenPixelsAndAddTransparentMargins() throws {
        let source = try image(grid)
        let doc = Document(source, scale: 2)
        let original = doc.page
        doc.page.crop = CGRect(x: 1, y: 0, width: 2, height: 1)
        doc.commit(original)
        XCTAssertEqual(try pixels(doc.rendered()), [[2, 3]])
        let partial = CGRect(x: 0.25, y: -1.5, width: 1.5, height: 2)
        XCTAssertEqual(try pixels(doc.rendered(partial)), [[2]])
        XCTAssertNil(doc.rendered(CGRect(x: 1, y: 0, width: 0, height: 1)))
        XCTAssertNil(doc.rendered(CGRect(x: 0, y: 1, width: 3, height: 1)))

        let cropped = doc.page
        doc.page.extend(CGRect(x: -0.25, y: -0.5, width: 2, height: 2.25))
        doc.commit(cropped)
        XCTAssertEqual(doc.page.crop, CGRect(x: -1, y: -1, width: 4, height: 3))
        XCTAssertEqual(try pixels(doc.rendered()), [[0, 0, 0, 0], [0, 1, 2, 3], [0, 4, 5, 6]])
        XCTAssertTrue(doc.base === source)
        doc.undo()
        XCTAssertEqual(doc.page.crop, cropped.crop)
        doc.undo()
        XCTAssertTrue(doc.rendered() === source)
    }

    func testExpansionLimitsApplyToTheWholeCanvas() {
        let original = CGRect(x: 0, y: 0, width: 1, height: 1)
        for size in [
            CGSize(width: 400_000, height: 1), CGSize(width: 1, height: 400_000),
            CGSize(width: 10_000, height: 9_000),
        ] {
            var page = Page(base: UUID(), crop: original)
            let limit = CGRect(origin: .zero, size: size)
            page.extend(limit)
            XCTAssertEqual(page.crop, limit)
            page.extend(CGRect(origin: limit.endPoint, size: original.size))
            XCTAssertEqual(page.crop, limit)
        }
    }

    func testExclusionSkipsOnlyTheSelectedInstanceOfASharedOverlay() throws {
        let doc = Document(try image(grid))
        let asset = doc.add(try image([[7, 8]]))
        let lower = Mark(tool: .overlay, a: .zero, b: CGPoint(x: 2, y: 1), asset: asset)
        var upper = lower
        upper.translate(1, 0)
        doc.page.marks = [lower, upper]

        XCTAssertEqual(try pixels(doc.rendered()), [[7, 7, 8], [4, 5, 6]])
        XCTAssertEqual(try pixels(doc.rendered(excluding: 0)), [[1, 7, 8], [4, 5, 6]])
        let region = CGRect(x: 1, y: 0, width: 2, height: 2)
        XCTAssertEqual(try pixels(doc.rendered(region, excluding: 1)), [[8, 3], [5, 6]])
        XCTAssertEqual(try pixels(doc.rendered()), [[7, 7, 8], [4, 5, 6]])
        XCTAssertEqual(try pixels(doc.base), grid)
        XCTAssertEqual(doc.revision, 0)
    }

    func testMovingOverlayBeyondLeftEdgeExpandsCanvasAndUndoesAsOneEdit() throws {
        let doc = Document(try image(grid))
        let asset = doc.add(try image([[7, 8]]))
        doc.page.marks = [Mark(tool: .overlay, a: CGPoint(x: 2, y: 1), b: .zero, asset: asset)]
        let before = doc.page
        doc.page.marks[0].translate(-1, 1)
        doc.page.extend(doc.page.marks[0].footprint)
        doc.commit(before)

        XCTAssertEqual(doc.page.crop, CGRect(x: -1, y: 0, width: 4, height: 2))
        XCTAssertEqual(try pixels(doc.rendered()), [[0, 1, 2, 3], [7, 8, 5, 6]])
        XCTAssertEqual(try pixels(doc.rendered(excluding: 0)), [[0, 1, 2, 3], [0, 4, 5, 6]])
        doc.undo()
        XCTAssertEqual(doc.page.crop, before.crop)
        XCTAssertEqual(try pixels(doc.rendered()), [[7, 8, 3], [4, 5, 6]])
        doc.undo(true)
        XCTAssertEqual(try pixels(doc.rendered()), [[0, 1, 2, 3], [7, 8, 5, 6]])
        XCTAssertEqual(Set(doc.assets.keys), [before.base, asset])
    }

    func testClockwiseRotationKeepsCroppedOverlayAlignedThroughUndoAndRedo() throws {
        let doc = Document(try image(grid))
        let asset = doc.add(try image([[7, 8]]))
        doc.page.crop = CGRect(x: 1, y: 0, width: 2, height: 2)
        doc.page.marks = [Mark(tool: .overlay, a: CGPoint(x: 1, y: 1), b: CGPoint(x: 3, y: 2), asset: asset)]
        let original = doc.page
        doc.rotate(clockwise: true)
        let rotated = doc.page
        XCTAssertEqual(rotated.crop, CGRect(x: 0, y: 1, width: 2, height: 2))
        let overlay = try XCTUnwrap(rotated.marks.first)
        XCTAssertEqual(overlay.rect, CGRect(x: 0, y: 1, width: 1, height: 2))
        XCTAssertEqual(overlay.turns, 1)
        XCTAssertEqual(overlay.asset, asset)
        XCTAssertEqual(try pixels(doc.rendered()), [[7, 2], [8, 3]])
        XCTAssertEqual(try pixels(doc.rendered(excluding: 0)), [[5, 2], [6, 3]])

        doc.undo()
        XCTAssertEqual(doc.page.base, original.base)
        XCTAssertEqual(try pixels(doc.rendered()), [[2, 3], [7, 8]])
        doc.undo(true)
        XCTAssertEqual(doc.page.base, rotated.base)
        XCTAssertEqual(try pixels(doc.rendered()), [[7, 2], [8, 3]])
        doc.rotate(clockwise: false)
        XCTAssertEqual(doc.page.crop, original.crop)
        XCTAssertEqual(doc.page.marks.first?.turns, 0)
        XCTAssertEqual(try pixels(doc.rendered()), [[2, 3], [7, 8]])
    }

    func testCounterclockwiseRotationTransformsCurvesAndFreehandPointsAroundTheBase() throws {
        let doc = Document(try image(grid))
        doc.page.crop = CGRect(x: -1, y: 1, width: 5, height: 2)
        let curve = Mark(
            tool: .arrow, a: CGPoint(x: -1, y: 1), b: CGPoint(x: 3, y: 2),
            bend: CGPoint(x: 1, y: 3))
        let pen = Mark(
            tool: .pen, a: .zero, b: CGPoint(x: 3, y: 2),
            points: [.zero, CGPoint(x: 2, y: 0.5), CGPoint(x: 3, y: 2)])
        doc.page.marks = [curve, pen]
        doc.rotate(clockwise: false)
        XCTAssertEqual(try pixels(doc.base), [[3, 6], [2, 5], [1, 4]])
        XCTAssertEqual(doc.page.crop, CGRect(x: 1, y: -1, width: 2, height: 5))
        let arrow = try XCTUnwrap(doc.page.marks.first)
        XCTAssertEqual(arrow.a, CGPoint(x: 1, y: 4))
        XCTAssertEqual(arrow.b, CGPoint(x: 2, y: 0))
        XCTAssertEqual(arrow.bend, CGPoint(x: 3, y: 2))
        XCTAssertEqual(
            doc.page.marks.last?.points, [CGPoint(x: 0, y: 3), CGPoint(x: 0.5, y: 1), CGPoint(x: 2, y: 0)])
    }

    func testEditAfterUndoDropsRedoAssetsButKeepsUndoableOverlays() throws {
        let doc = Document(try image(grid), scale: 2, source: "fixture")
        var revisions: [Int] = []
        doc.onCommit = { [weak doc] in revisions.append(doc?.revision ?? -1) }
        let original = doc.page
        let asset = doc.add(try image([[7, 8]]))
        doc.page.marks = [Mark(tool: .overlay, a: .zero, b: CGPoint(x: 2, y: 1), asset: asset)]
        doc.page.crop = CGRect(x: 0, y: 0, width: 2, height: 1)
        doc.commit(original)

        doc.replace(try image([[9]]))
        let replacement = doc.page.base
        XCTAssertTrue(doc.page.marks.isEmpty)
        XCTAssertEqual(doc.page.crop, CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertEqual(try pixels(doc.rendered()), [[9]])
        XCTAssertEqual(doc.page.id, original.id)
        XCTAssertEqual(doc.page.source, "fixture")
        XCTAssertEqual(doc.page.scale, 2)

        doc.undo()
        XCTAssertEqual(try pixels(doc.rendered()), [[7, 8]])
        let annotated = doc.page
        doc.page.marks.removeAll()
        doc.commit(annotated)
        XCTAssertNil(doc.assets[replacement])
        XCTAssertEqual(Set(doc.assets.keys), [original.base, asset])
        doc.undo(true)
        XCTAssertEqual(try pixels(doc.rendered()), [[1, 2]])
        doc.undo()
        XCTAssertEqual(try pixels(doc.rendered()), [[7, 8]])
        doc.undo()
        doc.undo()
        XCTAssertEqual(try pixels(doc.rendered()), grid)
        XCTAssertEqual(revisions, [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(doc.revision, 6)
    }

    func testHistoryKeepsExactlyOneHundredUndoStepsAndPrunesExpiredBases() throws {
        let tile = try image([[1]])
        let doc = Document(tile)
        var keys = [doc.page.base]
        for _ in 1...101 {
            doc.replace(tile)
            keys.append(doc.page.base)
        }
        XCTAssertEqual(Set(doc.assets.keys), Set(keys.dropFirst()))
        for expected in keys.dropFirst().dropLast().reversed() {
            doc.undo()
            XCTAssertEqual(doc.page.base, expected)
        }
        doc.undo()
        XCTAssertEqual(doc.page.base, keys[1])
        XCTAssertEqual(doc.revision, 201)
    }

    func testHistoryBudgetCountsSharedKeysOnceAndProtectsTheMostRecentUndo() throws {
        // Reuse one 4 MiB allocation for 48 asset IDs to exercise the 192 MiB boundary.
        let tile = try XCTUnwrap(bitmap(1024, 1024).makeImage())
        let doc = Document(tile)
        let original = doc.page
        doc.page.marks = (1..<48).map { _ in
            Mark(tool: .overlay, a: .zero, b: CGPoint(x: 1024, y: 1024), asset: doc.add(tile))
        }
        doc.commit(original)
        let full = doc.page
        doc.page.crop = CGRect(x: 0, y: 0, width: 10, height: 10)
        doc.commit(full)
        doc.undo()
        doc.undo()
        XCTAssertTrue(doc.page.marks.isEmpty)
        doc.undo(true)
        doc.undo(true)

        doc.replace(tile)
        XCTAssertEqual(doc.assets.count, 49)
        doc.undo()
        XCTAssertEqual(doc.page.marks.count, 47)
        XCTAssertTrue(full.keys.isSubset(of: doc.assets.keys))
        doc.undo()
        XCTAssertEqual(doc.page.crop, CGRect(x: 0, y: 0, width: 10, height: 10))
        doc.undo(true)
        doc.replace(tile)
        XCTAssertEqual(doc.assets.count, 2)
        XCTAssertTrue(full.keys.isDisjoint(with: doc.assets.keys))
    }

    func testAppendExportsBothSourcesAndSupportsUndo() throws {
        let doc = Document(try image(grid))
        let addition = try image([[8, 9]])
        XCTAssertTrue(doc.appendCapture(addition))
        XCTAssertEqual(try pixels(doc.rendered()), [[1, 2, 3, 8, 9], [4, 5, 6, 0, 0]])
        doc.undo()
        XCTAssertEqual(try pixels(doc.rendered()), grid)
        doc.undo(true)
        XCTAssertEqual(doc.page.marks.first?.tool, .overlay)
        XCTAssertEqual(doc.page.marks.first?.opacity, 1)
    }

    func testOversizeAppendLeavesDocumentAndAssetsUntouched() throws {
        let doc = Document(try image(grid))
        doc.page.crop.size.width = 400_000
        XCTAssertFalse(doc.appendCapture(try image([[1]])))
        XCTAssertEqual(doc.assets.count, 1)
        XCTAssertTrue(doc.page.marks.isEmpty)
        XCTAssertEqual(doc.revision, 0)
    }
}
