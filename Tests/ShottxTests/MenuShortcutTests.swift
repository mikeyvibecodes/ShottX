import AppKit
import XCTest

@testable import Shottx

// Model sheet focus without presenting anything or entering a modal loop.
private final class MenuWindow: NSWindow {
    var blockingSheet: NSWindow?
    var actingAsSheet = false
    override var attachedSheet: NSWindow? { blockingSheet }
    override var isSheet: Bool { actingAsSheet }
}

// Keep native selection, typing and undo, but never consult or change the general pasteboard.
private final class MenuTextView: NSTextView {
    let history = UndoManager()
    override var undoManager: UndoManager? { history }
    var received = [String]()

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(NSText.paste(_:)) { return isEditable }
        return super.validateMenuItem(item)
    }

    override func cut(_ sender: Any?) { received.append("cut") }
    override func copy(_ sender: Any?) { received.append("copy") }
    override func paste(_ sender: Any?) { received.append("paste") }
}

private final class MenuCanvas: NSView {
    override var acceptsFirstResponder: Bool { true }
    var received = [String]()
    @objc func copy(_ sender: Any?) { received.append("copy") }
    override func selectAll(_ sender: Any?) { received.append("selectAll") }
}

@MainActor
final class MenuShortcutTests: XCTestCase {
    private func window() -> MenuWindow {
        _ = NSApplication.shared
        let window = MenuWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 120), styleMask: .titled,
            backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    private func document() throws -> Document {
        let image = try XCTUnwrap(Raster.render(size: CGSize(width: 16, height: 16)) { _ in })
        return Document(image)
    }

    private func textView(in window: NSWindow, value: String = "") throws -> MenuTextView {
        let parent = try XCTUnwrap(window.contentView)
        let text = MenuTextView(frame: parent.bounds)
        text.allowsUndo = true
        text.string = value
        parent.addSubview(text)
        XCTAssertTrue(window.makeFirstResponder(text))
        return text
    }

