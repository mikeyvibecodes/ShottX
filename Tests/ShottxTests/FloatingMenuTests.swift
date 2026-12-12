import AppKit
import XCTest

@testable import Shottx

final class FloatingMenuTests: XCTestCase {
    @MainActor
    private final class CloseObserver: NSObject, NSWindowDelegate {
        var count = 0
        func windowWillClose(_ notification: Notification) { count += 1 }
    }

    // Record ordering without ever putting a window on screen.
    @MainActor
    private final class CapturePanel: FloatingPanel {
        var shown = false
        var orders = [Bool]()
        override var isVisible: Bool { shown }
        override func orderOut(_ sender: Any?) {
            shown = false
            orders.append(false)
        }
        override func orderFrontRegardless() {
            shown = true
            orders.append(true)
        }
        override func makeKeyAndOrderFront(_ sender: Any?) { XCTFail("Capture must not take focus") }
    }

    @MainActor
    func testCaptureHidesVisiblePreviewsAndResumesOutsideDismissal() async throws {
        _ = NSApplication.shared
        let image = try XCTUnwrap(Raster.render(size: CGSize(width: 16, height: 16)) { _ in })
        let preview = CapturePanel(image, scale: 1, thumbnail: true) { XCTFail($0) }
        let hidden = CapturePanel(image, scale: 1, thumbnail: true) { XCTFail($0) }
        let pin = CapturePanel(image, scale: 1, thumbnail: false) { XCTFail($0) }
        defer { [preview, hidden, pin].forEach { $0.close() } }
        let observer = CloseObserver()
        preview.delegate = observer
        pin.shown = true
        await Floating.withPreviewsHidden(in: { [preview, hidden, pin] }) { hidPreviews in
            XCTAssertFalse(hidPreviews)
        }

        preview.shown = true
        let result = await Floating.withPreviewsHidden(in: { [preview, hidden, pin] }) { hidPreviews in
            XCTAssertTrue(hidPreviews)
            XCTAssertFalse(preview.isVisible)
            XCTAssertTrue(pin.isVisible)
            preview.outsideClick(modalWindow: nil)  // Area selection
            await Task.yield()
            XCTAssertFalse(preview.isVisible)  // Later scrolling frame
            return image
        }
        XCTAssertTrue(result === image)
        XCTAssertEqual(preview.orders, [false, true])
        XCTAssertTrue(hidden.orders.isEmpty)
        XCTAssertTrue(pin.orders.isEmpty)
        XCTAssertEqual(observer.count, 0)
        preview.outsideClick(modalWindow: nil)
        XCTAssertEqual(observer.count, 1)
    }

