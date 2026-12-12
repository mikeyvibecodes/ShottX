import AppKit
import XCTest

@testable import Shottx

final class WindowChromeTests: XCTestCase {
    @MainActor
    func testWindowButtonsStayCenteredAndHittableAcrossLevelChanges() async throws {
        _ = NSApplication.shared
        let image = try XCTUnwrap(Raster.render(size: CGSize(width: 80, height: 40)) { _ in })
        let editor = Editor(doc: Document(image))
        let window = editor.window
        defer { window.close() }

        for width in [CGFloat(734), 1150] {
            window.setContentSize(NSSize(width: width, height: 490))
            editor.layout()
            for level in [NSWindow.Level.normal, .floating, .normal] {
                window.level = level
                let frame = try XCTUnwrap(window.contentView?.superview)
                frame.layoutSubtreeIfNeeded()
                let header = frame.convert(editor.top.bounds, from: editor.top)
                XCTAssertEqual(header.width, width, accuracy: 0.5)

                for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                    let context = "\(type) at \(width) pt, level \(level.rawValue)"
                    let button = try XCTUnwrap(window.standardWindowButton(type), context)
                    let center = frame.convert(button.bounds.middle, from: button)
                    XCTAssertEqual(center.y, header.midY, accuracy: 0.5, context)
                    XCTAssertTrue(frame.hitTest(center) === button, context)
                }
            }
        }
    }

    @MainActor
    func testMoveControlsDuringInlineTypingAndResizeWithoutLosingDraft() async throws {
        _ = NSApplication.shared
        let image = try XCTUnwrap(Raster.render(size: CGSize(width: 680, height: 380)) { _ in })
        let editor = Editor(doc: Document(image))
        defer { editor.window.close() }
        editor.canvas.choose(.text)
        editor.text(at: CGPoint(x: 60, y: 40))
        let field = try XCTUnwrap(editor.window.firstResponder as? NSTextView)
        field.insertText("Keep typing", replacementRange: field.selectedRange())
        let footer = editor.footer
        let move = try XCTUnwrap(footer.subviews.first { $0.identifier?.rawValue == "moveInspector" } as? NSButton)
        XCTAssertNotNil(move.action)
        for width in [CGFloat(734), 1150, 862] {
            editor.window.setContentSize(NSSize(width: width, height: 475))
            editor.layout()
            let before = footer.frame
            move.performClick(nil)
            XCTAssertFalse(footer.frame.intersects(before))
            XCTAssertTrue(editor.canvas.frame.contains(footer.frame))
            XCTAssertTrue(editor.window.firstResponder === field)
            XCTAssertEqual(field.string, "Keep typing")
            XCTAssertTrue(editor.doc.page.marks.isEmpty)
            editor.beginStrokeTracking(editor.weight)
            let tracking = footer.frame
            move.performClick(nil)
            XCTAssertEqual(footer.frame, tracking)
            editor.endStrokeTracking(editor.weight)
            move.performClick(nil)
            XCTAssertEqual(footer.frame, before)
        }
        InlineText.commit(in: editor)
        XCTAssertEqual(editor.doc.page.marks.first?.text, "Keep typing")
    }

    @MainActor
    func testLateAppKitFlushAfterClosingEditor() throws {
        _ = NSApplication.shared
        let image = try XCTUnwrap(Raster.render(size: CGSize(width: 60, height: 20)) { _ in })
        let canvas = autoreleasepool { () -> Canvas in
            let editor = Editor(doc: Document(image))
            let canvas = editor.canvas
            editor.window.close()
            return canvas
        }
        XCTAssertNil(canvas.editor)
        canvas.setFrameSize(CGSize(width: 160, height: 100))
        canvas.resetCursorRects()
        let bitmap = try XCTUnwrap(canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds))
        canvas.cacheDisplay(in: canvas.bounds, to: bitmap)
    }
}