    private func event(_ key: String, _ code: UInt16, flags: NSEvent.ModifierFlags? = nil) throws -> NSEvent {
        let shift = key.lowercased() != key || ["+", "?"].contains(key)
        return try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags ?? (shift ? [.command, .shift] : .command),
                timestamp: 0, windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key,
                isARepeat: false, keyCode: code))
    }

    func testMenuKeyboardEquivalentsDispatchToExpectedCommand() async throws {
        let window = window(), doc = try document()
        doc.crop(to: CGRect(x: 1, y: 1, width: 10, height: 10))
        var actions = [String]()
        let menus = Menus(focus: { (window, doc) }) { id in
            actions.append(id)
            if id == "undo" || id == "redo" { doc.undo(id == "redo") }
        }
        defer { withExtendedLifetime(menus) {} }
        let main = menus.makeMainMenu().main
        let bindings: [(String, UInt16, String)] = [
            (",", 43, "settings"), ("O", 31, "file"), ("V", 9, "clipboard"), ("s", 1, "save"),
            ("S", 1, "saveAs"), ("e", 14, "upload"), ("p", 35, "pin"), ("P", 35, "print"),
            ("z", 6, "undo"), ("Z", 6, "redo"), ("C", 8, "wholeCopy"), ("d", 2, "duplicate"),
            ("R", 15, "rasterize"), ("o", 31, "read"), ("1", 18, "fit"), ("0", 29, "actual"),
            ("2", 19, "zoomSelection"), ("+", 24, "zoomIn"), ("-", 27, "zoomOut"), ("?", 44, "help"),
        ]
        for (key, code, expected) in bindings {
            actions.removeAll()
            XCTAssertTrue(main.performKeyEquivalent(with: try event(key, code)), expected)
            XCTAssertEqual(actions, [expected])
        }
        XCTAssertFalse(window.isVisible)
    }

    func testTextCommandsAndNavigationStayInFirstResponder() async throws {
        let window = window(), doc = try document()
        let canvas = MenuCanvas(frame: window.contentLayoutRect)
        window.contentView = canvas
        let text = try textView(in: window, value: "one two")
        let menus = Menus(focus: { (window, doc) }) { XCTFail("Unexpected image command \($0)") }
        defer { withExtendedLifetime(menus) {} }
        let main = menus.makeMainMenu().main
        let edit = try XCTUnwrap(main.item(withTitle: "Edit")?.submenu)
        text.setSelectedRange(NSRange(location: 0, length: 0))
        edit.update()
        XCTAssertFalse(try XCTUnwrap(edit.item(withTitle: "Copy")).isEnabled)
        _ = main.performKeyEquivalent(with: try event("c", 8))
        XCTAssertTrue(text.received.isEmpty)
        XCTAssertTrue(canvas.received.isEmpty)
        XCTAssertTrue(main.performKeyEquivalent(with: try event("a", 0)))
        XCTAssertEqual(text.selectedRange(), NSRange(location: 0, length: 7))
        XCTAssertTrue(main.performKeyEquivalent(with: try event("c", 8)))
        XCTAssertTrue(main.performKeyEquivalent(with: try event("x", 7)))
        XCTAssertTrue(main.performKeyEquivalent(with: try event("v", 9)))
        XCTAssertEqual(text.received, ["copy", "cut", "paste"])

        text.setSelectedRange(NSRange(location: 7, length: 0))
        let left = try event("\u{f702}", 123, flags: [.option, .shift, .numericPad, .function])
        XCTAssertFalse(main.performKeyEquivalent(with: left))
        text.keyDown(with: left)
        XCTAssertEqual(text.selectedRange(), NSRange(location: 4, length: 3))
        XCTAssertTrue(canvas.received.isEmpty)
        XCTAssertTrue(window.makeFirstResponder(canvas))
        XCTAssertTrue(main.performKeyEquivalent(with: try event("a", 0)))
        XCTAssertTrue(main.performKeyEquivalent(with: try event("c", 8)))
        XCTAssertEqual(canvas.received, ["selectAll", "copy"])
        XCTAssertEqual(text.received, ["copy", "cut", "paste"])
        XCTAssertFalse(window.isVisible)
    }

    func testUndoTracksTextHistoryThenReturnsToDocument() async throws {
        let window = window(), doc = try document()
        doc.crop(to: CGRect(x: 1, y: 1, width: 10, height: 10))
        let text = try textView(in: window)
        let menus = Menus(focus: { (window, doc) }) { id in doc.undo(id == "redo") }
        defer { withExtendedLifetime(menus) {} }
        let main = menus.makeMainMenu().main
        let edit = try XCTUnwrap(main.item(withTitle: "Edit")?.submenu)
        let undo = try XCTUnwrap(edit.item(withTitle: "Undo"))
        let redo = try XCTUnwrap(edit.item(withTitle: "Redo"))
        edit.update()
        XCTAssertFalse(undo.isEnabled)
        XCTAssertFalse(redo.isEnabled)
        _ = main.performKeyEquivalent(with: try event("z", 6))
        XCTAssertTrue(doc.canUndo)

        text.insertText("caption", replacementRange: text.selectedRange())
        text.breakUndoCoalescing()
        edit.update()
        XCTAssertTrue(undo.isEnabled)
        XCTAssertEqual(undo.title, text.history.undoMenuItemTitle)
        XCTAssertTrue(main.performKeyEquivalent(with: try event("z", 6)))
        XCTAssertEqual(text.string, "")
        edit.update()
        XCTAssertTrue(redo.isEnabled)
        XCTAssertEqual(redo.title, text.history.redoMenuItemTitle)
        XCTAssertTrue(main.performKeyEquivalent(with: try event("Z", 6)))
        XCTAssertEqual(text.string, "caption")
        XCTAssertTrue(doc.canUndo)
        XCTAssertFalse(doc.canRedo)

        XCTAssertTrue(window.makeFirstResponder(nil))
        edit.update()
        XCTAssertEqual(undo.title, "Undo")
        XCTAssertEqual(redo.title, "Redo")
        XCTAssertTrue(undo.isEnabled)
        XCTAssertFalse(redo.isEnabled)
        XCTAssertTrue(main.performKeyEquivalent(with: try event("z", 6)))
        edit.update()
        XCTAssertFalse(undo.isEnabled)
        XCTAssertTrue(redo.isEnabled)
        XCTAssertFalse(window.isVisible)
    }

    func testAuxiliaryWindowsAndSheetsNeverReachBackgroundEditor() async throws {
        let editor = window(), other = window(), doc = try document()
        doc.crop(to: CGRect(x: 1, y: 1, width: 10, height: 10))
        let text = try textView(in: editor, value: "background")
        var key: NSWindow? = other
        var actions = [String]()
        let menus = Menus(focus: { (key, key === editor ? doc : nil) }) { actions.append($0) }
        defer { withExtendedLifetime(menus) {} }
        let main = menus.makeMainMenu().main
        let edit = try XCTUnwrap(main.item(withTitle: "Edit")?.submenu)
        func checkBlocked() throws {
            edit.update()
            for title in ["Undo", "Redo", "Cut", "Copy", "Paste", "Select All", "Duplicate", "Crop to Selection"] {
                XCTAssertFalse(try XCTUnwrap(edit.item(withTitle: title)).isEnabled, title)
            }
            for (key, code) in [("s", 1), ("d", 2), ("x", 7), ("a", 0), ("z", 6), ("C", 8)] {
                _ = main.performKeyEquivalent(with: try event(key, UInt16(code)))
            }
            XCTAssertTrue(actions.isEmpty)
            XCTAssertTrue(text.received.isEmpty)
            XCTAssertEqual(text.selectedRange().length, 0)
        }
        try checkBlocked()
        key = nil
        try checkBlocked()
        editor.blockingSheet = other
        key = editor
        try checkBlocked()
        key = other
        other.actingAsSheet = true
        try checkBlocked()

        let field = try textView(in: other, value: "sheet")
        XCTAssertTrue(main.performKeyEquivalent(with: try event("a", 0)))
        XCTAssertEqual(field.selectedRange().length, 5)
        XCTAssertTrue(main.performKeyEquivalent(with: try event("c", 8)))
        XCTAssertEqual(field.received, ["copy"])
        XCTAssertTrue(text.received.isEmpty)
        XCTAssertTrue(main.performKeyEquivalent(with: try event(",", 43)))
        XCTAssertEqual(actions, ["settings"])
        XCTAssertFalse(editor.isVisible)
        XCTAssertFalse(other.isVisible)
    }
}
