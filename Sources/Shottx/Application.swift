import AppKit
import ApplicationServices
import UniformTypeIdentifiers

@MainActor func showError(_ error: Error) {
    if error is CancellationError { return }
    NSApp.activate(ignoringOtherApps: true)
    NSAlert(error: error).runModal()
}

@main @MainActor final class Application: NSObject, NSApplicationDelegate {
    static func main() {
        let app = NSApplication.shared
        let delegate = Application()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
    let palette = Palette()
    var menus: Menus!
    private var visibility = AppVisibility()
    var editor: Editor?
    var previousApp: NSRunningApplication?
    var pending = [URL]()
    private var captureTask: Task<Void, Never>?
    private var countingDown = false
    let history: HistoryStore
    private let historySettings: UserDefaults

    init(historySettings: UserDefaults = .standard, history: HistoryStore = HistoryStore()) {
        self.historySettings = historySettings
        self.history = history
        super.init()
    }
    var pages = [Document]()
    var index = 0
    var storedLimit = 0
    var diskLimit: Int { historySettings.bool(forKey: "saveHistory") ? limit : 0 }
    var pendingSaves = [UUID: Task<Void, Never>]()

    var current: Document? { pages.indices.contains(index) ? pages[index] : nil }
    var limit: Int { max(0, min(HistoryLimits.entries, historySettings.integer(forKey: "historyLimit"))) }
    var toast: NSPanel?, dismiss: Task<Void, Never>?
    private weak var quitNotice: NSPanel?
    let captures = [
        "area", "full", "window", "active", "legacy", "repeat", "delay", "ocr", "scroll", "up", "manual", "append",
    ]
    var runningTest = false

    // MARK: - App lifecycle

    func applicationWillFinishLaunching(_ notification: Notification) {
        if DisplayPlacement.constrained && DisplayPlacement.requestedScreen == nil {
            print("SKIP Requested display unavailable")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }
        let visualTests: Set<String> = [
            "--live-hotkey-test", "--selection-test", "--live-test", "--editor-test", "--ui-test",
        ]
        if !visualTests.isDisjoint(with: CommandLine.arguments) {
            // Allow Launch Services to activate the diagnostic before we present its first window.
            NSApp.setActivationPolicy(.regular)
        }
        Preferences.register()
        remember(NSWorkspace.shared.frontmostApplication)
    }
    func remember(_ app: NSRunningApplication?) {
        if let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
            app.activationPolicy == .regular
        {
            previousApp = app
        }
    }
    @objc func switched(_ note: Notification) {
        remember(note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if args.contains(where: {
            [
                "--hotkey-test", "--live-hotkey-test", "--selection-test", "--benchmark", "--live-test",
                "--editor-test", "--permissions", "--access-status", "--ui-test",
            ]
            .contains($0)
        }) {
            runningTest = true
            Task { await testMode(args) }
            return
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(switched(_:)), name: NSWorkspace.didActivateApplicationNotification,
            object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(clearHistory), name: .init("ClearHistory"), object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(historyError(_:)), name: .init("HistoryError"), object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(settingsChanged), name: UserDefaults.didChangeNotification, object: prefs)
        let requestedReview = ShortcutNotice.reviewOnFirstLaunch()
        Hotkeys.shared.start(reviewFirst: requestedReview) { [weak self] in self?.route($0) }
        let reviewHotkeys = requestedReview || Hotkeys.shared.hasRegistrationIssue
        menus = Menus { [weak self] in self?.route($0) }
        visibility = AppVisibility()
        visibility.apply(editorOpen: false)
        menus.recent = { [weak self] in
            guard let self, self.limit > 0 else { return [] }
            return self.pages
        }
        storedLimit = diskLimit
        if diskLimit > 0 {
            pages = history.load().prefix(limit).map { Document(page: $0.0, assets: $0.1) }
            pages.forEach(bind)
        }
        if !pending.isEmpty {
            let urls = pending
            pending = []
            application(NSApp, open: urls)
        } else if !reviewHotkeys && (!prefs.bool(forKey: "hideSplash") || !visibility.showsMenuBarIcon) {
            showPalette()
        }
        if reviewHotkeys {
            Preferences.show(tab: "hotkeys") { [weak self] in
                guard Hotkeys.shared.reviewing else { return }
                Hotkeys.shared.finishReview()
                self?.menus.refresh()
                if Hotkeys.shared.hasRegistrationIssue {
                    // Reopen after AppKit finishes tearing down the old settings pane.
                    DispatchQueue.main.async { Preferences.show(tab: "hotkeys") }
                }
            }
        }
    }
    @objc func settingsChanged() {
        let updated = AppVisibility()
        if updated != visibility {
            visibility = updated
            let open = editor?.window.isVisible == true || editor?.window.isMiniaturized == true
            let focused = NSApp.keyWindow
            if updated.apply(editorOpen: open), let focused {
                // Changing the Dock policy can deactivate the Settings window.
                DispatchQueue.main.async { [weak focused] in
                    guard let focused, focused.isVisible, NSApp.keyWindow == nil else { return }
                    NSApp.activate(ignoringOtherApps: true)
                    focused.makeKeyAndOrderFront(nil)
                }
            }
        }
        menus?.refresh()
        editor?.window.level = prefs.bool(forKey: "onTop") ? .floating : .normal
        if limit == 0 {
            pages.removeAll()
            index = 0
        } else if pages.count > limit, let active = current {
            let keep = pages.prefix(limit)
            if keep.contains(where: { $0 === active }) {
                pages = Array(keep)
            } else {
                pages = Array(keep.dropLast()) + [active]
                index = pages.count - 1
            }
        }
        guard diskLimit != storedLimit else { return }
        storedLimit = diskLimit
        cancelSaves()
        if storedLimit == 0 {
            history.clear()
        } else {
            history.replaceHistory(with: pages)
        }
    }

    @objc func historyError(_ note: Notification) {
        if let message = note.object as? String { notice(message, force: true) }
    }
    @objc func clearHistory() {
        // The editor can still own a capture that was never retained or has been evicted.
        if let editor, pages.contains(where: { $0 === editor.doc }) {
            editor.cancelStrokeTracking()
            InlineText.cancel(in: editor)
            editor.window.orderOut(nil)
            self.editor = nil
        }
        cancelSaves()
        pages.removeAll()
        index = 0
        history.clear()
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Output.pendingExports.terminationReply {
            notice($0, force: true)
            quitNotice = toast
        }
    }
    func applicationWillTerminate(_ notification: Notification) {
        if !runningTest {
            if let editor { InlineText.commit(in: editor) }
            for doc in pages where pendingSaves[doc.page.id] != nil { record(doc) }
            cancelSaves()
            history.flush()
        }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !runningTest { showPalette() }
        return false
    }
    func application(_ sender: NSApplication, open urls: [URL]) {
        guard !runningTest else { return }
        guard menus != nil else {
            pending.append(contentsOf: urls)
            return
        }
        for url in urls {
            if url.isFileURL {
                open(url)
            } else if prefs.bool(forKey: "links"), let command = DeepLink.parse(url) {
                route(command.action, delay: command.delay, then: command.then)
            } else {
                notice("Check the link and enable deep links in Settings", force: true)
            }
        }
    }
    func showPalette() {
        let ids = captures + ["show", "clipboard", "library"]
        palette.show(
            labels: Dictionary(uniqueKeysWithValues: ids.map { ($0, Hotkeys.shared.label($0)) }),
            hasRecent: current != nil, action: { [weak self] in self?.route($0) },
            drop: { [weak self] in self?.open($0) })
    }

    // MARK: - Capture history

    func bind(_ doc: Document) {
        doc.onCommit = { [weak self, weak doc] in if let doc { self?.scheduleSave(doc) } }
    }
    func cancelSaves() {
        pendingSaves.values.forEach { $0.cancel() }
        pendingSaves.removeAll()
    }
    func scheduleSave(_ doc: Document) {
        guard diskLimit > 0, pages.contains(where: { $0 === doc }) else { return }
        let id = doc.page.id
        pendingSaves[id]?.cancel()
        pendingSaves[id] = Task { [weak self, weak doc] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled else { return }
            self.pendingSaves[id] = nil
            if let doc { self.record(doc) }
        }
    }
    func record(_ doc: Document) {
        guard diskLimit > 0, pages.contains(where: { $0 === doc }) else { return }
        history.record(doc.page, assets: doc.assets, limit: limit)
    }
    @discardableResult
    func add(_ image: CGImage, scale: CGFloat = 1, source: String = "", edit: Bool = true) -> Document {
        let doc = Document(image, scale: scale, source: source)
        bind(doc)
        guard limit > 0 else {
            if edit { show(doc) }
            return doc
        }
        pages.insert(doc, at: 0)
        index = 0
        if pages.count > limit { pages.removeLast(pages.count - limit) }
        if !edit, let visible = visibleDocument, let i = pages.firstIndex(where: { $0 === visible }) {
            index = i
        }
        record(doc)
        if edit { show(doc) }
        return doc
    }

    // MARK: - Window and command routing

    private var visibleDocument: Document? {
        guard let editor, editor.window.isVisible else { return nil }
        return editor.doc
    }

    private func canSwitchDocuments() -> Bool {
        guard let sheet = editor?.window.attachedSheet else { return true }
        sheet.makeKeyAndOrderFront(nil)
        notice("Finish the open dialog first", force: true)
        return false
    }

    func show(_ doc: Document) {
        guard canSwitchDocuments() else { return }
        if let i = pages.firstIndex(where: { $0 === doc }) { index = i }
        palette.hide()
        if let editor {
            if editor.doc !== doc { editor.load(doc) } else { editor.show() }
            return
        }
        let e = Editor(doc: doc)
        editor = e
        e.open = { [weak self] in self?.add($0) }
        e.appAction = { [weak self] in self?.route($0) }
        e.output = { [weak self, weak e] action, bitmap, scale, source, completed in
            if action == "copy", let e {
                let publication = e.clipboard.copyImage(bitmap)
                Task { [weak self] in
                    do {
                        try await publication.value
                        self?.notice("Image copied")
                        completed()
                    } catch { showError(error) }
                }
                return
            }
            // Only a whole-page pin can reopen the same editable document.
            let original = action == "pin" && e?.canvas.area == nil ? e?.doc : nil
            self?.send(action, bitmap, scale, source, original: original, completed: completed)
        }
        e.notify = { [weak self] in self?.notice($0) }
        e.warning = { [weak self] in self?.notice($0, force: true) }
        e.canvas.fit(actual: prefs.bool(forKey: "preferActual"))
        e.show()
    }
    func open(_ url: URL) {
        guard canSwitchDocuments() else { return }
        guard let image = Raster.read(url) else {
            notice("Couldn’t open that image", force: true)
            return
        }
        add(image, source: url.deletingPathExtension().lastPathComponent)
    }
    func imageForClipboardOpen() -> CGImage? {
        // A cut is conditional on the original selection and document surviving
        // publication. Opening another document now would invalidate that check.
        guard editor?.pendingCut == nil else { return nil }
        return (editor?.clipboard ?? EditorClipboard.general).image
    }

    func route(_ id: String, delay: Int? = nil, then: [String]? = nil) {
        if captures.contains(id) || id.hasPrefix("recent.")
            || ["show", "reopen", "previous", "next", "clipboard", "file"].contains(id)
        {
            guard canSwitchDocuments() else { return }
        }
        if id.hasPrefix("recent."), let i = Int(id.dropFirst(7)), pages.indices.contains(i) {
            index = i
            show(pages[i])
            return
        }
        if captures.contains(id) {
            capture(id, delay: delay, then: then)
            return
        }
        switch id {
        case "palette": showPalette()
        case "settings", "loginSettings": Preferences.show()
        case "uploadSettings": Preferences.show(tab: "upload")
        case "help": HelpPanel.show()
        case "about":
            NSApp.activate()
            NSApp.orderFrontStandardAboutPanel(nil)
        case "quit": NSApp.terminate(nil)
        case "closePins": Floating.closePins()
        case "library": Library.show(folder: Export.folder) { [weak self] in self?.open($0) }
        case "file":
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.image]
            panel.canChooseDirectories = false
            NSApp.activate()
            panel.begin { [weak self] result in if result == .OK, let url = panel.url { self?.open(url) } }
        case "clipboard":
            if let bitmap = imageForClipboardOpen() {
                add(bitmap)
            } else {
                let message =
                    editor?.pendingCut == nil
                    ? "Copy an image first" : "Finish cutting before opening the clipboard."
                notice(message, force: true)
            }
        case "reopen":
            let lastEditor = editor?.doc
            let retained = pages.first { $0 === lastEditor }
            if let doc = visibleDocument ?? retained ?? current { show(doc) } else { showPalette() }
        case "previous", "next", "show":
            if id == "show" {
                index = 0
            } else {
                let next = index + (id == "previous" ? 1 : -1)
                guard pages.indices.contains(next) else {
                    notice("No more captures")
                    return
                }
                index = next
            }
            if let current { show(current) } else { showPalette() }
        default:
            guard let editor, editor.window.isKeyWindow, editor.window.attachedSheet == nil else { return }
            editor.run(id)
        }
    }

    // MARK: - Capture and output

    func capture(_ id: String, delay: Int?, then: [String]?) {
        guard !Hotkeys.shared.reviewing else {
            Preferences.show(tab: "hotkeys")
            notice("Close Settings to finish reviewing shortcuts before capture.", force: true)
            return
        }
        guard captureTask == nil else {
            if countingDown && id == "delay" { cancelCountdown() }
            return
        }
        if let editor, editor.canvas.isDragging || editor.strokeTracking?.cancelled == false {
            notice("Finish dragging before starting a capture.", force: true)
            return
        }
        guard editor?.pendingCut == nil else {
            notice("Finish cutting before starting a capture.", force: true)
            return
        }
        if id == "append" && visibleDocument == nil && current == nil {
            notice("Take a screenshot first")
            return
        }
        remember(NSWorkspace.shared.frontmostApplication)
        let owner = previousApp
        let hiddenDocument = visibleDocument
        if let editor {
            editor.cancelStrokeTracking()
            InlineText.commit(in: editor)
        }
        // A background thumbnail can become the newest capture while another
        // image is still open. Bind Add Capture to the image the user saw.
        let target = id == "append" ? (visibleDocument ?? current) : nil
        let revision = target?.editRevision
        palette.hide()
        Preferences.hide()
        toast?.orderOut(nil)
        editor?.window.orderOut(nil)
        countingDown = id == "delay"
        captureTask = Task { [self] in
            var opensEditor = false
            let previousArea = Grab.lastArea
            var appended = false
            defer {
                // An abandoned append must not redirect the user's Repeat Area shortcut.
                if target != nil && !appended { Grab.lastArea = previousArea }
                if !opensEditor { restoreAfterCapture(hiddenDocument) }
                countingDown = false
                captureTask = nil
            }
            do {
                let result = try await Floating.withPreviewsHidden { hidPreviews in
                    // Let the window server remove both kinds of window before the first frame.
                    if hiddenDocument != nil || hidPreviews { try await Task.sleep(for: .milliseconds(75)) }
                    return try await Grab.run(
                        id, owner: owner?.processIdentifier, delay: delay,
                        progress: { [weak self] in self?.notice($0, force: true, cancellable: !$0.isEmpty) })
                }
                guard let result else { return }
                let source = owner?.localizedName ?? ""
                if id == "ocr" {
                    // The hidden editor will be restored while recognition is running.
                    // Dismissing it must not take ownership of the clipboard from OCR.
                    let copied = hiddenDocument.flatMap { editor?.escapeActions.beginCopy(in: $0) }
                    send("ocr", result.image, result.scale, source, completed: copied ?? {})
                    return
                }
                let document: Document
                let actions: [String]
                if let current = target {
                    guard canAppend(to: current, revision: revision) else {
                        notice("The original screenshot changed. Add Capture cancelled.", force: true)
                        return
                    }
                    guard current.appendCapture(result.image) else {
                        notice("The combined image exceeds the canvas limit", force: true)
                        return
                    }
                    appended = true
                    document = current
                    actions = then ?? ["edit"]
                    if let editor, editor.doc === current { editor.reset() }
                } else {
                    if id == "area", then == nil { chooseFirstCaptureAction() }
                    actions = then ?? captureActions()
                    document = add(result.image, scale: result.scale, source: source, edit: false)
                }
                opensEditor = actions.contains("edit")
                await deliver(actions, for: document, restoring: opensEditor ? nil : hiddenDocument)
            } catch {
                showError(error)
            }
        }
    }
    // Capture hides the editor temporarily. In particular, OCR has no new
    // document to open and history may be disabled. Restore without stealing
    // the keyboard focus the user needs to paste recognized text.
    func restoreAfterCapture(_ hidden: Document?) {
        guard let hidden, let editor, editor.doc === hidden, !editor.window.isVisible else { return }
        if let position = pages.firstIndex(where: { $0 === hidden }) { index = position }
        editor.window.orderFront(nil)
    }

    func canAppend(to target: Document, revision: Int?) -> Bool {
        // A thumbnail-only capture can evict the still-open document. Its
        // editor also owns it while hidden for the duration of the picker.
        let available = editor?.doc === target || pages.contains(where: { $0 === target })
        guard available, target.editRevision == revision,
            editor?.window.attachedSheet == nil
        else { return false }
        guard let editor else { return true }
        if editor.doc !== target { return !editor.window.isVisible }
        return editor.pendingCut == nil && !editor.editInProgress
    }

    @objc private func cancelCountdown() {
        guard countingDown else { return }
        captureTask?.cancel()
        toast?.orderOut(nil)
    }

    private func captureActions() -> [String] {
        let enabled = ["Edit", "Copy", "Save", "Pin", "Thumbnail"].filter { prefs.bool(forKey: "after" + $0) }
        return enabled.isEmpty ? ["edit"] : enabled.map { $0.lowercased() }
    }

    // Render one immutable snapshot before the first suspension. A combined capture
    // must export both images, even if the user edits while a save is in progress.
    private func deliver(_ actions: [String], for document: Document, restoring hidden: Document?) async {
        let snapshot = actions.contains { $0 != "edit" } ? document.rendered() : nil
        let scale = document.page.scale, source = document.page.source, revision = document.revision
        let open: (CGImage) -> Void = { [weak self, weak document] image in
            self?.openPreview(image, scale: scale, source: source, original: document, revision: revision)
        }
        let notify: (String) -> Void = { [weak self] in self?.notice($0) }
        let currentEditor: @MainActor () -> Editor? = { [weak self] in self?.editor }
        let delivered = await Self.performActions(
            actions, reportError: showError, restoring: hidden, dismissal: editor?.escapeActions
        ) { action in
            if action == "edit" {
                self.afterEditorSheet { [weak self] in self?.show(document) }
            } else if let snapshot {
                try await Output.perform(
                    action, image: snapshot, scale: scale, source: source,
                    currentEditor: currentEditor, edit: open, notify: notify)
            } else {
                throw CaptureDeliveryError.render
            }
        }
        // A cancelled first save can otherwise drop the only copy of a long
        // capture. Keep the preview until an explicit action or dismissal.
        guard !delivered, !pages.contains(where: { $0 === document }) else { return }
        if let snapshot {
            do {
                try await Output.perform(
                    "thumbnail", image: snapshot, scale: scale, source: source,
                    keepPreview: true, currentEditor: currentEditor, edit: open, notify: notify)
                return
            } catch { showError(error) }
        }
        afterEditorSheet { [weak self] in self?.show(document) }
    }

    private enum CaptureDeliveryError: LocalizedError {
        case render
        var errorDescription: String? { "Cannot render this capture." }
    }

    /// Run every requested action in order. Only one success is needed to
    /// keep an accessible copy, even when a different destination failed.
    static func performActions(
        _ actions: [String], reportError: (Error) -> Void,
        restoring hidden: Document? = nil, dismissal: Editor.EscapeActions? = nil,
        perform: (String) async throws -> Void
    ) async -> Bool {
        // A capture may have to finish copying before it reaches Save.
        let completions = actions.map { Output.pendingExports.begin($0) }
        var delivered = false
        for (action, finish) in zip(actions, completions) {
            do {
                defer { finish() }
                // The previous editor may return after a Copy-only capture.
                // Its optional Escape shortcut must preserve the new image.
                let copied = action == "copy" ? hidden.flatMap { dismissal?.beginCopy(in: $0) } : nil
                try await perform(action)
                copied?()
                delivered = true
            } catch { reportError(error) }
        }
        return delivered
    }

    // Register before returning to the event loop so a quick dismissal cannot
    // strand an incoming capture. Opening a preview must wait for Apply or Cancel.
    private func afterEditorSheet(_ action: @escaping @MainActor () -> Void) {
        guard let window = editor?.window, window.attachedSheet != nil else {
            action()
            return
        }
        let ended = NotificationCenter.default.notifications(
            named: NSWindow.didEndSheetNotification, object: window)
        Task { [weak self] in
            for await _ in ended {
                self?.afterEditorSheet(action)
                return
            }
        }
    }

    func openPreview(_ image: CGImage, scale: CGFloat, source: String, original: Document?, revision: Int) {
        afterEditorSheet { [weak self, weak original] in
            guard let self else { return }
            if let original, editor?.doc === original || pages.contains(where: { $0 === original }) {
                show(original)
                if original.revision != revision {
                    notice("Opened the editable image with your latest changes.", force: true)
                }
            } else {
                add(image, scale: scale, source: source)
            }
        }
    }

    /// Respect any configuration the user made before their first selection.
    private func chooseFirstCaptureAction() {
        guard let id = Bundle.main.bundleIdentifier else { return }
        let settings = prefs.persistentDomain(forName: id) ?? [:]
        let actions = ["afterEdit", "afterThumbnail", "afterSave", "afterCopy", "afterPin"]
        guard !actions.contains(where: { settings[$0] != nil }) else { return }

        let alert = NSAlert()
        alert.messageText = "How should Shottx show new screenshots?"
        alert.informativeText =
            "Open the editor immediately or show a small preview. You can change this in Settings → General."
        alert.addButton(withTitle: "Open Editor")
        alert.addButton(withTitle: "Show Thumbnail")
        NSApp.activate()
        DisplayPlacement.center(alert.window, force: true)
        let edit = alert.runModal() != .alertSecondButtonReturn
        prefs.set(edit, forKey: "afterEdit")
        prefs.set(!edit, forKey: "afterThumbnail")
    }

    func send(
        _ action: String, _ image: CGImage, _ scale: CGFloat, _ source: String,
        original: Document? = nil, completed: @escaping () -> Void = {}
    ) {
        let revision = original?.revision ?? 0
        Output.pendingExports.start(action, onError: showError) { [weak self, weak original] in
            try await Output.perform(
                action, image: image, scale: scale, source: source,
                currentEditor: { [weak self] in self?.editor },
                edit: { [weak self, weak original] image in
                    self?.openPreview(
                        image, scale: scale, source: source, original: original, revision: revision)
                },
                notify: { [weak self] in self?.notice($0) })
            completed()
        }
    }
    func notice(_ text: String, force: Bool = false, cancellable: Bool = false) {
        guard !text.isEmpty else {
            toast?.orderOut(nil)
            return
        }
        menus?.confirm()
        // A fast save confirmation must not immediately replace the Quit instructions.
        guard force || quitNotice?.isVisible != true else { return }
        guard force || prefs.bool(forKey: "confirmations"), let screen = DisplayPlacement.destination else {
            return
        }
        dismiss?.cancel()
        toast?.orderOut(nil)
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = mintInk
        label.alignment = .center
        label.sizeToFit()
        let extra: CGFloat = cancellable ? 80 : 0
        let width = min(screen.visibleFrame.width - 60, label.frame.width + 40 + extra)
        let panel = NSPanel(
            contentRect: CGRect(
                x: screen.visibleFrame.midX - width / 2, y: screen.visibleFrame.maxY - 64, width: width, height: 40),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .statusBar
        panel.ignoresMouseEvents = !cancellable
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        if let view = panel.contentView {
            view.wantsLayer = true
            view.layer?.backgroundColor = NSColor(white: 0.09, alpha: 0.97).cgColor
            view.layer?.cornerRadius = 12
            if cancellable {
                let button = NSButton(title: "Cancel", target: self, action: #selector(cancelCountdown))
                button.frame = CGRect(x: width - extra - 6, y: 4, width: extra, height: 32)
                view.addSubview(button)
            }
            label.frame = CGRect(x: 8, y: 11, width: width - 16 - extra, height: 18)
            view.addSubview(label)
        }
        panel.orderFrontRegardless()
        toast = panel
        dismiss = Task { [weak panel] in
            try? await Task.sleep(for: .milliseconds(force ? 2200 : 1200))
            panel?.orderOut(nil)
        }
    }
}
