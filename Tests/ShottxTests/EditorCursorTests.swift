import AppKit
import XCTest

@testable import Shottx

@MainActor
final class EditorCursorTests: XCTestCase {
    func testToolCursorYieldsToRibbonAndFloatingControls() async throws {
        _ = NSApplication.shared
        let image = try XCTUnwrap(Raster.render(size: CGSize(width: 540, height: 300)) { _ in })
        let editor = Editor(doc: Document(image))
        let window = editor.window
        let canvas = editor.canvas
        let original = NSCursor.current
        defer {
            original.set()
            window.close()
        }
        func move(to point: CGPoint) throws {
            let e = try XCTUnwrap(
                NSEvent.mouseEvent(
                    with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
            canvas.mouseMoved(with: e)
        }
        for width in [CGFloat(734), 1150] {
            window.setContentSize(CGSize(width: width, height: 490))
            editor.layout()
            for tool in [Tool.rect, .text] {
                canvas.choose(tool)
                let middle = canvas.convert(canvas.bounds.middle, to: nil)
                try move(to: middle)
                XCTAssertEqual(NSCursor.current, tool == .text ? .iBeam : .crosshair)
                let top = editor.top
                let button = try XCTUnwrap(editor.quick.first)
                for point in [
                    button.convert(button.bounds.middle, to: nil),
                    top.convert(CGPoint(x: 85, y: 25), to: nil),
                    editor.weight.convert(editor.weight.bounds.middle, to: nil),
                ] {
                    try move(to: point)
                    XCTAssertEqual(NSCursor.current, .arrow)
                    try move(to: middle)
                    XCTAssertEqual(NSCursor.current, tool == .text ? .iBeam : .crosshair)
                }
                try move(to: editor.drag.convert(editor.drag.bounds.middle, to: nil))
                XCTAssertEqual(NSCursor.current, .openHand)
                try move(to: middle)
                let exit = try XCTUnwrap(
                    NSEvent.enterExitEvent(
                        with: .mouseExited, location: top.convert(top.bounds.middle, to: nil), modifierFlags: [],
                        timestamp: 0, windowNumber: window.windowNumber, context: nil,
                        eventNumber: 0, trackingNumber: 0, userData: nil))
                canvas.mouseExited(with: exit)
                XCTAssertEqual(NSCursor.current, .arrow)
            }
        }
    }
}
