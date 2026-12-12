import AppKit
import XCTest

@testable import Shottx

@MainActor
final class MarkHandleTests: XCTestCase {
    private var editor: Editor!
    private var canvas: Canvas { editor.canvas }
    private var doc: Document { editor.doc }
    private let box = CGRect(x: 60, y: 60, width: 80, height: 40)

    override func setUp() async throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 240)
        let image = try XCTUnwrap(
            Raster.render(size: bounds.size) { context in
                context.setFillColor(CGColor(gray: 0, alpha: 1))
                context.fill(bounds)
            })
        editor = Editor(doc: Document(image))
        canvas.frame = CGRect(x: 0, y: 0, width: 400, height: 320)
        canvas.snap = false
        canvas.fit()
    }

    override func tearDown() async throws {
        guard let editor else { return }
        editor.contrastJob?.cancel()
        editor.window.delegate = nil
        editor.window.close()
        self.editor = nil
    }

    private func select(_ mark: Mark) {
        canvas.choose(.select)
        doc.page.marks = [mark]
        canvas.selected = 0
    }

    // Send image-space samples directly to the flipped view, without posting events.
    private func mouse(
        _ type: NSEvent.EventType, _ point: CGPoint, _ flags: NSEvent.ModifierFlags = []
    ) throws {
        let event = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: type, location: canvas.convert(canvas.screen(point), to: nil), modifierFlags: flags,
                timestamp: 0, windowNumber: editor.window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        switch type {
        case .leftMouseDown: canvas.mouseDown(with: event)
        case .leftMouseDragged: canvas.mouseDragged(with: event)
        case .leftMouseUp: canvas.mouseUp(with: event)
        default: XCTFail("Unexpected mouse event \(type)")
        }
    }

    private func drag(_ from: CGPoint, to end: CGPoint, _ flags: NSEvent.ModifierFlags = []) throws {
        try mouse(.leftMouseDown, from, flags)
        try mouse(.leftMouseDragged, end, flags)
        try mouse(.leftMouseUp, end, flags)
    }

    private func key(_ characters: String, _ code: UInt16, up: Bool = false) throws {
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: up ? .keyUp : .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: editor.window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        if up { canvas.keyUp(with: event) } else { canvas.keyDown(with: event) }
    }

    private func preview() throws -> PixelMap {
        PixelMap(try XCTUnwrap(Raster.render(size: canvas.bounds.size) { _ in canvas.draw(canvas.bounds) }))
    }

    func testEightWhiteGripsResizeOnlyTheirSidesAndNeverExport() throws {
        select(Mark(tool: .rect, a: box.origin, b: box.endPoint, color: 0xff0000, style: 2))
        let cases: [(CGPoint, CGRect)] = [
            (box.origin, CGRect(x: 72, y: 68, width: 68, height: 32)),
            (CGPoint(x: 100, y: 60), CGRect(x: 60, y: 68, width: 80, height: 32)),
            (CGPoint(x: 140, y: 60), CGRect(x: 60, y: 68, width: 92, height: 32)),
            (CGPoint(x: 60, y: 80), CGRect(x: 72, y: 60, width: 68, height: 40)),
            (CGPoint(x: 140, y: 80), CGRect(x: 60, y: 60, width: 92, height: 40)),
            (CGPoint(x: 60, y: 100), CGRect(x: 72, y: 60, width: 68, height: 48)),
            (CGPoint(x: 100, y: 100), CGRect(x: 60, y: 60, width: 80, height: 48)),
            (box.endPoint, CGRect(x: 60, y: 60, width: 92, height: 48)),
        ]
        let view = try preview()
        let rendered = PixelMap(try XCTUnwrap(doc.rendered()))
        for (grip, expected) in cases {
            let pixel = view.color(at: canvas.screen(grip))
            XCTAssertEqual(PixelMap.format(pixel, as: "HEX"), "#FFFFFF")
            XCTAssertEqual(rendered.color(at: grip).greenComponent, 0)
            let revision = doc.revision
            let end = grip.shifted(12, 8)
            try mouse(.leftMouseDown, grip)
            try mouse(.leftMouseDragged, end)
            XCTAssertEqual(canvas.selection?.rect, box)
            XCTAssertEqual(doc.revision, revision)
            try mouse(.leftMouseUp, end)
            XCTAssertEqual(canvas.selection?.rect, expected, "Grip at \(grip)")
            XCTAssertEqual(doc.revision, revision + 1)
            doc.undo()
            XCTAssertEqual(canvas.selection?.rect, box)
        }
    }

    func testZoomedOutGripsUseViewPointsAndKeepTheMouseDownOffsetWhileDrawing() throws {
        canvas.scale(0.5)
        for tool in [Tool.oval, .highlight, .spotlight] {
            select(Mark(tool: tool, a: box.endPoint, b: box.origin))
            canvas.tool = tool
            // Six view points outside the right grip. Only the horizontal delta counts.
            try drag(CGPoint(x: 152, y: 80), to: CGPoint(x: 172, y: 124))
            XCTAssertEqual(doc.page.marks.count, 1)
            XCTAssertEqual(canvas.selection?.a, CGPoint(x: 160, y: 100))
            XCTAssertEqual(canvas.selection?.b, box.origin)
            XCTAssertEqual(canvas.tool, tool)
            XCTAssertNil(canvas.draft)
            doc.undo()
        }
    }

    func testShiftKeepsOverlayAspectFromCornerAndSideAndPreservesAssetAndMask() throws {
        let asset = doc.add(doc.base)
        let mask = CGRect(x: 40, y: 30, width: 160, height: 100)
        select(Mark(mask: mask, tool: .overlay, a: box.endPoint, b: box.origin, asset: asset, turns: 1))
        try drag(CGPoint(x: 140, y: 60), to: CGPoint(x: 180, y: 55), .shift)
        XCTAssertEqual(canvas.selection?.rect, CGRect(x: 60, y: 40, width: 120, height: 60))
        XCTAssertEqual(canvas.selection?.asset, asset)
        XCTAssertEqual(canvas.selection?.mask, mask)
        XCTAssertEqual(canvas.selection?.turns, 1)
        doc.undo()
        try drag(CGPoint(x: 100, y: 60), to: CGPoint(x: 132, y: 40), .shift)
        XCTAssertEqual(canvas.selection?.rect, CGRect(x: 40, y: 40, width: 120, height: 60))
        doc.undo()
        XCTAssertEqual(canvas.selection?.rect, box)
        doc.undo(true)
        XCTAssertEqual(canvas.selection?.rect, CGRect(x: 40, y: 40, width: 120, height: 60))
    }

    func testShiftCornerCanShrinkAlongEitherAxisAndIgnoresSelfWhenSnapping() throws {
        select(Mark(tool: .rect, a: box.origin, b: box.endPoint))
        canvas.snap = true
        for end in [box.endPoint.shifted(-4, 0), box.endPoint.shifted(0, -2)] {
            try drag(box.endPoint, to: end, .shift)
            XCTAssertEqual(canvas.selection?.rect, CGRect(x: 60, y: 60, width: 76, height: 38))
            doc.undo()
        }
    }

    func testResizeBeyondCropKeepsMasksAndUndoesExpansionWithTheMark() throws {
        select(Mark(tool: .rect, a: box.origin, b: box.endPoint, style: 2))
        let crop = CGRect(x: 40, y: 40, width: 120, height: 80)
        doc.crop(to: crop)
        try drag(CGPoint(x: 60, y: 80), to: CGPoint(x: 20, y: 80))
        XCTAssertEqual(canvas.selection?.rect, CGRect(x: 20, y: 60, width: 120, height: 40))
        XCTAssertLessThanOrEqual(canvas.crop.minX, 20)
        XCTAssertEqual(doc.page.baseMask, crop)
        XCTAssertEqual(canvas.selection?.mask, crop)
        let pixels = PixelMap(try XCTUnwrap(doc.rendered()))
        let hidden = CGPoint(x: 30 - canvas.crop.minX, y: 80 - canvas.crop.minY)
        XCTAssertEqual(pixels.color(at: hidden).alphaComponent, 0)
        doc.undo()
        XCTAssertEqual(canvas.crop, crop)
        XCTAssertEqual(canvas.selection?.rect, box)
        XCTAssertEqual(canvas.selection?.mask, crop)
    }

    func testMagnifierSideStaysSquareWithSnappingAndControlBypassesIt() throws {
        select(Mark(tool: .magnify, a: box.origin, b: CGPoint(x: 120, y: 120)))
        canvas.snap = true
        let right = CGPoint(x: 120, y: 90), end = CGPoint(x: 158, y: 119)
        try drag(right, to: end)
        XCTAssertEqual(canvas.selection?.rect, CGRect(x: 60, y: 40, width: 100, height: 100))
        doc.undo()
        try drag(right, to: end, [.control, .shift])
        XCTAssertEqual(canvas.selection?.rect, CGRect(x: 60, y: 41, width: 98, height: 98))
    }

    func testReversedCornerCrossesAnchorThenSpaceMovesBothEndpointsAndResumesResize() throws {
        select(Mark(tool: .oval, a: box.endPoint, b: box.origin))
        try mouse(.leftMouseDown, box.origin)
        try mouse(.leftMouseDragged, CGPoint(x: 180, y: 125))
        try key(" ", 49)
        try mouse(.leftMouseDragged, CGPoint(x: 186, y: 128))
        try key(" ", 49, up: true)
        try mouse(.leftMouseUp, CGPoint(x: 198, y: 137))
        XCTAssertEqual(canvas.selection?.a, CGPoint(x: 146, y: 103))
        XCTAssertEqual(canvas.selection?.b, CGPoint(x: 198, y: 137))
        XCTAssertEqual(doc.revision, 1)
        try drag(CGPoint(x: 146, y: 120), to: CGPoint(x: 220, y: 88))
        XCTAssertEqual(canvas.selection?.a, CGPoint(x: 220, y: 103))
        XCTAssertEqual(canvas.selection?.b, CGPoint(x: 198, y: 137))
        doc.undo()
        doc.undo()
        XCTAssertEqual(canvas.selection?.rect, box)
    }

    func testOptionOnGripDuplicatesAndTranslatesWithCropExpansionInOneUndo() throws {
        select(Mark(tool: .rect, a: box.origin, b: box.endPoint))
        try drag(CGPoint(x: 60, y: 80), to: CGPoint(x: -12, y: 96), .option)
        XCTAssertEqual(doc.page.marks.map(\.rect), [box, box.offsetBy(dx: -72, dy: 16)])
        XCTAssertLessThanOrEqual(canvas.crop.minX, -12)
        XCTAssertEqual(doc.revision, 1)
        doc.undo()
        XCTAssertEqual(doc.page.marks.map(\.rect), [box])
        XCTAssertEqual(canvas.crop, doc.base.pixels)
    }

    func testGripClickJitterCollapseReturnAndEscapeNeverRaiseOrCommit() throws {
        select(Mark(tool: .rect, a: box.origin, b: box.endPoint))
        doc.page.marks.append(Mark(tool: .oval, a: box.origin, b: box.endPoint))
        let left = CGPoint(x: 60, y: 80)
        for dx: CGFloat in [0, 1, 80] {
            try drag(left, to: left.shifted(dx, 0))
        }
        try drag(left, to: left.shifted(0, 30))
        try mouse(.leftMouseDown, left)
        try mouse(.leftMouseDragged, left.shifted(-30, 0))
        try mouse(.leftMouseUp, left)
        try mouse(.leftMouseDown, left)
        let outside = left.shifted(-78, 0)
        try mouse(.leftMouseDragged, outside)
        XCTAssertEqual(try preview().color(at: canvas.screen(outside)).redComponent, 1)
        try key("\u{1b}", 53)
        try mouse(.leftMouseDragged, outside)
        try mouse(.leftMouseUp, outside)
        XCTAssertEqual(canvas.selected, 0)
        XCTAssertEqual(doc.page.marks.map(\.tool), [.rect, .oval])
        XCTAssertEqual(doc.page.marks.map(\.rect), [box, box])
        XCTAssertEqual(canvas.crop, doc.base.pixels)
        XCTAssertEqual(doc.revision, 0)
    }

    func testBordersBetweenGripsAndTinyInteriorsStillMove() throws {
        select(Mark(tool: .rect, a: box.origin, b: box.endPoint))
        try drag(CGPoint(x: 80, y: 60), to: CGPoint(x: 90, y: 66))
        XCTAssertEqual(canvas.selection?.rect, box.offsetBy(dx: 10, dy: 6))
        let small = CGRect(x: 80, y: 80, width: 10, height: 8)
        select(Mark(tool: .oval, a: small.origin, b: small.endPoint))
        try drag(small.middle, to: small.middle.shifted(7, 4))
        XCTAssertEqual(canvas.selection?.rect, small.offsetBy(dx: 7, dy: 4))
    }

    func testStrokeBoundingBoxesHaveNoSideGripsAndEndpointsStillWork() throws {
        for tool in [Tool.arrow, .line, .pen, .ruler, .guide] {
            let points = tool == .pen ? [box.origin, box.endPoint] : []
            select(Mark(tool: tool, a: box.origin, b: box.endPoint, points: points))
            let side = CGPoint(x: 100, y: 60)
            try drag(side, to: side.shifted(12, -14))
            XCTAssertNotNil(canvas.area)
            XCTAssertEqual(doc.page.marks.first?.rect, box)
            canvas.clear()
            canvas.selected = 0
            let tip = box.endPoint.shifted(12, 10)
            try drag(box.endPoint, to: tip)
            XCTAssertEqual(canvas.selection?.a, box.origin)
            XCTAssertEqual(canvas.selection?.b, tip)
            if tool == .pen { XCTAssertEqual(canvas.selection?.points.last, tip) }
            doc.undo()
        }
    }
}
