import AppKit
import XCTest

@testable import Shottx

@MainActor
final class CanvasTests: XCTestCase {
    private var editor: Editor!
    private var canvas: Canvas { editor.canvas }
    private var doc: Document { canvas.doc }
    private let patch = CGRect(x: 32, y: 24, width: 48, height: 32)

    override func setUp() async throws {
        _ = NSApplication.shared
        let size = CGSize(width: 320, height: 200)
        let image = try XCTUnwrap(
            Raster.render(size: size) { context in
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fill(CGRect(origin: .zero, size: size))
                context.setFillColor(CGColor(gray: 0, alpha: 1))
                context.fill(patch)
            })
        editor = Editor(doc: Document(image))
        canvas.frame = CGRect(x: 0, y: 0, width: 400, height: 280)
        canvas.snap = false
        canvas.pointUnits = false
        canvas.color = 0xff0000
        canvas.weight = 4
        canvas.opacity = 1
        canvas.styles = [:]
        canvas.fit()
    }

    override func tearDown() async throws {
        guard let editor else { return }
        editor.contrastJob?.cancel()
        editor.window.delegate = nil
        editor.window.close()
        self.editor = nil
    }

    // Inputs are image pixels. Convert through the flipped view into window coordinates,
    // then deliver directly to the responder without posting anything to the event queue.
    private func mouse(
        _ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat,
        _ flags: NSEvent.ModifierFlags = []
    ) throws {
        try mouse(type, at: canvas.screen(CGPoint(x: x, y: y)), flags)
    }

