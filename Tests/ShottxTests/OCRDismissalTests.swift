import AppKit
import XCTest

@testable import Shottx

@MainActor
final class OCRDismissalTests: XCTestCase {
    private let suite = "ShottxTests.\(UUID().uuidString)"
    private let selection = CGRect(x: 8, y: 9, width: 17, height: 11)
    private var settings: UserDefaults!
    private var editor: Editor!
    private var actions = [String]()
    private var sizes = [CGSize]()
    private var payload = "OLD"
    private var delayCopy = false
    private var finishCopy: (() -> Void)?
    private var finishOCR: (() -> Void)?
    private var finishSave: (() -> Void)?

    override func setUp() async throws {
        _ = NSApplication.shared
        settings = try XCTUnwrap(UserDefaults(suiteName: suite))
        settings.set(true, forKey: "escCopy")
        settings.set(false, forKey: "escSave")
        let bounds = CGRect(x: 0, y: 0, width: 88, height: 40)
        let image = try XCTUnwrap(Raster.render(size: bounds.size) { $0.fill(bounds) })
        editor = Editor(doc: Document(image))
        editor.escapeActions = .init(settings: settings)
        // Simulate delivery entirely in memory. Holding the callback models work
        // in flight, and releasing it without calling it models failure.
        editor.output = { [weak self] action, image, _, _, completed in
            guard let self else { return }
            actions.append(action)
            sizes.append(image.pixels.size)
            switch action {
            case "read", "ocr":
                finishOCR = { [weak self] in
                    self?.payload = "482731"
                    completed()
                }
            case "copy":
                let publish = { [weak self] in
                    self?.payload = "IMAGE"
                    completed()
                }
                if delayCopy { finishCopy = publish } else { publish() }
            case "upload":
                payload = "LINK"
                completed()
            case "save": finishSave = completed
            default: XCTFail("Unexpected output \(action)")
            }
        }
    }

    override func tearDown() async throws {
        settings?.removePersistentDomain(forName: suite)
        finishCopy = nil
        finishOCR = nil
        finishSave = nil
        editor?.contrastJob?.cancel()
        editor?.window.delegate = nil
        editor?.window.close()
        editor = nil
    }

    private func completeOCR() throws {
        try XCTUnwrap(finishOCR)()
        finishOCR = nil
        XCTAssertEqual(payload, "482731")
    }

