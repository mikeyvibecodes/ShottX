import AppKit
import XCTest

@testable import Shottx

final class ToolbarTests: XCTestCase {
    func testPreferencesRestoreOrderAndHandleUnknownOrDuplicateCommands() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var layout = ToolbarLayout(defaults: defaults)
        layout.order = ["tool.blur", "tool.blur", "obsolete", "tool.arrow", "save"]
        layout.hidden = ["tool.arrow", "upload"]
        layout.save(to: defaults)
        let restored = ToolbarLayout(defaults: defaults)
        XCTAssertEqual(restored, layout)
        XCTAssertEqual(
            restored.sorted(["tool.arrow", "tool.text", "tool.blur"]), ["tool.blur", "tool.arrow", "tool.text"])
        XCTAssertEqual(restored.sorted(["upload", "save"]), ["save", "upload"])
        defaults.set(Data("invalid".utf8), forKey: ToolbarLayout.key)
        XCTAssertTrue(ToolbarLayout(defaults: defaults).order.isEmpty)
    }

    @MainActor
    func testCompactToolbarKeepsReferenceOrderAndReservesMore() async throws {
        _ = NSApplication.shared
        let image = try XCTUnwrap(Raster.render(size: CGSize(width: 80, height: 40)) { _ in })
        let editor = Editor(doc: Document(image))
        defer { editor.window.close() }
        editor.toolbar.order = []
        editor.toolbar.hidden = []
        let order = [
            "tool.select", "tool.arrow", "tool.text", "tool.ruler", "tool.rect", "backdrop", "tool.pen",
            "tool.magnify", "append", "tool.blur", "tool.highlight", "tool.spotlight", "tool.counter",
            "tool.oval", "tool.line", "pasteOverlay",
        ]
        for (width, count) in [(734, 4), (862, 8), (1150, 16)] {
            editor.placeToolbar(width: CGFloat(width))
            let visible = editor.tools.filter { !$0.isHidden }.sorted { $0.frame.minX < $1.frame.minX }
            XCTAssertEqual(visible.compactMap { $0.identifier?.rawValue }, Array(order.prefix(count)))
            XCTAssertEqual(editor.quick.compactMap { $0.identifier?.rawValue }, ["copy", "save", "pin", "upload"])
            XCTAssertEqual(visible.first?.frame.midX, 304)
            XCTAssertEqual(editor.more.frame.midX, CGFloat(304 + 32 * count))
            XCTAssertLessThan(editor.more.frame.maxX, editor.sampleChip.frame.minX)
        }
    }

    @MainActor
    func testReorderingReflowsTheEditorAndKeepsMoreAccessible() async throws {
        _ = NSApplication.shared
        let image = try XCTUnwrap(Raster.render(size: CGSize(width: 50, height: 40)) { _ in })
        let editor = Editor(doc: Document(image))
        defer { editor.window.close() }
        let arrow = try XCTUnwrap(editor.tools.first { $0.identifier?.rawValue == "tool.arrow" })
        let blur = try XCTUnwrap(editor.tools.first { $0.identifier?.rawValue == "tool.blur" })
        let save = try XCTUnwrap(editor.quick.first { $0.identifier?.rawValue == "save" })
        let upload = try XCTUnwrap(editor.quick.first { $0.identifier?.rawValue == "upload" })
        editor.toolbar.order = ["tool.blur", "save"]
        editor.toolbar.hidden = ["tool.arrow", "upload"]
        editor.placeToolbar(width: 740)
        XCTAssertEqual(blur.frame.minX, 257)
        XCTAssertFalse(blur.isHidden)
        XCTAssertTrue(arrow.isHidden)
        XCTAssertEqual(save.frame.minX, 96)
        XCTAssertTrue(upload.isHidden)
        XCTAssertFalse(editor.more.isHidden)
        XCTAssertTrue(editor.contextMenu().items.contains { ($0.representedObject as? String) == "toolbar" })
        editor.toolbar.hidden = []
        editor.placeToolbar(width: 1150)
        XCTAssertFalse(arrow.isHidden)
        XCTAssertFalse(upload.isHidden)
        XCTAssertLessThan(blur.frame.maxX, arrow.frame.minX)
    }
}
