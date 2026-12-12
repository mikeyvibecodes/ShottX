import AppKit
import XCTest

@testable import Shottx

@MainActor
final class ApplicationRoutingTests: XCTestCase {
    private func withApplication(
        limit: Int, persistent: Bool = false, _ check: (Application, UserDefaults, CGImage) -> Void
    ) throws {
        _ = NSApplication.shared
        let suite = "ShottxTests.\(UUID().uuidString)"
        let settings = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        settings.set(limit, forKey: "historyLimit")
        settings.set(persistent, forKey: "saveHistory")

        let directory = FileManager.default.temporaryDirectory.appending(path: suite, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let history = HistoryStore(directory: directory)
        let app = Application(historySettings: settings, history: history)
        defer {
            app.cancelSaves()
            history.flush()
            XCTAssertNoThrow(try FileManager.default.removeItem(at: directory))
        }
        app.settingsChanged()
        let bounds = CGRect(x: 0, y: 0, width: 8, height: 6)
        let image = try XCTUnwrap(Raster.render(size: bounds.size) { $0.fill(bounds) })
        check(app, settings, image)
        XCTAssertNil(app.editor)
    }

    private func withDraft(in app: Application, on document: Document, _ check: (Editor) -> Void) {
        let editor = Editor(doc: document)
        app.editor = editor
        defer {
            InlineText.cancel(in: editor)
            editor.window.delegate = nil
            editor.window.close()
            app.editor = nil
        }
        let point = document.page.crop.middle
        let mark = Mark(tool: .text, a: point, b: point, text: "Draft")
        InlineText.begin(in: editor, mark: mark, at: point, index: nil)
        XCTAssertTrue(InlineText.isEditing(in: editor))
        editor.beginStrokeTracking(editor.weight)
        check(editor)
    }

    func testClearHistoryPreservesDraftWithHistoryDisabled() throws {
        try withApplication(limit: 0) { app, _, image in
            let capture = app.add(image, edit: false)
            withDraft(in: app, on: capture) { editor in
                app.clearHistory()

                XCTAssertTrue(app.editor === editor)
                XCTAssertTrue(editor.doc === capture)
                XCTAssertEqual(InlineText.draft(in: editor)?.text, "Draft")
                XCTAssertEqual(editor.strokeTracking?.cancelled, false)
                XCTAssertTrue(app.pages.isEmpty)
            }
        }
    }

    func testClearHistoryPreservesEvictedEditorAndClearsSavedCapture() throws {
        try withApplication(limit: 1, persistent: true) { app, _, image in
            let original = app.add(image, edit: false)
            withDraft(in: app, on: original) { editor in
                let newest = app.add(image, edit: false)
                newest.replace(image)
                XCTAssertNotNil(app.pendingSaves[newest.page.id])
                XCTAssertEqual(app.history.load().map { $0.0.id }, [newest.page.id])

                app.clearHistory()

                XCTAssertTrue(app.editor === editor)
                XCTAssertTrue(editor.doc === original)
                XCTAssertEqual(InlineText.draft(in: editor)?.text, "Draft")
                XCTAssertEqual(editor.strokeTracking?.cancelled, false)
                XCTAssertTrue(app.pages.isEmpty)
                XCTAssertTrue(app.pendingSaves.isEmpty)
                XCTAssertTrue(app.history.load().isEmpty)
            }
        }
    }

    func testClearHistoryDiscardsEditorForRetainedDocumentEvenWhenNotCurrent() throws {
        try withApplication(limit: 2) { app, _, image in
            let original = app.add(image, edit: false)
            withDraft(in: app, on: original) { editor in
                let newest = app.add(image, edit: false)
                XCTAssertTrue(app.current === newest)

                app.clearHistory()

                XCTAssertNil(app.editor)
                XCTAssertFalse(InlineText.isEditing(in: editor))
                XCTAssertEqual(editor.strokeTracking?.cancelled, true)
                XCTAssertTrue(original.page.marks.isEmpty)
                XCTAssertTrue(app.pages.isEmpty)
            }
        }
    }

    func testCancelledSaveAndWriteFailureBothRequireRecovery() async {
        for failure in [CancellationError() as Error, CocoaError(.fileWriteOutOfSpace)] {
            var errors = [Error]()
            let delivered = await Application.performActions(["save"], reportError: { errors.append($0) }) {
                action in
                XCTAssertEqual(action, "save")
                throw failure
            }
            XCTAssertFalse(delivered)
            XCTAssertEqual(errors.count, 1)
        }
    }

    func testSuccessfulDestinationAvoidsDuplicateRecoveryBeforeOrAfterFailedSave() async {
        for actions in [["save", "pin"], ["edit", "save"], ["copy", "save", "thumbnail"]] {
            var routed = [String]()
            var failures = 0
            let delivered = await Application.performActions(actions, reportError: { _ in failures += 1 }) {
                action in
                routed.append(action)
                if action == "save" { throw CancellationError() }
            }
            XCTAssertTrue(delivered)
            XCTAssertEqual(routed, actions)
            XCTAssertEqual(failures, 1)
        }
    }

    func testDismissedZeroLimitCaptureIsNeverRestoredByEnablingPersistence() throws {
        try withApplication(limit: 0) { app, settings, image in
            // Dismissing the thumbnail releases its last external reference.
            weak var dismissed: Document?
            do {
                let capture = app.add(image, edit: false)
                dismissed = capture
                XCTAssertFalse(app.canAppend(to: capture, revision: capture.editRevision))
                XCTAssertNil(app.current)
                XCTAssertTrue(app.pages.isEmpty)
            }
            XCTAssertNil(dismissed)

            settings.set(2, forKey: "historyLimit")
            settings.set(true, forKey: "saveHistory")
            app.settingsChanged()
            XCTAssertNil(app.current)
            XCTAssertTrue(app.history.load().isEmpty)
            let fresh = app.add(image, edit: false)
            XCTAssertEqual(app.history.load().map { $0.0.id }, [fresh.page.id])
        }
    }

    func testZeroLimitClearsSavedHistoryAndRejectsLateEditsAfterReenable() throws {
        try withApplication(limit: 2, persistent: true) { app, settings, image in
            let saved = app.add(image, edit: false)
            XCTAssertEqual(app.history.load().map { $0.0.id }, [saved.page.id])
            saved.replace(image)
            XCTAssertNotNil(app.pendingSaves[saved.page.id])
            settings.set(0, forKey: "historyLimit")
            app.settingsChanged()
            let transient = app.add(image, edit: false)
            XCTAssertNil(app.current)
            XCTAssertTrue(app.pendingSaves.isEmpty)
            XCTAssertTrue(app.history.load().isEmpty)

            settings.set(2, forKey: "historyLimit")
            app.settingsChanged()
            for stale in [saved, transient] {
                stale.replace(image)
                app.record(stale)
                XCTAssertFalse(app.canAppend(to: stale, revision: stale.editRevision))
            }
            XCTAssertTrue(app.pendingSaves.isEmpty)
            XCTAssertTrue(app.pages.isEmpty)
            XCTAssertTrue(app.history.load().isEmpty)
        }
    }

    func testFinishingRecognitionKeepsAppendEligibleUntilUserEdits() throws {
        try withApplication(limit: 2) { app, _, image in
            let target = app.add(image, edit: false)
            let token = target.add(image)
            target.page.marks.append(Mark(tool: .blur, a: .zero, b: image.pixels.endPoint, asset: token))
            let edit = target.editRevision
            let output = target.revision
            target.finishRedaction(token, with: image)
            XCTAssertNotEqual(target.revision, output)
            XCTAssertTrue(app.canAppend(to: target, revision: edit))
            XCTAssertTrue(target.appendCapture(image))
            XCTAssertFalse(app.canAppend(to: target, revision: edit))
            target.undo()
            XCTAssertFalse(app.canAppend(to: target, revision: edit))
        }
    }

    func testAppendRequiresOriginalInstanceAndRevisionEvenAfterUndoOrClear() throws {
        try withApplication(limit: 2) { app, _, image in
            let target = app.add(image, edit: false)
            let revision = target.editRevision
            XCTAssertTrue(app.canAppend(to: target, revision: revision))
            XCTAssertFalse(app.canAppend(to: target, revision: nil))
            let copy = Document(page: target.page, assets: target.assets)
            XCTAssertFalse(app.canAppend(to: copy, revision: revision))
            target.replace(image)
            XCTAssertFalse(app.canAppend(to: target, revision: revision))
            target.undo()
            XCTAssertFalse(app.canAppend(to: target, revision: revision))
            let updated = target.revision
            XCTAssertTrue(app.canAppend(to: target, revision: updated))
            app.clearHistory()
            XCTAssertFalse(app.canAppend(to: target, revision: updated))
        }
    }

    func testBackgroundAddChangesCurrentWithoutRetargetingPendingAppend() throws {
        try withApplication(limit: 2) { app, _, image in
            let original = app.add(image, edit: false)
            let revision = original.editRevision
            let newest = app.add(image, edit: false)
            XCTAssertTrue(app.current === newest)
            XCTAssertEqual(app.pages.map { $0.page.id }, [newest.page.id, original.page.id])
            XCTAssertTrue(app.canAppend(to: original, revision: revision))
            XCTAssertTrue(app.canAppend(to: newest, revision: newest.editRevision))
            app.add(image, edit: false)
            XCTAssertFalse(app.canAppend(to: original, revision: revision))
        }
    }

    func testShrinkKeepsNewestAndSelectedButRejectsStaleMenuAppendAndSave() throws {
        try withApplication(limit: 3, persistent: true) { app, settings, image in
            let selected = app.add(image, edit: false)
            let removed = app.add(image, edit: false)
            let newest = app.add(image, edit: false)
            app.index = 2
            XCTAssertTrue(app.current === selected)
            removed.replace(image)
            let revision = removed.editRevision
            XCTAssertNotNil(app.pendingSaves[removed.page.id])
            settings.set(2, forKey: "historyLimit")
            app.settingsChanged()

            let expected = [newest.page.id, selected.page.id]
            XCTAssertEqual(app.pages.map { $0.page.id }, expected)
            XCTAssertTrue(app.pendingSaves.isEmpty)
            XCTAssertFalse(app.canAppend(to: removed, revision: revision))
            XCTAssertTrue(app.canAppend(to: selected, revision: selected.editRevision))
            removed.replace(image)
            app.record(removed)
            XCTAssertTrue(app.pendingSaves.isEmpty)
            XCTAssertEqual(app.history.load().map { $0.0.id }, expected)

            guard app.pages.count == 2 else { return }
            app.route("recent.2")
            XCTAssertEqual(app.index, 1)
            XCTAssertTrue(app.current === selected)
        }
    }
}