    private func escape(repeating: Bool = false) throws {
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: editor.window.windowNumber, context: nil, characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}", isARepeat: repeating, keyCode: 53))
        editor.canvas.keyDown(with: event)
    }

    func testFloatingSelectionCopySurvivesDismissalOfLargerEditor() async throws {
        let clipboard = EditorClipboard(.withUniqueName())
        defer { clipboard.board.releaseGlobally() }
        let image = try XCTUnwrap(editor.doc.rendered(selection))
        let task = Output.performFloatingAction(
            "copy", editor: editor, onError: { XCTFail($0.localizedDescription) }
        ) {
            try await clipboard.copyImage(image).value
        }
        XCTAssertFalse(editor.escapeActions.shouldCopy(editor.doc))
        await task.value
        try escape()
        XCTAssertTrue(actions.isEmpty)
        XCTAssertEqual(clipboard.image?.pixels.size, selection.size)
    }

    func testDismissingDuringFloatingTransferDoesNotRearmProtectionOnCompletion() async throws {
        for action in ["copy", "ocr", "upload"] {
            let task = Output.performFloatingAction(
                action, editor: editor, onError: { XCTFail($0.localizedDescription) }
            ) {}
            try escape()
            await task.value
            XCTAssertTrue(actions.isEmpty, action)
            XCTAssertTrue(editor.escapeActions.shouldCopy(editor.doc), action)
        }
    }

    func testCancelledFloatingCopyAndSuccessfulSaveLeaveEscapePreferenceIntact() async throws {
        let failed = Output.performFloatingAction(
            "copy", editor: editor, onError: { XCTAssertTrue($0 is CancellationError) }
        ) {
            throw CancellationError()
        }
        await failed.value
        XCTAssertTrue(editor.escapeActions.shouldCopy(editor.doc))
        await Output.performFloatingAction("save", editor: editor, onError: { XCTFail($0.localizedDescription) }) {}
            .value
        try escape()
        XCTAssertEqual(actions, ["copy"])
    }

    func testCopyOnlyCaptureSurvivesEscapeInRestoredEditor() async throws {
        let hidden = editor.doc
        let delivered = await Application.performActions(
            ["copy", "thumbnail"], reportError: { XCTFail($0.localizedDescription) },
            restoring: hidden, dismissal: editor.escapeActions
        ) { action in
            if action == "copy" { self.payload = "SECOND SCREENSHOT" }
        }
        XCTAssertTrue(delivered)
        try escape()
        XCTAssertTrue(actions.isEmpty)
        XCTAssertEqual(payload, "SECOND SCREENSHOT")
    }

    func testFailedBackgroundCopyDoesNotChangeEscapePreference() async throws {
        let delivered = await Application.performActions(
            ["copy"], reportError: { _ in }, restoring: editor.doc, dismissal: editor.escapeActions
        ) { _ in throw CancellationError() }
        XCTAssertFalse(delivered)
        try escape()
        XCTAssertEqual(actions, ["copy"])
    }

    func testSuccessfulColorSampleIsPreservedOnDismissal() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        editor.colorPasteboard = board
        editor.copyColor()
        let color = try XCTUnwrap(board.string(forType: .string))
        try escape()
        XCTAssertTrue(actions.isEmpty)
        XCTAssertEqual(board.string(forType: .string), color)
    }

    func testUploadingSelectionThenDismissingPreservesLink() throws {
        editor.canvas.area = selection
        editor.run("upload")
        try escape()
        try escape()
        XCTAssertEqual(actions, ["upload"])
        XCTAssertEqual(payload, "LINK")
    }

    func testAreaCutProtectsPostCutRevisionOnDismissal() async throws {
        let clipboard = EditorClipboard(.withUniqueName())
        defer { clipboard.board.releaseGlobally() }
        editor.canvas.area = selection
        let cut = try XCTUnwrap(editor.canvas.cut(to: clipboard) { XCTFail($0.localizedDescription) })
        await cut.value
        XCTAssertNil(editor.canvas.area)
        try escape()
        XCTAssertTrue(actions.isEmpty)
        XCTAssertEqual(clipboard.image?.pixels.size, selection.size)
    }

    func testObjectCutProtectsPostCutRevisionOnDismissal() throws {
        let clipboard = EditorClipboard(.withUniqueName())
        defer { clipboard.board.releaseGlobally() }
        editor.canvas.addMark(Mark(tool: .arrow, a: selection.origin, b: selection.endPoint))
        editor.canvas.cut(to: clipboard) { XCTFail($0.localizedDescription) }
        XCTAssertTrue(editor.doc.page.marks.isEmpty)
        try escape()
        XCTAssertTrue(actions.isEmpty)
        XCTAssertNotNil(clipboard.image)
    }

    func testHoldingEscapeDoesNotDismissWithWholeImageCopy() throws {
        editor.canvas.area = selection
        try escape()
        XCTAssertNil(editor.canvas.area)
        try escape(repeating: true)
        XCTAssertTrue(actions.isEmpty)
        try escape()
        XCTAssertEqual(actions, ["copy"])
    }

    func testCopiedAnnotationSurvivesDismissing() throws {
        editor.clipboard = EditorClipboard(.withUniqueName())
        defer { editor.clipboard.board.releaseGlobally() }
        editor.canvas.addMark(Mark(tool: .arrow, a: selection.origin, b: selection.endPoint))
        editor.canvas.copy(nil)
        XCTAssertNotNil(editor.clipboard.board.data(forType: .png))
        try escape()
        try escape()
        XCTAssertTrue(actions.isEmpty)
    }

    func testMarqueeCopySurvivesClearingAndDismissing() throws {
        editor.canvas.area = selection
        editor.run("copy")
        try escape()
        XCTAssertNil(editor.canvas.area)
        try escape()
        XCTAssertEqual(actions, ["copy"])
        XCTAssertEqual(sizes, [selection.size])
        XCTAssertEqual(payload, "IMAGE")
        XCTAssertTrue(editor.escapeActions.shouldCopy(editor.doc))
    }

    func testEscapeDoesNotReplacePendingMarqueeCopy() throws {
        delayCopy = true
        editor.canvas.area = selection
        editor.canvas.copy(nil)
        try escape()
        XCTAssertNil(editor.canvas.area)
        try escape()
        XCTAssertEqual(payload, "OLD")
        try XCTUnwrap(finishCopy)()
        XCTAssertEqual(actions, ["copy"])
        XCTAssertEqual(sizes, [selection.size])
        XCTAssertEqual(payload, "IMAGE")
        XCTAssertTrue(editor.escapeActions.shouldCopy(editor.doc))
    }

    func testMarqueeCopyFinishingAfterClearSurvivesEscapeSaveRetry() throws {
        settings.set(true, forKey: "escSave")
        delayCopy = true
        editor.canvas.area = selection
        editor.run("copy")
        try escape()
        try XCTUnwrap(finishCopy)()
        finishCopy = nil
        try escape()
        finishSave = nil
        try escape()
        XCTAssertEqual(actions, ["copy", "save", "save"])
        let whole = editor.doc.base.pixels.size
        XCTAssertEqual(sizes, [selection.size, whole, whole])
        try XCTUnwrap(finishSave)()
        XCTAssertTrue(editor.escapeActions.shouldCopy(editor.doc))
    }

    func testFailedMarqueeCopyRestoresIdleEscapeCopy() throws {
        delayCopy = true
        editor.canvas.area = selection
        editor.run("copy")
        try escape()
        finishCopy = nil
        delayCopy = false
        try escape()
        XCTAssertEqual(actions, ["copy", "copy"])
        XCTAssertEqual(sizes, [selection.size, editor.doc.base.pixels.size])
        XCTAssertEqual(payload, "IMAGE")
    }

    func testEditingAfterMarqueeCopyRestoresIdleEscapeCopy() throws {
        editor.canvas.area = selection
        editor.run("copy")
        try escape()
        editor.doc.crop(to: selection.insetBy(dx: -2, dy: -2))
        try escape()
        XCTAssertEqual(actions, ["copy", "copy"])
        XCTAssertEqual(sizes, [selection.size, editor.doc.page.crop.size])
    }

    func testWholeImageOCRSurvivesEscape() throws {
        editor.run("ocr")
        try completeOCR()
        try escape()
        XCTAssertEqual(actions, ["ocr"])
        XCTAssertEqual(payload, "482731")
    }

    func testEscapeClearsMarqueeThenDismissesWithoutCopyingWholeImage() throws {
        editor.canvas.area = selection
        editor.run("read")
        try completeOCR()
        XCTAssertEqual(sizes, [selection.size])
        try escape()
        XCTAssertNil(editor.canvas.area)
        XCTAssertEqual(actions, ["read"])
        try escape()
        XCTAssertEqual(actions, ["read"])
        XCTAssertEqual(payload, "482731")
    }

    func testEscapeDuringRecognitionDoesNotCompeteWithPendingCopy() throws {
        editor.run("ocr")
        try escape()
        XCTAssertEqual(actions, ["ocr"])
        XCTAssertEqual(payload, "OLD")
        try completeOCR()
        XCTAssertEqual(actions, ["ocr"])
    }

    func testRecognitionCanFinishBetweenClearingAndDismissing() throws {
        editor.canvas.area = selection
        editor.run("read")
        try escape()
        XCTAssertNil(editor.canvas.area)
        try completeOCR()
        try escape()
        XCTAssertEqual(actions, ["read"])
        XCTAssertEqual(payload, "482731")
    }

    func testFailureReleasesPendingRequestAndRestoresEscapeCopy() throws {
        editor.run("read")
        finishOCR = nil
        try escape()
        XCTAssertEqual(actions, ["read", "copy"])
        XCTAssertEqual(payload, "IMAGE")
    }

    func testEscapeSaveStillRunsAndCancelledSaveCanRetryWithoutOverwritingText() throws {
        settings.set(true, forKey: "escSave")
        editor.run("read")
        try completeOCR()
        try escape()
        XCTAssertEqual(actions, ["read", "save"])
        finishSave = nil
        try escape()
        XCTAssertEqual(actions, ["read", "save", "save"])
        try XCTUnwrap(finishSave)()
        XCTAssertEqual(payload, "482731")
    }

    func testEditingAfterOCRRestoresConfiguredEscapeCopyAndSave() throws {
        settings.set(true, forKey: "escSave")
        editor.run("ocr")
        try completeOCR()
        editor.doc.crop(to: selection)
        try escape()
        XCTAssertEqual(actions, ["ocr", "copy", "save"])
        XCTAssertEqual(Array(sizes.suffix(2)), [selection.size, selection.size])
    }

    func testLateOCRCompletionCannotSuppressEscapeOnAnotherDocument() throws {
        settings.set(true, forKey: "escSave")
        editor.run("read")
        let original = editor.doc
        editor.doc = Document(page: original.page, assets: original.assets)
        try completeOCR()
        try escape()
        XCTAssertEqual(actions, ["read", "copy", "save"])
    }

    func testDisabledEscapeCopyStaysDisabledAfterEdit() throws {
        settings.set(false, forKey: "escCopy")
        settings.set(true, forKey: "escSave")
        editor.run("ocr")
        editor.doc.crop(to: selection)
        try completeOCR()
        try escape()
        XCTAssertEqual(actions, ["ocr", "save"])
        XCTAssertEqual(payload, "482731")
    }

    func testExplicitSelectionCopySaveAndWholeCopyRemainAvailable() throws {
        editor.canvas.area = selection
        editor.run("read")
        try completeOCR()
        editor.run("copy")
        editor.run("save")
        editor.run("wholeCopy")
        XCTAssertEqual(actions, ["read", "copy", "save", "copy"])
        XCTAssertEqual(sizes, [selection.size, selection.size, selection.size, editor.doc.base.pixels.size])
        XCTAssertEqual(payload, "IMAGE")
    }
}