    private func mouse(
        _ type: NSEvent.EventType, at point: CGPoint,
        _ flags: NSEvent.ModifierFlags = []
    ) throws {
        let event = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: type, location: canvas.convert(point, to: nil), modifierFlags: flags, timestamp: 0,
                windowNumber: editor.window.windowNumber, context: nil, eventNumber: 0,
                clickCount: 1, pressure: 1
            ))
        switch type {
        case .leftMouseDown: canvas.mouseDown(with: event)
        case .leftMouseDragged: canvas.mouseDragged(with: event)
        case .leftMouseUp: canvas.mouseUp(with: event)
        case .mouseMoved: canvas.mouseMoved(with: event)
        default: XCTFail("Unexpected mouse event \(type)")
        }
    }

    private func drag(
        _ x: CGFloat, _ y: CGFloat, to endX: CGFloat, _ endY: CGFloat,
        _ flags: NSEvent.ModifierFlags = []
    ) throws {
        try mouse(.leftMouseDown, x, y, flags)
        try mouse(.leftMouseDragged, endX, endY, flags)
        try mouse(.leftMouseUp, endX, endY, flags)
    }

    private func click(_ x: CGFloat, _ y: CGFloat, _ flags: NSEvent.ModifierFlags = []) throws {
        let point = canvas.screen(CGPoint(x: x, y: y))
        try mouse(.leftMouseDown, at: point, flags)
        try mouse(.leftMouseUp, at: point, flags)
    }

    private func key(
        _ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [],
        up: Bool = false
    ) throws {
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: up ? .keyUp : .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: editor.window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
            ))
        if up { canvas.keyUp(with: event) } else { canvas.keyDown(with: event) }
    }

    private func preview() throws -> PixelMap {
        let image = try XCTUnwrap(
            Raster.render(size: canvas.bounds.size) { _ in
                canvas.draw(canvas.bounds)
            })
        return PixelMap(image)
    }

    func testShiftDragPreviewsReverseSquareThenCommitsExactlyOnce() throws {
        try key("r", 15)
        canvas.styles[.rect] = 2  // Solid
        try mouse(.leftMouseDown, 220, 100)
        try mouse(.leftMouseDragged, 160, 80, .shift)
        let box = CGRect(x: 160, y: 40, width: 60, height: 60)
        let sample = CGPoint(x: 180, y: 55)
        XCTAssertEqual(canvas.draft?.rect, box)
        XCTAssertTrue(doc.page.marks.isEmpty)
        XCTAssertTrue(doc.rendered() === doc.base)
        let draft = try preview()
        XCTAssertEqual(draft.color(at: canvas.screen(sample)).greenComponent, 0)
        XCTAssertEqual(draft.color(at: canvas.screen(CGPoint(x: 180, y: 110))).greenComponent, 1)

        try mouse(.leftMouseUp, 160, 80, .shift)
        XCTAssertNil(canvas.draft)
        XCTAssertEqual(canvas.tool, .rect)
        XCTAssertEqual(canvas.selection?.tool, .rect)
        XCTAssertEqual(canvas.selection?.rect, box)
        XCTAssertEqual(doc.revision, 1)
        let rendered = PixelMap(try XCTUnwrap(doc.rendered()))
        XCTAssertEqual(PixelMap.format(rendered.color(at: sample), as: "HEX"), "#FF0000")
        doc.undo()
        XCTAssertTrue(doc.rendered() === doc.base)
        doc.undo(true)
        XCTAssertEqual(doc.page.marks.first?.rect, box)
    }

    func testTinyDragsAndEscapeDiscardTheDraftEvenAfterMouseUp() throws {
        canvas.choose(.oval)
        try click(110, 60)
        try drag(110, 60, to: 111, 60)
        XCTAssertNil(canvas.draft)
        XCTAssertEqual(canvas.tool, .oval)
        try mouse(.leftMouseDown, 110, 60)
        try mouse(.leftMouseDragged, 185, 120)
        XCTAssertNotNil(canvas.draft)
        try key("\u{1b}", 53)
        try mouse(.leftMouseDragged, 200, 130)
        try mouse(.leftMouseUp, 200, 130)
        XCTAssertNil(canvas.draft)
        XCTAssertNil(canvas.selection)
        XCTAssertNil(canvas.area)
        XCTAssertEqual(canvas.tool, .oval)
        try key("\u{1b}", 53)
        XCTAssertEqual(canvas.tool, .select)
        XCTAssertTrue(doc.page.marks.isEmpty)
        XCTAssertEqual(doc.revision, 0)
    }

    func testSpaceDuringFreehandStrokeRepositionsExistingPointsAndResumesDrawing() throws {
        canvas.choose(.pen)
        let offset = canvas.offset
        try mouse(.leftMouseDown, 50, 40)
        try mouse(.leftMouseDragged, 90, 60)
        try key(" ", 49)
        try mouse(.leftMouseDragged, 110, 50)
        XCTAssertEqual(canvas.draft?.points, [CGPoint(x: 70, y: 30), CGPoint(x: 110, y: 50)])
        try key(" ", 49, up: true)
        // The release can carry a final sample without a matching drag event.
        try mouse(.leftMouseUp, 80, 90)
        XCTAssertEqual(
            canvas.selection?.points,
            [
                CGPoint(x: 70, y: 30), CGPoint(x: 110, y: 50), CGPoint(x: 80, y: 90),
            ])
        XCTAssertEqual(canvas.selection?.rect, CGRect(x: 70, y: 30, width: 40, height: 60))
        XCTAssertEqual(canvas.offset, offset)
        XCTAssertEqual(doc.revision, 1)
    }

    func testShiftSnapsArrowToDiagonalAndCommandOnReleaseReversesIt() throws {
        try key("a", 0)
        try mouse(.leftMouseDown, 50, 40)
        try mouse(.leftMouseDragged, 110, 120, .shift)
        let draft = try XCTUnwrap(canvas.draft)
        XCTAssertEqual(draft.a, CGPoint(x: 50, y: 40))
        XCTAssertEqual(draft.b.x - draft.a.x, draft.b.y - draft.a.y, accuracy: 0.001)
        XCTAssertEqual(draft.a.distance(draft.b), 100, accuracy: 0.001)
        try mouse(.leftMouseUp, 110, 120, [.shift, .command])
        let arrow = try XCTUnwrap(canvas.selection)
        XCTAssertEqual(arrow.tool, .arrow)
        XCTAssertEqual(arrow.a, draft.b)
        XCTAssertEqual(arrow.b, draft.a)
        XCTAssertEqual(doc.revision, 1)
    }

    func testMagnifierStaysSquareDuringCreationAndHandleResizeWithoutShift() throws {
        try key("m", 46)
        try drag(110, 70, to: 140, 120)
        XCTAssertEqual(canvas.selection?.tool, .magnify)
        XCTAssertEqual(canvas.selection?.rect, CGRect(x: 110, y: 70, width: 50, height: 50))
        try drag(160, 120, to: 190, 85)
        XCTAssertEqual(canvas.selection?.rect, CGRect(x: 110, y: 70, width: 80, height: 80))
        XCTAssertEqual(doc.page.marks.count, 1)
        doc.undo()
        XCTAssertEqual(canvas.selection?.rect, CGRect(x: 110, y: 70, width: 50, height: 50))
    }

    func testMagnifierKeyboardResizeKeepsSquareAfterDragAndUndo() throws {
        canvas.choose(.magnify)
        try drag(110, 70, to: 140, 120)
        try key("\u{f703}", 124, [.command, .shift])
        XCTAssertEqual(canvas.selection?.rect.size, CGSize(width: 60, height: 60))
        try key("\u{f700}", 126, .command)
        XCTAssertEqual(canvas.selection?.rect.size, CGSize(width: 59, height: 59))
        doc.undo()
        XCTAssertEqual(canvas.selection?.rect.size, CGSize(width: 60, height: 60))
    }

    func testArrowBendEndpointAndKeyboardTranslationAreIndependentEdits() throws {
        canvas.choose(.arrow)
        try drag(60, 100, to: 220, 100)
        try key("v", 9)
        try click(90, 100)
        XCTAssertEqual(doc.revision, 1, "Selecting an existing mark must not consume an undo step")
        try drag(140, 100, to: 125, 40)
        // The grip stays under the pointer. The quadratic control moves twice as far.
        let control = CGPoint(x: 110, y: -20)
        XCTAssertEqual(canvas.selection?.bend, control)
        XCTAssertEqual(canvas.cursor(at: canvas.screen(CGPoint(x: 125, y: 40)), flags: []), .pointingHand)
        try drag(220, 100, to: 240, 120)
        XCTAssertEqual(canvas.selection?.b, CGPoint(x: 240, y: 120))
        XCTAssertEqual(canvas.selection?.bend, control)
        try key("\u{f700}", 126, .shift)
        XCTAssertEqual(canvas.selection?.a, CGPoint(x: 60, y: 90))
        XCTAssertEqual(canvas.selection?.b, CGPoint(x: 240, y: 110))
        XCTAssertEqual(canvas.selection?.bend, control.shifted(0, -10))
        XCTAssertEqual(doc.revision, 4)
        doc.undo()
        XCTAssertEqual(canvas.selection?.bend, control)
        doc.undo()
        XCTAssertEqual(canvas.selection?.b, CGPoint(x: 220, y: 100))
        doc.undo()
        XCTAssertNil(canvas.selection?.bend)
    }

    func testPenClickPaintsDotAndResizingScalesTheWholeSampledPath() throws {
        try key("d", 2)
        try click(230, 90)
        XCTAssertEqual(canvas.tool, .pen)
        let pixels = PixelMap(try XCTUnwrap(doc.rendered()))
        XCTAssertEqual(pixels.color(at: CGPoint(x: 230, y: 90)).greenComponent, 0)
        try mouse(.leftMouseDown, 100, 80)
        try mouse(.leftMouseDragged, 120, 40)
        try mouse(.leftMouseDragged, 80, 60)
        try mouse(.leftMouseUp, 80, 60)
        let path = try XCTUnwrap(canvas.selection)
        XCTAssertEqual(path.rect, CGRect(x: 80, y: 40, width: 40, height: 40))
        XCTAssertEqual(path.points, [CGPoint(x: 100, y: 80), CGPoint(x: 120, y: 40), CGPoint(x: 80, y: 60)])
        try key("v", 9)
        try click(100, 80)
        try drag(120, 80, to: 160, 60)
        XCTAssertEqual(
            canvas.selection?.points,
            [
                CGPoint(x: 120, y: 60), CGPoint(x: 160, y: 40), CGPoint(x: 80, y: 50),
            ])
        doc.undo()
        XCTAssertEqual(canvas.selection?.points, path.points)
    }

    func testResizingPenAcrossAnchorTwicePreservesSignedScaleAndControlDisablesSnap() throws {
        canvas.snap = true
        let points = [CGPoint(x: 40, y: 30), CGPoint(x: 70, y: 55), CGPoint(x: 100, y: 80)]
        doc.page.marks = [Mark(tool: .pen, a: points[0], b: points[2], points: points)]
        try click(70, 55)
        try drag(100, 80, to: 20, 90)
        XCTAssertEqual(canvas.selection?.points.last, CGPoint(x: 20, y: 90))
        try drag(20, 90, to: 10, 98, .control)
        XCTAssertEqual(
            canvas.selection?.points,
            [
                CGPoint(x: 40, y: 30), CGPoint(x: 25, y: 64), CGPoint(x: 10, y: 98),
            ])
        XCTAssertEqual(canvas.selection?.b, CGPoint(x: 10, y: 98))
    }

    func testSlowOptionDragWithSnappingTracksTotalDisplacement() throws {
        canvas.snap = true
        doc.page.marks = [Mark(tool: .rect, a: patch.origin, b: patch.endPoint, style: 2)]
        try mouse(.leftMouseDown, 50, 44, .option)
        for x in stride(from: 52, through: 80, by: 2) {
            try mouse(.leftMouseDragged, CGFloat(x), 44, .option)
        }
        XCTAssertEqual(doc.page.marks.map(\.rect), [patch])
        try mouse(.leftMouseUp, 80, 44, .option)
        XCTAssertEqual(doc.page.marks.map(\.rect), [patch, patch.offsetBy(dx: 30, dy: 0)])
        XCTAssertEqual(doc.revision, 1)
    }

    func testOptionDragSkipsUnhitLineAndUndoesDuplicateAndExpansionTogether() throws {
        let rect = Mark(tool: .rect, a: CGPoint(x: 40, y: 30), b: CGPoint(x: 100, y: 90), style: 2)
        let line = Mark(tool: .line, a: rect.a, b: rect.b)
        doc.page.marks = [rect, line]
        // The press is in both bounding boxes, well away from the diagonal stroke.
        try mouse(.leftMouseDown, 55, 75, .option)
        try mouse(.leftMouseDragged, 42, 85, .option)
        try mouse(.leftMouseDragged, 5, 105, .option)
        XCTAssertEqual(doc.revision, 0)
        try mouse(.leftMouseUp, 5, 105, .option)
        XCTAssertEqual(doc.page.marks.map(\.tool), [.rect, .line, .rect])
        XCTAssertEqual(doc.page.marks.first?.rect, rect.rect)
        XCTAssertEqual(canvas.selection?.rect, CGRect(x: -10, y: 60, width: 60, height: 60))
        XCTAssertLessThanOrEqual(doc.page.crop.minX, -10)
        XCTAssertEqual(doc.revision, 1)
        doc.undo()
        XCTAssertEqual(doc.page.marks.map(\.tool), [.rect, .line])
        XCTAssertEqual(doc.page.crop, doc.base.pixels)
    }

    func testEscapeRollsBackMoveAndDuplicateBeforeRelease() throws {
        let mark = Mark(tool: .rect, a: patch.origin, b: patch.endPoint, color: 0xff0000, style: 2)
        doc.page.marks = [mark]
        for flags: NSEvent.ModifierFlags in [[], .option] {
            try mouse(.leftMouseDown, 55, 40, flags)
            try mouse(.leftMouseDragged, 115, 70, flags)
            let moved = canvas.screen(CGPoint(x: 115, y: 70))
            XCTAssertEqual(try preview().color(at: moved).greenComponent, 0)
            XCTAssertEqual(doc.page.marks.map(\.rect), [patch])
            try key("\u{1b}", 53)
            try mouse(.leftMouseUp, 115, 70)
            XCTAssertEqual(try preview().color(at: moved).greenComponent, 1)
            XCTAssertEqual(doc.page.marks.map(\.rect), [patch])
            XCTAssertNil(canvas.selection)
            XCTAssertEqual(doc.revision, 0)
        }
    }

    func testStaleReleaseCannotOverwriteNewerDocumentRevision() throws {
        doc.page.marks = [Mark(tool: .rect, a: patch.origin, b: patch.endPoint, style: 2)]
        try mouse(.leftMouseDown, 55, 40)
        try mouse(.leftMouseDragged, 115, 70)
        doc.rotate(clockwise: true)
        try mouse(.leftMouseUp, 115, 70)
        XCTAssertEqual(doc.page.marks.first?.rect, CGRect(x: 144, y: 32, width: 32, height: 48))
        XCTAssertEqual(doc.revision, 1)
        doc.undo()
        XCTAssertEqual(doc.page.marks.first?.rect, patch)
    }

    func testMoveSnapsNearCropCenterAndControlRestoresExactDragPosition() throws {
        canvas.snap = true
        doc.page.marks = [Mark(tool: .rect, a: patch.origin, b: patch.endPoint, style: 2)]
        try drag(52, 34, to: 177, 112)
        XCTAssertEqual(canvas.selection?.a, CGPoint(x: 160, y: 100))
        doc.undo()
        try drag(52, 34, to: 177, 112, .control)
        XCTAssertEqual(canvas.selection?.rect, CGRect(x: 157, y: 102, width: 48, height: 32))
        XCTAssertEqual(doc.revision, 3)
    }

    func testClickRaisesLowerDrawingOnlyOnce() throws {
        let rect = Mark(tool: .rect, a: patch.origin, b: patch.endPoint, style: 2)
        let oval = Mark(tool: .oval, a: CGPoint(x: 60, y: 20), b: CGPoint(x: 110, y: 70))
        doc.page.marks = [rect, oval]
        try click(43, 35)
        XCTAssertEqual(doc.page.marks.map(\.tool), [.oval, .rect])
        XCTAssertEqual(canvas.selected, 1)
        try click(43, 35)
        XCTAssertEqual(doc.revision, 1)
        doc.undo()
        XCTAssertEqual(doc.page.marks.map(\.tool), [.rect, .oval])
    }

    func testCounterUsesTypedValueAndWrapsAfterNinetyNine() throws {
        try key("c", 8)
        try click(90, 80)
        try key("4", 21)
        try key("2", 19)
        try click(150, 80)
        XCTAssertEqual(doc.page.marks.map(\.text), ["42", "43"])
        try key("9", 25)
        try key("9", 25)
        try click(210, 80)
        try click(270, 80)
        XCTAssertEqual(doc.page.marks.map(\.text), ["42", "99", "0", "1"])
    }

    func testCounterContinuesFromLastNumberAndDeleteRemovesOnlySelection() throws {
        doc.page.marks = [
            Mark(tool: .counter, a: patch.origin, b: patch.endPoint, text: "7"),
            Mark(tool: .counter, a: CGPoint(x: 100, y: 30), b: CGPoint(x: 140, y: 70), text: "A"),
        ]
        try key("c", 8)
        try click(180, 80)
        try click(250, 120)
        XCTAssertEqual(doc.page.marks.map(\.text), ["7", "A", "8", "9"])
        XCTAssertEqual(canvas.selection?.rect.middle, CGPoint(x: 250, y: 120))
        try key("\u{7f}", 51)
        XCTAssertNil(canvas.selection)
        XCTAssertEqual(doc.page.marks.map(\.text), ["7", "A", "8"])
        doc.undo()
        XCTAssertEqual(doc.page.marks.last?.text, "9")
    }

    func testMarqueeClampsToCropResizesFromEitherCornerAndMovesWithoutEditing() throws {
        doc.page.crop = CGRect(x: 20, y: 10, width: 260, height: 160)
        canvas.fit()
        try drag(180, 120, to: 5, -5)
        XCTAssertEqual(canvas.area, CGRect(x: 20, y: 10, width: 160, height: 110))
        try drag(20, 10, to: 60, 40)
        XCTAssertEqual(canvas.area, CGRect(x: 60, y: 40, width: 120, height: 80))
        try drag(180, 120, to: 160, 100)
        XCTAssertEqual(canvas.area, CGRect(x: 60, y: 40, width: 100, height: 60))
        try drag(100, 70, to: 290, 180)
        XCTAssertEqual(canvas.area, CGRect(x: 180, y: 110, width: 100, height: 60))
        let view = try preview()
        let inside = CGPoint(x: 210, y: 130), outside = CGPoint(x: 110, y: 70)
        XCTAssertEqual(view.color(at: canvas.screen(inside)).redComponent, 1)
        XCTAssertEqual(view.color(at: canvas.screen(outside)).redComponent, 0.64, accuracy: 0.01)
        let rendered = PixelMap(try XCTUnwrap(doc.rendered()))
        let pixel = outside.shifted(-doc.page.crop.minX, -doc.page.crop.minY)
        XCTAssertEqual(rendered.color(at: pixel).redComponent, 1)
        try key("\u{1b}", 53)
        XCTAssertNil(canvas.area)
        try drag(75, 80, to: 75, 95)
        XCTAssertNil(canvas.area)
        XCTAssertEqual(doc.revision, 0)
    }

    func testMarqueeKeyboardMovementResizeAndCornerZoom() throws {
        try drag(10, 20, to: 90, 70)
        try key("\u{f702}", 123, .shift)
        try key("\u{f702}", 123)  // Already at the left edge.
        try key("\u{f701}", 125, [.command, .shift])
        XCTAssertEqual(canvas.area, CGRect(x: 0, y: 20, width: 80, height: 60))
        try key("[", 33)
        XCTAssertEqual(canvas.area, CGRect(x: 1, y: 21, width: 78, height: 58))
        try key("]", 30, .shift)
        let area = try XCTUnwrap(canvas.area)
        XCTAssertEqual(area, CGRect(x: 0, y: 11, width: 89, height: 78))
        try key("q", 12)
        XCTAssertEqual(canvas.zoom, 8)
        XCTAssertEqual(canvas.screen(area.origin), canvas.bounds.middle)
        try key("w", 13)
        XCTAssertEqual(canvas.screen(area.endPoint), canvas.bounds.middle)
        XCTAssertEqual(doc.revision, 0)
    }

    func testOptionDragTrimsMarginsAndCommandClickClipsConnectedRegionToCrop() throws {
        try drag(14, 12, to: 110, 74, .option)
        XCTAssertEqual(canvas.area, patch)
        try key("\u{1b}", 53)
        doc.page.crop = CGRect(x: 44, y: 16, width: 210, height: 130)
        canvas.fit()
        try click(60, 32, .command)
        XCTAssertEqual(canvas.area, CGRect(x: 44, y: 24, width: 36, height: 32))
        XCTAssertTrue(doc.page.marks.isEmpty)
        XCTAssertEqual(doc.revision, 0)
    }

    func testSingleEdgeFitLeavesOtherSidesAloneAndEscapeRestoresPriorMarquee() throws {
        try drag(10, 10, to: 110, 80)
        try click(10, 45)
        let fitted = CGRect(x: 32, y: 10, width: 78, height: 70)
        XCTAssertEqual(canvas.area, fitted)
        try mouse(.leftMouseDown, 70, 80)
        try mouse(.leftMouseDragged, 100, 120)
        XCTAssertEqual(canvas.area, CGRect(x: 32, y: 10, width: 78, height: 110))
        try key("\u{1b}", 53)
        try mouse(.leftMouseDragged, 70, 125)
        try mouse(.leftMouseUp, 70, 125)
        XCTAssertEqual(canvas.area, fitted)
        XCTAssertEqual(doc.revision, 0)
    }

    func testReturnCropsToMarqueeAndPreservesTheOriginalForUndo() throws {
        let original = doc.base
        try drag(30, 20, to: 90, 60)
        XCTAssertEqual(editor.sizeButton.title, "60×40px")
        try key("\r", 36)
        XCTAssertNil(canvas.area)
        XCTAssertEqual(doc.page.crop, CGRect(x: 30, y: 20, width: 60, height: 40))
        XCTAssertTrue(doc.base === original)
        let image = try XCTUnwrap(doc.rendered())
        XCTAssertEqual(image.width, 60)
        XCTAssertEqual(image.height, 40)
        let pixels = PixelMap(image)
        XCTAssertEqual(pixels.color(at: .zero).redComponent, 1)
        XCTAssertEqual(pixels.color(at: CGPoint(x: 2, y: 4)).redComponent, 0)
        XCTAssertEqual(doc.revision, 1)
        doc.undo()
        XCTAssertTrue(doc.rendered() === original)
    }

    func testZoomedColorSelectionCopiesOnlyThePixelsUnderThePointer() throws {
        doc.rotate(clockwise: true)
        canvas.addMark(Mark(tool: .arrow, a: CGPoint(x: 8, y: 120), b: CGPoint(x: 120, y: 240)))
        canvas.choose(.select)
        canvas.fit()
        canvas.scale(8 / canvas.zoom)
        var copied: CGImage?
        editor.output = { _, image, _, _, _ in copied = image }
        let black = CGRect(x: 144, y: 32, width: 32, height: 48)
        for point in [CGPoint(x: 175.75, y: 48), CGPoint(x: 156, y: 79.75), CGPoint(x: 144, y: 32)] {
            canvas.clear()
            canvas.center(point)
            try mouse(.mouseMoved, point.x, point.y)
            XCTAssertEqual(canvas.map().color(at: canvas.hover).redComponent, 0)
            try click(point.x, point.y, .command)
            XCTAssertEqual(canvas.area, black)
            editor.run("copy")
            XCTAssertEqual(copied?.pixels.size, black.size)
        }
        for point in [CGPoint(x: 176, y: 48), CGPoint(x: 143.75, y: 48), CGPoint(x: 199.75, y: 319.75)] {
            canvas.clear()
            canvas.center(point)
            try click(point.x, point.y, .command)
            XCTAssertEqual(canvas.area, doc.base.pixels)
        }
    }

    func testColorSelectionTracksCurrentBaseThroughRotationAndUndo() throws {
        try click(48, 40, .command)
        XCTAssertEqual(canvas.area, patch)
        canvas.clear()
        doc.rotate(clockwise: true)
        canvas.fit()
        try click(160, 48, .command)
        XCTAssertEqual(canvas.area, CGRect(x: 144, y: 32, width: 32, height: 48))
        canvas.clear()
        doc.undo()
        canvas.fit()
        try click(48, 40, .command)
        XCTAssertEqual(canvas.area, patch)
    }

    func testRulerFollowsPointerAndCommitsOnlyTheClickedMeasurementInPoints() throws {
        doc.page.scale = 2
        canvas.fit()
        try key("1", 18)
        try mouse(.mouseMoved, 48, 40)
        XCTAssertEqual(canvas.hint?.a, CGPoint(x: 32, y: 40))
        XCTAssertEqual(canvas.hint?.b, CGPoint(x: 80, y: 40))
        XCTAssertEqual(canvas.hint?.text, "48 px")
        try key("1", 18, up: true)
        XCTAssertNil(canvas.hint)
        XCTAssertTrue(doc.page.marks.isEmpty)
        try key("p", 35)
        XCTAssertEqual(canvas.dimensions(patch), "24 × 16 pt")
        try key("2", 19)
        try mouse(.mouseMoved, 60, 36)
        XCTAssertEqual(canvas.hint?.text, "16 pt")
        try click(60, 36)
        try key("2", 19, up: true)
        XCTAssertNil(canvas.hint)
        let ruler = try XCTUnwrap(doc.page.marks.first)
        XCTAssertEqual(ruler.tool, .ruler)
        XCTAssertEqual(ruler.a, CGPoint(x: 60, y: 24))
        XCTAssertEqual(ruler.b, CGPoint(x: 60, y: 56))
        XCTAssertEqual(ruler.text, "16 pt")
        XCTAssertEqual(doc.revision, 1)
    }

    func testNewHintOwnsPlacementWhenMeasurementAndGuideKeysOverlap() throws {
        try mouse(.mouseMoved, 48, 40)
        try key("\u{f703}", 124)
        try key("s", 1, .option)
        try key("\u{f703}", 124, up: true)
        XCTAssertNil(canvas.measuring)
        XCTAssertEqual(canvas.hint?.tool, .guide)
        try click(48, 40, .option)
        try key("s", 1, .option, up: true)
        XCTAssertEqual(doc.page.marks.last?.tool, .guide)
        XCTAssertEqual(doc.page.marks.last?.rect.height, 200)
        canvas.choose(.select)
        try key("d", 2, .option)
        try key("2", 19)
        try key("d", 2, .option, up: true)
        XCTAssertEqual(canvas.hint?.tool, .ruler)
        XCTAssertNil(canvas.guideVertical)
        try key("2", 19, up: true)
        XCTAssertNil(canvas.hint)
    }

    func testExtremeOverlayFitsAtLeastOnePixelAndSurvivesRedo() throws {
        for size in [CGSize(width: 1, height: 961), CGSize(width: 2048, height: 1)] {
            let input = try XCTUnwrap(
                Raster.render(size: size) { ctx in
                    ctx.setFillColor(NSColor.green.cgColor)
                    ctx.fill(CGRect(origin: .zero, size: size))
                })
            canvas.overlay(input)
            let rect = try XCTUnwrap(canvas.selection?.rect)
            XCTAssertTrue(doc.page.crop.contains(rect))
            XCTAssertEqual(min(rect.width, rect.height), 1)
            XCTAssertNotNil(doc.comparisonOverlay())
            editor.run("undo")
            XCTAssertNil(doc.comparisonOverlay())
            editor.run("redo")
            XCTAssertNotNil(doc.comparisonOverlay())
            editor.run("undo")
        }
    }

    func testKeypadRulerEndsOnlyWhenTheMatchingPhysicalKeyIsReleased() throws {
        try mouse(.mouseMoved, 48, 40)
        try key("1", 83, .numericPad)
        XCTAssertEqual(canvas.hint?.text, "48 px")
        try key("1", 18, up: true)  // Same digit on the number row.
        XCTAssertEqual(canvas.hint?.text, "48 px")
        try key("1", 83, .numericPad, up: true)
        XCTAssertNil(canvas.measuring)
        XCTAssertNil(canvas.hint)

        try key("2", 84, .numericPad)
        XCTAssertEqual(canvas.hint?.text, "32 px")
        try key("2", 84, .numericPad, up: true)
        XCTAssertNil(canvas.measuring)
        XCTAssertNil(canvas.hint)
        try mouse(.mouseMoved, 60, 36)
        XCTAssertNil(canvas.hint)
        XCTAssertTrue(doc.page.marks.isEmpty)
    }

    func testGuidePreviewUsesCropEdgesAndClearsOutsideTheImageOrOnKeyUp() throws {
        doc.page.crop = CGRect(x: 20, y: 10, width: 260, height: 160)
        canvas.fit()
        try key("s", 1, .option)
        try mouse(.mouseMoved, 64, 85, .option)
        XCTAssertEqual(canvas.hint?.tool, .guide)
        XCTAssertEqual(canvas.hint?.a, CGPoint(x: 64, y: 10))
        XCTAssertEqual(canvas.hint?.b, CGPoint(x: 64, y: 170))
        try mouse(.mouseMoved, -1, 85, .option)
        XCTAssertNil(canvas.hint)
        try key("s", 1, .option, up: true)
        try key("d", 2, .option)
        try mouse(.mouseMoved, 64, 85, .option)
        XCTAssertEqual(canvas.hint?.a, CGPoint(x: 20, y: 85))
        XCTAssertEqual(canvas.hint?.b, CGPoint(x: 280, y: 85))
        try key("d", 2, .option, up: true)
        try mouse(.mouseMoved, 80, 85)
        XCTAssertNil(canvas.hint)
        XCTAssertEqual(doc.revision, 0)
    }

    func testRetinaFitPointerZoomAndSpacePanPreserveImageCoordinates() throws {
        doc.page.scale = 2
        canvas.fit()
        XCTAssertEqual(canvas.zoom, 0.5)
        let anchor = CGPoint(x: 80, y: 60)
        let point = CGPoint(x: 160, y: 120)
        XCTAssertEqual(canvas.screen(anchor), point)
        try key("z", 6)
        try click(80, 60)
        XCTAssertEqual(canvas.zoom, 1)
        XCTAssertEqual(canvas.screen(anchor), point)
        try click(80, 60, .option)
        try key("z", 6, up: true)
        XCTAssertEqual(canvas.zoom, 0.5)
        XCTAssertEqual(canvas.screen(anchor), point)

        try key(" ", 49)
        let end = CGPoint(x: 190, y: 102)
        try mouse(.leftMouseDown, at: point)
        try mouse(.leftMouseDragged, at: end)
        try mouse(.leftMouseUp, at: end)
        try key(" ", 49, up: true)
        XCTAssertEqual(canvas.image(end), anchor)
        XCTAssertNil(canvas.area)
        try drag(80, 60, to: 120, 100)
        XCTAssertEqual(canvas.area, CGRect(x: 80, y: 60, width: 40, height: 40))
        XCTAssertEqual(doc.revision, 0)
    }

    func testEscapeDuringZoomDragRestoresViewportAndLeavesMarqueeIntact() throws {
        try drag(40, 50, to: 180, 120)
        let area = try XCTUnwrap(canvas.area)
        let offset = canvas.offset, zoom = canvas.zoom
        let start = canvas.screen(area.origin), end = start.shifted(160, 0)
        try key("z", 6)
        try mouse(.leftMouseDown, at: start)
        try mouse(.leftMouseDragged, at: end)
        XCTAssertGreaterThan(canvas.zoom, zoom)
        XCTAssertEqual(canvas.screen(area.origin), start)
        try key("\u{1b}", 53)
        try mouse(.leftMouseUp, at: end)
        try key("z", 6, up: true)
        XCTAssertEqual(canvas.zoom, zoom)
        XCTAssertEqual(canvas.offset, offset)
        XCTAssertEqual(canvas.area, area)
        XCTAssertEqual(doc.revision, 0)
    }

    func testChangingToolsDuringDragRejectsTheOldMouseUpAndPreservesRedo() throws {
        try key("r", 15)
        try drag(22, 48, to: 92, 122)
        editor.run("undo")
        try key("d", 2)
        try mouse(.leftMouseDown, 150, 40)
        try mouse(.leftMouseDragged, 168, 56)
        editor.run("tool.arrow")
        try mouse(.leftMouseDragged, 175, 59)
        try mouse(.leftMouseUp, 188, 61)
        XCTAssertNil(canvas.draft)
        XCTAssertTrue(doc.page.marks.isEmpty)
        XCTAssertEqual(canvas.tool, .arrow)
        editor.run("redo")
        XCTAssertEqual(doc.page.marks.map(\.tool), [.rect])
        try key("a", 0)
        try drag(125, 100, to: 210, 120)
        XCTAssertEqual(doc.page.marks.map(\.tool), [.rect, .arrow])
        editor.run("undo")
        XCTAssertEqual(doc.page.marks.map(\.tool), [.rect])
    }

    func testDocumentSwitchDuringMoveCannotMutateEitherCapture() throws {
        try key("r", 15)
        try drag(50, 40, to: 125, 98)
        try key("v", 9)
        let first = doc
        let before = first.page.marks[0].rect
        try mouse(.leftMouseDown, 76, 65)
        try mouse(.leftMouseDragged, 155, 88)
        editor.doc = Document(first.base)
        canvas.choose(.select)
        try mouse(.leftMouseUp, 197, 90)
        XCTAssertEqual(first.page.marks[0].rect, before)
        XCTAssertEqual(first.revision, 1)
        XCTAssertTrue(doc.page.marks.isEmpty)
        XCTAssertEqual(doc.revision, 0)
        XCTAssertNil(canvas.selected)
    }

    func testMoveMarqueeIntoOverlayThenChangeRedactionModeAndUndo() throws {
        canvas.area = CGRect(x: 160, y: 44, width: 100, height: 80)
        canvas.overlay(doc.base)
        canvas.choose(.select)
        try drag(40, 60, to: 100, 100)
        try drag(70, 80, to: 195, 80)
        let moved = CGRect(x: 165, y: 60, width: 60, height: 40)
        XCTAssertEqual(canvas.area, moved)
        var warnings = [String]()
        editor.warning = { warnings.append($0) }
        editor.run("blur")
        editor.run("eraseText")
        XCTAssertEqual(warnings.count, 2)
        XCTAssertEqual(canvas.area, moved)
        XCTAssertEqual(doc.page.marks.map(\.tool), [.overlay])
        XCTAssertEqual(doc.revision, 1)
        editor.run("undo")
        XCTAssertTrue(doc.page.marks.isEmpty)
        XCTAssertNil(canvas.area)
        editor.run("redo")
        XCTAssertEqual(doc.page.marks.map(\.tool), [.overlay])
    }

    func testBlankSelectionAfterCropCannotRevealOldPixelsThroughColorSampling() throws {
        let hidden = patch.middle
        XCTAssertEqual(canvas.map().color(at: hidden).redComponent, 0)
        let visible = CGRect(x: 105, y: 0, width: 190, height: 145)
        canvas.area = visible
        editor.run("crop")
        canvas.addMark(Mark(tool: .line, a: .zero, b: CGPoint(x: 125, y: 130)))
        XCTAssertEqual(canvas.map().color(at: hidden).alphaComponent, 0)
        editor.run("undo")
        editor.run("undo")
        XCTAssertEqual(canvas.map().color(at: hidden).alphaComponent, 1)
        editor.run("redo")
        editor.run("redo")
        XCTAssertEqual(canvas.map().color(at: hidden).alphaComponent, 0)
    }
}