    @MainActor
    func testCaptureCancellationRestoresOnlySurvivingPreviews() async throws {
        _ = NSApplication.shared
        let image = try XCTUnwrap(Raster.render(size: CGSize(width: 16, height: 16)) { _ in })
        let panels = (0..<4).map { _ in CapturePanel(image, scale: 1, thumbnail: true) { XCTFail($0) } }
        defer { panels.forEach { $0.close() } }
        let (survivor, closed, replaced, replacement) = (panels[0], panels[1], panels[2], panels[3])
        var current = [survivor, closed, replaced]
        current.forEach { $0.shown = true }
        let result: CGImage? = await Floating.withPreviewsHidden(in: { current }) { _ in
            XCTAssertTrue(current.allSatisfy { !$0.isVisible })
            closed.close()
            current = [survivor, replacement]
            return nil  // Escape in the picker
        }
        XCTAssertNil(result)
        XCTAssertEqual(survivor.orders, [false, true])
        XCTAssertFalse(closed.orders.contains(true))
        XCTAssertEqual(replaced.orders, [false])
        XCTAssertTrue(replacement.orders.isEmpty)

        do {
            try await Floating.withPreviewsHidden(in: { current }) { _ in
                XCTAssertFalse(survivor.isVisible)
                throw CancellationError()
            }
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(survivor.orders, [false, true, false, true])
        XCTAssertTrue(replacement.orders.isEmpty)
    }

    @MainActor
    func testPendingSaveCanFinishWhileHiddenOrAfterRestoration() async throws {
        _ = NSApplication.shared
        let image = try XCTUnwrap(Raster.render(size: CGSize(width: 16, height: 16)) { _ in })
        var attempts = [Floating.Completion]()
        let preview = CapturePanel(image, scale: 1, thumbnail: true) { id, snapshot, complete in
            XCTAssertEqual(id, "save")
            XCTAssertTrue(snapshot === image)
            attempts.append(complete)
        }
        defer { preview.close() }
        preview.shown = true
        let observer = CloseObserver()
        preview.delegate = observer
        let menu = preview.actionMenu()
        let save = try XCTUnwrap(menu.items.firstIndex { $0.representedObject as? String == "save" })
        menu.performActionForItem(at: save)
        let first = try XCTUnwrap(attempts.last)
        await Floating.withPreviewsHidden(in: { [preview] }) { _ in
            first(.failure(CancellationError()))
            preview.outsideClick(modalWindow: nil)
        }
        XCTAssertTrue(preview.isVisible)
        menu.performActionForItem(at: save)
        let second = try XCTUnwrap(attempts.last)
        await Floating.withPreviewsHidden(in: { [preview] }) { _ in first(.success(())) }
        preview.outsideClick(modalWindow: nil)
        XCTAssertEqual(observer.count, 0)
        second(.failure(CocoaError(.fileWriteOutOfSpace)))

        menu.performActionForItem(at: save)
        XCTAssertEqual(attempts.count, 3)
        let third = try XCTUnwrap(attempts.last)
        await Floating.withPreviewsHidden(in: { [preview] }) { _ in third(.success(())) }
        XCTAssertEqual(observer.count, 1)
        XCTAssertFalse(preview.isVisible)
        XCTAssertEqual(preview.orders.filter { $0 }.count, 2)
    }

    @MainActor
    func testPreviewRetriesOriginalImageAfterCancelledAndFailedSave() async throws {
        try checkPreviewRetry("save", dismissOnSuccess: true)
        try checkPreviewRetry("saveAs", dismissOnSuccess: false)
    }

    @MainActor
    func testPreviewRetriesOriginalImageAfterCancelledAndFailedCopyOCRAndPin() async throws {
        for id in ["copy", "ocr", "pin"] {
            try checkPreviewRetry(id, dismissOnSuccess: true)
        }
    }

    @MainActor
    private func checkPreviewRetry(_ expected: String, dismissOnSuccess: Bool) throws {
        _ = NSApplication.shared
        // No document, history store, or real output destination backs this preview.
        let image = try XCTUnwrap(Raster.render(size: CGSize(width: 16, height: 16)) { _ in })
        var attempts = [Floating.Completion]()
        let panel = FloatingPanel(image, scale: 1, thumbnail: true) { id, snapshot, complete in
            XCTAssertEqual(id, expected)
            XCTAssertTrue(snapshot === image)
            attempts.append(complete)
        }
        defer { panel.close() }
        let observer = CloseObserver()
        panel.delegate = observer
        let menu = panel.actionMenu()
        func select(_ id: String) throws {
            let index = try XCTUnwrap(menu.items.firstIndex { $0.representedObject as? String == id })
            menu.performActionForItem(at: index)
        }
        try select(expected)
        let first = try XCTUnwrap(attempts.last)
        panel.outsideClick(modalWindow: nil)
        for id in ["copy", "ocr", "pin", "save", "saveAs"] { try select(id) }
        XCTAssertEqual(attempts.count, 1, expected)
        XCTAssertEqual(observer.count, 0, expected)
        first(.failure(CancellationError()))
        XCTAssertEqual(observer.count, 0, expected)

        try select(expected)
        XCTAssertEqual(attempts.count, 2, expected)
        first(.success(()))  // A stale callback cannot finish the retry.
        XCTAssertEqual(observer.count, 0, expected)
        let second = try XCTUnwrap(attempts.last)
        second(.failure(CocoaError(.featureUnsupported)))
        XCTAssertEqual(observer.count, 0, expected)

        try select(expected)
        XCTAssertEqual(attempts.count, 3, expected)
        let third = try XCTUnwrap(attempts.last)
        third(.success(()))
        XCTAssertEqual(observer.count, dismissOnSuccess ? 1 : 0, expected)
        if !dismissOnSuccess {
            panel.outsideClick(modalWindow: nil)
            XCTAssertEqual(observer.count, 1, expected)
        }
    }

    @MainActor
    func testPreviewResumesOutsideDismissalAfterModal() async throws {
        _ = NSApplication.shared
        let image = try XCTUnwrap(Raster.render(size: CGSize(width: 16, height: 16)) { _ in })
        let panel = FloatingPanel(image, scale: 1, thumbnail: true) { XCTFail("Unexpected action \($0)") }
        defer { panel.close() }
        let observer = CloseObserver()
        panel.delegate = observer
        panel.outsideClick(modalWindow: panel)
        XCTAssertEqual(observer.count, 0)
        panel.outsideClick(modalWindow: nil)
        XCTAssertEqual(observer.count, 1)
    }

    @MainActor
    func testFloatingControlsRestoreTintAndVisibilityAfterHover() async throws {
        _ = NSApplication.shared
        let image = try XCTUnwrap(Raster.render(size: CGSize(width: 320, height: 180)) { _ in })
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(
                NSEvent.enterExitEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                    context: nil, eventNumber: 1, trackingNumber: 1, userData: nil))
        }
        let enter = try event(.mouseEntered), exit = try event(.mouseExited)
        for thumbnail in [false, true] {
            let panel = FloatingPanel(image, scale: 1, thumbnail: thumbnail) { XCTFail("Unexpected action \($0)") }
            defer { panel.close() }
            let canvas = try XCTUnwrap(panel.contentView)
            let buttons = canvas.subviews.flatMap(\.subviews).compactMap { $0 as? NSButton }
            let toolbar = try XCTUnwrap(buttons.first?.superview)
            XCTAssertEqual(toolbar.isHidden, !thumbnail)
            canvas.mouseEntered(with: enter)
            XCTAssertFalse(toolbar.isHidden)
            for button in buttons {
                let tint = button.contentTintColor
                button.mouseEntered(with: enter)
                XCTAssertNotEqual(button.contentTintColor, tint, button.toolTip ?? "")
                button.mouseExited(with: exit)
                XCTAssertEqual(button.contentTintColor, tint, button.toolTip ?? "")
            }
            canvas.mouseExited(with: exit)
            XCTAssertEqual(toolbar.isHidden, !thumbnail)
            XCTAssertFalse(panel.isVisible)
        }
    }

    @MainActor
    func testPinAndPreviewMenuSaveShortcuts() async throws {
        _ = NSApplication.shared
        let image = try XCTUnwrap(Raster.render(size: CGSize(width: 320, height: 180)) { _ in })
        let shortcuts: [(String, NSEvent.ModifierFlags, String)] = [
            ("S", [.command, .shift], "saveAs"), ("s", .command, "save"),
        ]

        for thumbnail in [false, true] {
            var received = [String]()
            let panel = FloatingPanel(image, scale: 1, thumbnail: thumbnail) { received.append($0) }
            defer { panel.close() }
            XCTAssertFalse(panel.isVisible)
            let menu = panel.actionMenu()
            // Save dismisses a preview, so exercise Save As first.
            for (key, flags, expected) in shortcuts {
                received.removeAll()
                let event = try XCTUnwrap(
                    NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                        windowNumber: 0, context: nil, characters: key,
                        charactersIgnoringModifiers: key, isARepeat: false, keyCode: 1))
                let context = "\(panel.title) \(expected)"
                XCTAssertTrue(menu.performKeyEquivalent(with: event), context)
                XCTAssertEqual(received, [expected], context)
                XCTAssertFalse(panel.isVisible, context)
            }
        }
    }
}
