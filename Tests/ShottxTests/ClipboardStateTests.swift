import AppKit
import XCTest

@testable import Shottx

@MainActor
final class ClipboardStateTests: XCTestCase {
    private var editor: Editor!
    private var clipboard: EditorClipboard!
    private var board: NSPasteboard { clipboard.board }
    private var canvas: Canvas { editor.canvas }
    private var doc: Document { editor.doc }
    private let patch = CGRect(x: 32, y: 20, width: 24, height: 16)

    override func setUp() async throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 128, height: 96)
        let image = try XCTUnwrap(
            Raster.render(size: bounds.size) { context in
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(bounds)
                context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
                context.fill(patch)
            })
        editor = Editor(doc: Document(image))
        clipboard = EditorClipboard(.withUniqueName())
        board.clearContents()
        XCTAssertTrue(board.setString("original", forType: .string))
    }

    override func tearDown() async throws {
        clipboard?.board.releaseGlobally()
        clipboard = nil
        editor?.contrastJob?.cancel()
        editor?.window.delegate = nil
        editor?.window.close()
        editor = nil
    }

    private func color(_ image: CGImage, at point: CGPoint) -> String {
        PixelMap.format(PixelMap(image).color(at: point), as: "HEX")
    }

    // Stay on the main actor until the test has made any intervening changes.
    private func beginCut() throws -> Task<Void, Never> {
        canvas.clear()
        canvas.area = patch
        return try XCTUnwrap(canvas.cut(to: clipboard) { XCTFail("Cut failed: \($0)") })
    }

    func testToolbarCopiesArrowAndBackgroundWhileEditCopyKeepsArrowEditable() async throws {
        editor.clipboard = clipboard
        var publication: Task<Void, Error>?
        editor.output = { [clipboard] command, image, _, _, _ in
            XCTAssertEqual(command, "copy")
            publication = clipboard?.copyImage(image)
        }
        canvas.addMark(Mark(tool: .arrow, a: .init(x: 16, y: 64), b: .init(x: 110, y: 64), color: 0x0000ff))
        let button = try XCTUnwrap(editor.quick.first { $0.identifier?.rawValue == "copy" })
        button.performClick(nil)
        try await XCTUnwrap(publication).value
        let pasted = try XCTUnwrap(readPasteboard(board))
        XCTAssertEqual(pasted.pixels, doc.base.pixels)
        XCTAssertEqual(color(pasted, at: patch.middle), "#FF0000")
        XCTAssertEqual(color(pasted, at: CGPoint(x: 48, y: 64)), "#0000FF")
        canvas.copy(nil)
        canvas.paste(nil)
        XCTAssertEqual(doc.page.marks.map(\.tool), [.arrow, .arrow])
        canvas.clear()
        canvas.area = patch
        canvas.refresh()
        publication = nil
        button.performClick(nil)
        try await XCTUnwrap(publication).value
        let cropped = try XCTUnwrap(readPasteboard(board))
        XCTAssertEqual(cropped.pixels.size, patch.size)
        XCTAssertEqual(color(cropped, at: cropped.pixels.middle), "#FF0000")
    }

    func testToolbarCutThenPasteReplacesOldClipboardAndRestoresRedPixels() async throws {
        editor.clipboard = clipboard
        canvas.area = patch
        canvas.refresh()
        let button = try XCTUnwrap(editor.selectionButtons.first { $0.identifier?.rawValue == "cutArea" })
        button.performClick(nil)
        let cut = try XCTUnwrap(editor.pendingCut)
        canvas.paste(nil)
        XCTAssertTrue(doc.page.marks.isEmpty, "Paste must not insert the previous clipboard while Cut is pending")
        await cut.value
        XCTAssertNil(editor.pendingCut)
        XCTAssertEqual(color(doc.base, at: patch.middle), "#00000000")
        XCTAssertEqual(doc.page.marks.count, 1)
        XCTAssertFalse(editor.pasteAfterCut)
        let layer = try XCTUnwrap(canvas.selection)
        XCTAssertEqual(layer.tool, .overlay)
        let asset = try XCTUnwrap(doc.assets[try XCTUnwrap(layer.asset)])
        XCTAssertEqual(asset.pixels.size, patch.size)
        XCTAssertEqual(color(asset, at: asset.pixels.middle), "#FF0000")
        editor.run("undo")
        editor.run("undo")
        XCTAssertEqual(color(doc.base, at: patch.middle), "#FF0000")
    }

    func testQueuedOverlayPasteIsDiscardedWhenCutLosesClipboardOwnership() async throws {
        editor.clipboard = clipboard
        canvas.area = patch
        editor.run("cutArea")
        let cut = try XCTUnwrap(editor.pendingCut)
        editor.run("pasteOverlay")
        XCTAssertTrue(editor.pasteAfterCut)
        board.clearContents()
        XCTAssertTrue(board.setString("another app", forType: .string))
        await cut.value
        XCTAssertEqual(board.string(forType: .string), "another app")
        XCTAssertFalse(editor.pasteAfterCut)
        XCTAssertEqual(doc.revision, 0)
        XCTAssertTrue(doc.page.marks.isEmpty)
    }

    func testOpenFromClipboardUsesPendingRedactedPixelsAndNeverOpensTheOldImageDuringCut() async throws {
        let app = Application()
        app.editor = editor
        editor.clipboard = clipboard
        board.clearContents()
        XCTAssertTrue(board.setData(try Export.png(doc.base), forType: .png))
        let cover = try XCTUnwrap(
            Raster.render(size: patch.size) { context in
                context.setFillColor(gray: 0, alpha: 1)
                context.fill(CGRect(origin: .zero, size: patch.size))
            })
        canvas.addMark(Mark(tool: .blur, a: patch.origin, b: patch.endPoint, asset: doc.add(cover)))
        let copy = clipboard.copyImage(try XCTUnwrap(doc.rendered()))
        XCTAssertEqual(color(try XCTUnwrap(readPasteboard(board)), at: patch.middle), "#FF0000")
        XCTAssertEqual(color(try XCTUnwrap(app.imageForClipboardOpen()), at: patch.middle), "#000000")
        try await copy.value
        XCTAssertEqual(color(try XCTUnwrap(app.imageForClipboardOpen()), at: patch.middle), "#000000")
        let cut = try beginCut()
        XCTAssertNil(app.imageForClipboardOpen())
        await cut.value
        XCTAssertEqual(app.imageForClipboardOpen()?.pixels.size, patch.size)
    }

    func testAppendWaitsForCutAndRejectsItsPreCutSnapshot() async throws {
        let app = Application()
        app.editor = editor
        editor.clipboard = clipboard
        let original = doc.editRevision
        XCTAssertTrue(app.canAppend(to: doc, revision: original))
        let cut = try beginCut()
        XCTAssertFalse(app.canAppend(to: doc, revision: original))
        await cut.value
        XCTAssertNil(editor.pendingCut)
        XCTAssertFalse(app.canAppend(to: doc, revision: original))
        XCTAssertTrue(app.canAppend(to: doc, revision: doc.editRevision))
    }

    func testImmediateImagePasteSupersedesOldEditableStrokeUntilPublication() async throws {
        let points = [patch.origin, patch.middle, patch.endPoint]
        canvas.addMark(Mark(tool: .pen, a: patch.origin, b: patch.endPoint, points: points))
        XCTAssertTrue(canvas.writeMark(try XCTUnwrap(canvas.selection), to: clipboard))
        let red = try XCTUnwrap(doc.base.cropping(to: patch))
        let task = clipboard.copyImage(red)
        canvas.paste(from: clipboard)
        XCTAssertEqual(canvas.selection?.tool, .overlay)
        XCTAssertEqual(canvas.selection?.rect.size, patch.size)
        try await task.value
        XCTAssertNil(clipboard.pendingImage)
        XCTAssertEqual(color(try XCTUnwrap(readPasteboard(board)), at: .zero), "#FF0000")
    }

    func testNewBoardOwnerInvalidatesInFlightLocalPaste() async throws {
        let task = clipboard.copyImage(doc.base)
        board.clearContents()
        XCTAssertTrue(board.setString("replacement", forType: .string))
        XCTAssertNil(clipboard.pendingImage)
        canvas.paste(from: clipboard)
        XCTAssertEqual(canvas.selection?.text, "replacement")
        do {
            try await task.value
            XCTFail("Replaced a newer clipboard owner")
        } catch is CancellationError {}
    }

    func testClippedHandwritingNeverTransfersHiddenPoints() throws {
        let points = [CGPoint(x: 8, y: 8), CGPoint(x: 30, y: 40), CGPoint(x: 102, y: 10)]
        canvas.addMark(Mark(tool: .pen, a: .init(x: 8, y: 8), b: .init(x: 102, y: 40), points: points))
        doc.crop(to: CGRect(x: 0, y: 0, width: 48, height: 64))
        XCTAssertTrue(canvas.writeMark(try XCTUnwrap(canvas.selection), to: clipboard))
        let png = try XCTUnwrap(readPasteboard(board))
        editor.doc = Document(doc.base)
        canvas.clear()
        canvas.paste(from: clipboard)
        doc.uncrop()
        let copy = try XCTUnwrap(canvas.selection)
        XCTAssertEqual(copy.tool, .overlay)
        XCTAssertTrue(copy.points.isEmpty)
        XCTAssertEqual(copy.rect.size, png.pixels.size)
        XCTAssertLessThanOrEqual(copy.rect.width, 48)
    }

    func testCutPublishesCompositeBeforeRemovingPixelsAndUndoesInOneStep() async throws {
        let crop = CGRect(x: 12, y: 8, width: 96, height: 64)
        doc.crop(to: crop)
        let ink = patch.insetBy(dx: 4, dy: 4)
        canvas.addMark(Mark(tool: .rect, a: ink.origin, b: ink.endPoint, color: 0x00ff00, style: 2))
        let base = doc.base, revision = doc.revision
        let task = try beginCut()
        XCTAssertEqual(doc.revision, revision)
        XCTAssertEqual(board.string(forType: .string), "original")
        await task.value

        let copied = try XCTUnwrap(readPasteboard(board))
        XCTAssertEqual(copied.pixels.size, patch.size)
        XCTAssertEqual(color(copied, at: .zero), "#FF0000")
        XCTAssertEqual(color(copied, at: copied.pixels.middle), "#00FF00")
        XCTAssertEqual(doc.revision, revision + 1)
        XCTAssertNil(canvas.area)
        XCTAssertTrue(doc.page.marks.isEmpty)
        XCTAssertEqual(doc.base.pixels.size, crop.size)
        let local = patch.middle.shifted(-crop.minX, -crop.minY)
        XCTAssertEqual(color(doc.base, at: local), "#00000000")
        XCTAssertEqual(color(doc.base, at: .zero), "#FFFFFF")

        editor.run("undo")
        XCTAssertTrue(doc.base === base)
        XCTAssertEqual(doc.page.crop, crop)
        XCTAssertEqual(doc.page.marks.map(\.rect), [ink])
        XCTAssertEqual(color(try XCTUnwrap(doc.rendered()), at: local), "#00FF00")
        editor.run("redo")
        XCTAssertEqual(color(doc.base, at: local), "#00000000")
    }

    func testFailedEncodingPreservesClipboardOriginalSelectionAndRedo() async throws {
        struct Failure: Error {}
        canvas.addMark(Mark(tool: .oval, a: patch.origin, b: patch.endPoint))
        editor.run("undo")
        canvas.area = patch
        let base = doc.base, revision = doc.revision, count = board.changeCount
        var failure: Error?
        let task = try XCTUnwrap(
            canvas.cut(to: clipboard, prepare: { _ in TransferPNG { throw Failure() } }) { failure = $0 })
        await task.value
        XCTAssertTrue(failure is Failure)
        XCTAssertEqual(board.changeCount, count)
        XCTAssertEqual(board.string(forType: .string), "original")
        XCTAssertEqual(canvas.area, patch)
        XCTAssertTrue(doc.base === base)
        XCTAssertEqual(doc.revision, revision)
        editor.run("redo")
        XCTAssertEqual(doc.page.marks.map(\.tool), [.oval])
    }

    func testInterveningPasteboardOwnerCancelsCutBeforeFirstSuspension() async throws {
        canvas.area = patch
        let base = doc.base
        var failure: Error?
        let task = try XCTUnwrap(canvas.cut(to: clipboard) { failure = $0 })
        board.clearContents()
        XCTAssertTrue(board.setString("new owner", forType: .string))
        await task.value
        XCTAssertTrue(failure is CancellationError)
        XCTAssertEqual(board.string(forType: .string), "new owner")
        XCTAssertTrue(doc.base === base)
        XCTAssertEqual(doc.revision, 0)
        XCTAssertEqual(canvas.area, patch)
    }

    func testMovingMarqueeStillCopiesOriginalPixelsButCutsNeitherArea() async throws {
        let base = doc.base
        let task = try beginCut()
        let moved = patch.offsetBy(dx: 40, dy: 0)
        canvas.area = moved
        await task.value
        XCTAssertEqual(color(try XCTUnwrap(readPasteboard(board)), at: .zero), "#FF0000")
        XCTAssertTrue(doc.base === base)
        XCTAssertEqual(doc.revision, 0)
        XCTAssertEqual(canvas.area, moved)
    }

    func testInterveningEditWithSameMarqueeKeepsNewRevision() async throws {
        let base = doc.base
        let task = try beginCut()
        canvas.addMark(Mark(tool: .rect, a: patch.origin, b: patch.endPoint, color: 0x00ff00, style: 2))
        canvas.clear()
        canvas.area = patch
        await task.value
        XCTAssertEqual(color(try XCTUnwrap(readPasteboard(board)), at: .zero), "#FF0000")
        XCTAssertEqual(color(try XCTUnwrap(doc.rendered()), at: patch.middle), "#00FF00")
        XCTAssertTrue(doc.base === base)
        XCTAssertEqual(doc.revision, 1)
        XCTAssertEqual(canvas.area, patch)
    }

    func testSwitchingDocumentsWithSameRevisionAndMarqueeLeavesBothIntact() async throws {
        let original = doc, base = doc.base
        let task = try beginCut()
        editor.doc = Document(base)
        await task.value
        XCTAssertEqual(color(try XCTUnwrap(readPasteboard(board)), at: .zero), "#FF0000")
        XCTAssertTrue(original.base === base)
        XCTAssertTrue(doc.base === base)
        XCTAssertEqual(original.revision, 0)
        XCTAssertEqual(doc.revision, 0)
        XCTAssertEqual(canvas.area, patch)
    }

    func testDuplicateAndPasteKeepRotatedSketchAndTranslateCropMaskWithEachCopy() throws {
        canvas.addMark(
            Mark(
                tool: .rect, a: patch.origin, b: patch.endPoint, color: 0x123456, weight: 3,
                opacity: 0.75, style: 3, sketchSeed: 42))
        doc.crop(to: CGRect(x: 40, y: 8, width: 80, height: 80))
        doc.rotate(clockwise: true)
        canvas.selected = 0
        let original = try XCTUnwrap(canvas.selection)
        let mask = try XCTUnwrap(original.mask)
        XCTAssertTrue(canvas.writeMark(original, to: clipboard))
        editor.run("duplicate")
        canvas.paste(from: clipboard)
        XCTAssertEqual(doc.page.marks.count, 3)
        for (index, mark) in doc.page.marks.enumerated() {
            let step = CGFloat(index * 12)
            XCTAssertEqual(mark.tool, .rect)
            XCTAssertEqual(mark.a, original.a.shifted(step, step))
            XCTAssertEqual(mark.b, original.b.shifted(step, step))
            XCTAssertEqual(mark.mask, mask.offsetBy(dx: step, dy: step))
            XCTAssertEqual(mark.turns, 1)
            XCTAssertEqual(mark.style, 3)
            XCTAssertEqual(mark.sketchSeed, 42)
            XCTAssertEqual(mark.color, 0x123456)
            XCTAssertEqual(mark.weight, 3)
            XCTAssertEqual(mark.opacity, 0.75)
        }
        editor.run("undo")
        editor.run("undo")
        XCTAssertEqual(doc.page.marks.map(\.rect), [original.rect])
        XCTAssertEqual(doc.page.marks.first?.mask, mask)
    }

    func testExpandedCanvasKeepsCopyClippedAndHiddenCopyPreservesPreviousMark() throws {
        let mask = CGRect(x: 44, y: 24, width: 8, height: 8)
        canvas.addMark(Mark(tool: .rect, a: patch.origin, b: patch.endPoint, color: 0x0000ff, style: 2))
        doc.crop(to: mask)
        doc.page.extend(doc.base.pixels)
        let mark = try XCTUnwrap(canvas.selection)
        XCTAssertTrue(canvas.writeMark(mark, to: clipboard))
        let png = try XCTUnwrap(readPasteboard(board))
        XCTAssertEqual(png.pixels.size, mask.size)
        XCTAssertEqual(color(png, at: png.pixels.middle), "#0000FF")

        let count = board.changeCount
        var hidden = mark
        hidden.mask = .zero
        XCTAssertFalse(canvas.writeMark(hidden, to: clipboard))
        XCTAssertEqual(board.changeCount, count)
        canvas.paste(from: clipboard)
        XCTAssertEqual(canvas.selection?.tool, .rect)
        XCTAssertEqual(canvas.selection?.mask, mask.offsetBy(dx: 12, dy: 12))
        XCTAssertEqual(doc.page.marks.first?.mask, mask)
    }

    func testCroppedRotatedOverlayPastesVisiblePartInAnotherCropAndReusesAsset() throws {
        let image = try XCTUnwrap(
            Raster.render(size: CGSize(width: 40, height: 12)) { context in
                context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: 16, height: 12))
                context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
                context.fill(CGRect(x: 16, y: 0, width: 12, height: 12))
                context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
                context.fill(CGRect(x: 28, y: 0, width: 12, height: 12))
            })
        let source = doc, base = doc.base
        canvas.area = image.pixels.offsetBy(dx: 52, dy: 12)
        canvas.overlay(image)
        doc.crop(to: CGRect(x: 68, y: 4, width: 56, height: 80))
        doc.rotate(clockwise: true)
        canvas.selected = 0
        let original = try XCTUnwrap(canvas.selection)
        XCTAssertTrue(canvas.writeMark(original, to: clipboard))
        let png = try XCTUnwrap(readPasteboard(board))
        XCTAssertEqual(png.pixels.size, CGSize(width: 12, height: 24))
        XCTAssertEqual(color(png, at: CGPoint(x: 6, y: 6)), "#00FF00")
        XCTAssertEqual(color(png, at: CGPoint(x: 6, y: 18)), "#0000FF")

        editor.doc = Document(base)
        doc.crop(to: CGRect(x: 0, y: 0, width: 48, height: 64))
        canvas.clear()
        canvas.paste(from: clipboard)
        let pasted = try XCTUnwrap(canvas.selection)
        let key = try XCTUnwrap(pasted.asset)
        XCTAssertNotEqual(key, original.asset)
        let safeAsset = try XCTUnwrap(doc.assets[key])
        XCTAssertEqual(safeAsset.pixels.size, png.pixels.size)
        XCTAssertEqual(color(safeAsset, at: CGPoint(x: 6, y: 6)), "#00FF00")
        XCTAssertEqual(pasted.rect, CGRect(x: 18, y: 20, width: 12, height: 24))
        let result = try XCTUnwrap(doc.rendered())
        XCTAssertEqual(color(result, at: CGPoint(x: 24, y: 12)), "#FFFFFF")
        XCTAssertEqual(color(result, at: CGPoint(x: 24, y: 26)), "#00FF00")
        XCTAssertEqual(color(result, at: CGPoint(x: 24, y: 38)), "#0000FF")
        canvas.paste(from: clipboard)
        XCTAssertEqual(doc.page.marks.compactMap(\.asset), [key, key])
        XCTAssertEqual(doc.assets.count, 2)
        XCTAssertEqual(source.page.marks.map(\.rect), [original.rect])
        XCTAssertEqual(source.page.marks.first?.mask, original.mask)

        doc.uncrop()
        let uncropped = try XCTUnwrap(doc.rendered())
        XCTAssertEqual(color(uncropped, at: CGPoint(x: 24, y: 12)), "#FFFFFF")
        XCTAssertEqual(color(uncropped, at: CGPoint(x: 24, y: 26)), "#00FF00")
        XCTAssertEqual(color(uncropped, at: CGPoint(x: 24, y: 38)), "#0000FF")
    }

    func testClippedCaptionCannotCarryHiddenTextIntoAnotherDocument() throws {
        let label = Mark(tool: .text, a: .init(x: 8, y: 8), b: .init(x: 120, y: 40), text: "Public Secret")
        canvas.addMark(label)
        doc.crop(to: CGRect(x: 0, y: 0, width: 58, height: 64))
        XCTAssertTrue(canvas.writeMark(try XCTUnwrap(canvas.selection), to: clipboard))
        editor.doc = Document(doc.base)
        canvas.clear()
        canvas.paste(from: clipboard)
        doc.uncrop()
        let pasted = try XCTUnwrap(canvas.selection)
        XCTAssertEqual(pasted.tool, .overlay)
        XCTAssertTrue(pasted.text.isEmpty)
        XCTAssertEqual(pasted.rect.width, 50)
        XCTAssertEqual(try XCTUnwrap(doc.assets[try XCTUnwrap(pasted.asset)]).width, 50)
    }

    func testUnclippedOverlayStillSharesOriginalAndKeepsStyle() throws {
        let base = doc.base
        let mark = Mark(
            tool: .overlay, a: patch.origin, b: patch.endPoint, opacity: 0.6, style: 1, asset: doc.add(base))
        canvas.addMark(mark)
        XCTAssertTrue(canvas.writeMark(mark, to: clipboard))
        canvas.paste(from: clipboard)
        let pasted = try XCTUnwrap(canvas.selection)
        XCTAssertTrue(doc.assets[try XCTUnwrap(pasted.asset)] === base)
        XCTAssertEqual(pasted.style, 1)
        XCTAssertEqual(pasted.opacity, 0.6)
    }

    func testCutAndPasteRetainEditablePathUntilPasteboardChanges() throws {
        let points = [patch.origin, patch.middle.shifted(0, -6), patch.endPoint]
        canvas.addMark(
            Mark(tool: .pen, a: patch.origin, b: patch.endPoint, points: points, style: 1, smoothing: 3))
        canvas.cut(to: clipboard) { XCTFail("Cut failed: \($0)") }
        XCTAssertTrue(doc.page.marks.isEmpty)
        let png = try XCTUnwrap(board.data(forType: .png))
        canvas.paste(from: clipboard)
        let pasted = try XCTUnwrap(canvas.selection)
        XCTAssertEqual(pasted.tool, .pen)
        XCTAssertEqual(pasted.points, points.map { $0.shifted(12, 12) })
        XCTAssertEqual(pasted.smoothing, 3)
        editor.run("undo")
        editor.run("undo")
        XCTAssertEqual(doc.page.marks.first?.points, points)

        board.clearContents()
        XCTAssertTrue(board.setData(png, forType: .png))
        canvas.paste(from: clipboard)
        XCTAssertEqual(canvas.selection?.tool, .overlay)
        XCTAssertEqual(doc.page.marks.map(\.tool), [.overlay, .pen])
    }

    func testPendingCutBlocksOutputsAndResumesAfterSuccess() async throws {
        var images = [CGImage]()
        editor.output = { _, image, _, _, _ in images.append(image) }
        let task = try beginCut()
        for id in ["save", "saveAs", "upload", "wholeCopy", "pin", "print", "read", "gif"] {
            editor.run(id)
        }
        XCTAssertTrue(images.isEmpty)
        XCTAssertNil(editor.imageForDrag())
        await task.value
        editor.run("save")
        XCTAssertEqual(images.count, 1)
        XCTAssertEqual(color(try XCTUnwrap(images.first), at: patch.middle), "#00000000")
    }

    func testCompletionDuringCutPreservesPasteAndResolvedUndo() async throws {
        let region = CGRect(x: 80, y: 60, width: 20, height: 20)
        let token = doc.add(doc.base)
        doc.page.marks = [Mark(tool: .blur, a: region.origin, b: region.endPoint, asset: token)]
        let result = try XCTUnwrap(
            Raster.render(size: region.size) { ctx in
                ctx.setFillColor(gray: 0, alpha: 1)
                ctx.fill(CGRect(origin: .zero, size: region.size))
            })
        let task = try beginCut()
        canvas.paste(nil)
        editor.resolveRedaction(in: doc, token: token, result: result)
        await task.value
        XCTAssertEqual(canvas.selection?.tool, .overlay)
        XCTAssertEqual(color(doc.base, at: patch.middle), "#00000000")
        editor.run("undo")
        editor.run("undo")
        XCTAssertEqual(color(try XCTUnwrap(doc.rendered()), at: region.middle), "#000000")
    }

    func testCopyHorizontalAndVerticalGuides() throws {
        for end in [CGPoint(x: 100, y: 10), CGPoint(x: 10, y: 80)] {
            let guide = Mark(tool: .guide, a: CGPoint(x: 10, y: 10), b: end, style: 1)
            canvas.addMark(guide)
            XCTAssertTrue(canvas.writeMark(guide, to: clipboard))
            let image = try XCTUnwrap(clipboard.image)
            XCTAssertGreaterThan(PixelMap(image).color(at: image.pixels.middle).alphaComponent, 0)
        }
    }

    func testCopyAndDuplicateCannotRecoverConcealedCaptionOrImage() throws {
        let caption = Mark(tool: .text, a: CGPoint(x: 10, y: 20), b: CGPoint(x: 86, y: 36), text: "visible secret")
        let overlay = Mark(tool: .overlay, a: .zero, b: doc.base.pixels.endPoint, asset: doc.add(doc.base))
        for mark in [caption, overlay] {
            for (tool, style) in [(Tool.blur, 1), (.rect, 2), (.oval, 1)] {
                let cover = Mark(tool: tool, a: patch.origin, b: patch.endPoint, color: 0, style: style)
                doc.page.marks = [mark, cover]
                canvas.selected = 0
                let previous = board.changeCount
                XCTAssertFalse(canvas.writeMark(mark, to: clipboard))
                XCTAssertEqual(board.changeCount, previous)
                XCTAssertNil(clipboard.image)
                XCTAssertEqual(board.string(forType: .string), "original")
                canvas.duplicate()
                XCTAssertEqual(doc.page.marks.count, 2)
                XCTAssertFalse(doc.canUndo)
            }
        }
    }
}
