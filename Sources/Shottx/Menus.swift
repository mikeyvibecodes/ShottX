import AppKit

@MainActor
final class Menus: NSObject, NSMenuDelegate, NSMenuItemValidation {
    var recent: () -> [Document] = { [] }
    private let action: (String) -> Void
    private let focus: () -> (window: NSWindow?, document: Document?)
    private lazy var status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private var requestedIconVisibility: Bool?
    private var restoreIcon: Task<Void, Never>?
    private var shortcuts: [(item: NSMenuItem, id: String, title: String)] = []

    init(focus: @escaping () -> (NSWindow?, Document?), action: @escaping (String) -> Void) {
        self.focus = focus
        self.action = action
        super.init()
    }

    convenience init(action: @escaping (String) -> Void) {
        self.init(
            focus: {
                let window = NSApp.keyWindow
                return (window, (window?.delegate as? Editor)?.doc)
            }, action: action)
        let menus = makeMainMenu()
        NSApp.mainMenu = menus.main
        NSApp.windowsMenu = menus.window
        NSApp.helpMenu = menus.help

        let menu = NSMenu(title: "Shottx")
        appCommand(menu, "reopen", "Reopen Shottx").image = ShottxMark.reopen
        menu.addItem(.separator())
        global(menu, "full", "Capture Screen", "display")
        global(menu, "area", "Capture Area", "rectangle.dashed")
        global(menu, "scroll", "Scrolling Capture", "chevron.down.2")
        global(menu, "manual", "Manual Scrolling Capture", "chevron.down")
        global(menu, "ocr", "Recognize Text/QR", "text.viewfinder")
        let more = submenu("More", in: menu)
        menu.items.last?.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: nil)
        global(more, "repeat", "Repeat Area Capture", "rectangle.dashed")
        global(more, "active", "Capture Active Window", "macwindow")
        global(more, "window", "Capture Any Window", "macwindow.on.rectangle")
        global(more, "delay", "Delayed Screenshot", "timer")
        global(more, "up", "Scrolling (Up)", "chevron.up")
        more.addItem(.separator())
        global(more, "file", "Open File…", "doc")
        global(more, "clipboard", "Load from Clipboard", "clipboard")
        more.addItem(.separator())
        global(more, "append", "Add Capture", "plus.viewfinder")
        global(more, "legacy", "Capture Area (Legacy)", "viewfinder")
        global(more, "palette", "Capture Palette", "square.grid.2x2")
        addHistory(to: more)
        menu.addItem(.separator())
        appCommand(menu, "uploadSettings", "Upload Settings…")
        appCommand(menu, "help", "Shottx Help")
        menu.addItem(.separator())
        appCommand(menu, "loginSettings", "Launch at Login…")
        appCommand(menu, "settings", "Settings…", ",").image = NSImage(
            systemSymbolName: "gearshape", accessibilityDescription: nil)
        appCommand(menu, "quit", "Quit Shottx", "q")
        for shortcut in shortcuts { shortcut.item.menu?.delegate = self }
        status.menu = menu
        status.button?.toolTip = "Shottx"
        status.button?.image = ShottxMark.status
        refresh()
    }

    func refresh() {
        let visible = AppVisibility().showsMenuBarIcon
        if requestedIconVisibility != visible {
            // AppKit writes defaults inside isVisible, synchronously reentering refresh().
            requestedIconVisibility = visible
            status.isVisible = visible
        }
        updateLabels()
    }

    func confirm() {
        restoreIcon?.cancel()
        let check = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "Shottx")
        check?.isTemplate = true
        status.button?.image = check ?? ShottxMark.status
        restoreIcon = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            self?.status.button?.image = ShottxMark.status
        }
    }

    func makeMainMenu() -> (main: NSMenu, window: NSMenu, help: NSMenu) {
        let main = NSMenu()
        let app = submenu("Shottx", in: main)
        appCommand(app, "about", "About Shottx")
        app.addItem(.separator())
        appCommand(app, "settings", "Settings…", ",")
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Shottx", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(
            withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        ).keyEquivalentModifierMask = [.command, .option]
        app.addItem(
            withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        appCommand(app, "quit", "Quit Shottx", "q")

        let file = submenu("File", in: main)
        appCommand(file, "file", "Open Image…", "o", [.command, .shift])
        appCommand(file, "clipboard", "Open from Clipboard", "v", [.command, .shift])
        global(file, "append", "Add Capture", "plus.viewfinder")
        file.addItem(.separator())
        file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        command(file, "save", "Save", "s")
        command(file, "saveAs", "Save As…", "s", [.command, .shift])
        command(file, "gif", "Export Comparison GIF…")
        file.addItem(.separator())
        command(file, "upload", "Upload", "e")
        command(file, "pin", "Pin to Screen", "p")
        command(file, "print", "Print…", "p", [.command, .shift])

        addEditing(to: submenu("Edit", in: main))
        let capture = submenu("Capture", in: main)
        addCaptures(to: capture)
        capture.addItem(.separator())
        addHistory(to: capture)
        addTools(to: submenu("Draw", in: main))

        let view = submenu("View", in: main)
        command(view, "fit", "Zoom to Fit", "1")
        command(view, "actual", "Actual Size", "0")
        command(view, "zoomSelection", "Zoom to Selection", "2")
        view.addItem(.separator())
        command(view, "zoomIn", "Zoom In", "+")
        command(view, "zoomOut", "Zoom Out", "-")

        let window = submenu("Window", in: main)
        window.addItem(
            withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        window.addItem(.separator())
        window.addItem(
            withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f"
        )
        .keyEquivalentModifierMask = [.control, .command]
        appCommand(window, "closePins", "Close All Pins")

        let help = submenu("Help", in: main)
        appCommand(help, "help", "Shottx Help", "?")
        return (main, window, help)
    }

    private func addCaptures(to menu: NSMenu) {
        global(menu, "palette", "Capture Palette", "square.grid.2x2")
        global(menu, "show", "Open Last Capture", "clock.arrow.circlepath")
        menu.addItem(.separator())
        global(menu, "full", "Full Screen", "display")
        global(menu, "area", "Capture Area", "viewfinder")
        global(menu, "legacy", "Capture Area (Legacy)", "rectangle.dashed")
        global(menu, "window", "Select Window", "macwindow")
        global(menu, "active", "Active Window", "macwindow.on.rectangle")
        global(menu, "repeat", "Repeat Last Area", "repeat")
        global(menu, "delay", "Delayed Capture", "timer")
        menu.addItem(.separator())
        global(menu, "scroll", "Scroll Down", "arrow.down.square")
        global(menu, "up", "Scroll Up", "arrow.up.square")
        global(menu, "manual", "Manual Scrolling", "hand.draw")
        menu.addItem(.separator())
        global(menu, "ocr", "Capture Text or QR Code", "text.viewfinder")
    }

    private func addHistory(to menu: NSMenu) {
        global(menu, "library", "Library", "photo.stack")
        let list = submenu("Recent Captures", in: menu)
        list.delegate = self
        global(menu, "previous", "Previous Capture", "chevron.left")
        global(menu, "next", "Next Capture", "chevron.right")
    }

    private func addEditing(to menu: NSMenu) {
        command(menu, "undo", "Undo", "z")
        command(menu, "redo", "Redo", "z", [.command, .shift])
        menu.addItem(.separator())
        menu.addItem(withTitle: "Cut", action: #selector(cut(_:)), keyEquivalent: "x").target = self
        menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "c").target = self
        command(menu, "wholeCopy", "Copy Entire Image", "c", [.command, .shift])
        menu.addItem(withTitle: "Paste", action: #selector(paste(_:)), keyEquivalent: "v").target = self
        command(menu, "pasteOverlay", "Paste as Overlay")
        menu.addItem(withTitle: "Select All", action: #selector(selectAll(_:)), keyEquivalent: "a").target = self
        command(menu, "duplicate", "Duplicate", "d")
        menu.addItem(.separator())
        command(menu, "crop", "Crop to Selection")
        command(menu, "uncrop", "Uncrop")
        command(menu, "cutArea", "Cut Selected Area")
        command(menu, "imprint", "Imprint Selection")
        command(menu, "resize", "Resize Image…")
        command(menu, "rotate", "Rotate Clockwise")
        command(menu, "rotateBack", "Rotate Counterclockwise")
        command(menu, "merge", "Merge Layers")
        command(menu, "rasterize", "Rasterize Image…", "r", [.command, .shift])
        menu.addItem(.separator())
        command(menu, "read", "Recognize Text or QR Code", "o")
        command(menu, "blur", "Blur Selection")
        command(menu, "erase", "Erase Selection")
        command(menu, "blurText", "Blur Text Only")
        command(menu, "eraseText", "Erase Text Only")
        command(menu, "cutout", "Remove Background")
        command(menu, "backdrop", "Backdrop…")
    }

    private func addTools(to menu: NSMenu) {
        command(menu, "tool.select", "Select")
        command(menu, "tool.arrow", "Arrow")
        command(menu, "tool.text", "Text")
        command(menu, "tool.ruler", "Ruler")
        command(menu, "tool.rect", "Rectangle")
        command(menu, "backdrop", "Backdrop…")
        command(menu, "tool.pen", "Freehand")
        command(menu, "tool.magnify", "Magnifier")
        command(menu, "tool.blur", "Blur or Erase")
        command(menu, "tool.highlight", "Highlighter")
        command(menu, "tool.spotlight", "Spotlight")
        command(menu, "tool.counter", "Counter")
        command(menu, "tool.oval", "Oval")
        command(menu, "tool.line", "Line")
        menu.addItem(.separator())
        command(menu, "snap", "Toggle Snapping")
        command(menu, "similar", "Toggle Snapping to Similar Objects Only")
    }

    private func submenu(_ title: String, in parent: NSMenu) -> NSMenu {
        let menu = NSMenu(title: title)
        parent.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
        return menu
    }

    @discardableResult
    private func command(
        _ menu: NSMenu, _ id: String, _ title: String, _ key: String = "",
        _ modifiers: NSEvent.ModifierFlags = .command
    ) -> NSMenuItem {
        let equivalent = modifiers.contains(.shift) ? key.uppercased() : key
        let item = menu.addItem(withTitle: title, action: #selector(run(_:)), keyEquivalent: equivalent)
        item.keyEquivalentModifierMask = modifiers
        item.representedObject = id
        item.target = self
        return item
    }

    @discardableResult
    private func appCommand(
        _ menu: NSMenu, _ id: String, _ title: String, _ key: String = "",
        _ modifiers: NSEvent.ModifierFlags = .command
    ) -> NSMenuItem {
        let item = command(menu, id, title, key, modifiers)
        item.action = #selector(runApp(_:))
        return item
    }

    private func global(_ menu: NSMenu, _ id: String, _ title: String, _ symbol: String) {
        let item = appCommand(menu, id, title)
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        shortcuts.append((item, id, title))
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu.title == "Recent Captures" {
            menu.removeAllItems()
            let pages = recent()
            if pages.isEmpty {
                menu.addItem(withTitle: "No recent captures", action: nil, keyEquivalent: "")
            }
            for (index, doc) in pages.enumerated() {
                let size = doc.page.crop.size
                let title = "\(index + 1)    \(Int(size.width)) × \(Int(size.height))"
                let row = appCommand(menu, "recent.\(index)", title)
                row.image = doc.menuThumbnail()
            }
        }
        updateLabels(in: menu)
    }

    // Carbon already handles these shortcuts. Display them without registering local equivalents.
    private func updateLabels(in menu: NSMenu? = nil) {
        let seconds = min(60, max(1, UserDefaults.standard.integer(forKey: "delay")))
        for (item, id, title) in shortcuts where menu == nil || item.menu === menu {
            let label = Hotkeys.shared.label(id)
            let name = id == "delay" ? "\(title) (\(seconds)s)" : title
            let text = label.isEmpty ? name : name + "    " + label
            if item.title != text { item.title = text }
        }
    }

    private var activeFocus: (responder: NSResponder?, document: Document?) {
        let (window, document) = focus()
        guard let window, window.attachedSheet == nil else { return (nil, nil) }
        return (window.firstResponder, window.isSheet ? nil : document)
    }

    // A nil target can search the main window after the key window, reaching a background canvas.
    private func editTarget(for item: NSMenuItem) -> NSView? {
        guard let target = activeFocus.responder as? NSView, let selector = item.action,
            target.responds(to: selector)
        else { return nil }
        return target
    }

    private func forward(_ item: NSMenuItem) {
        guard let selector = item.action, let target = editTarget(for: item) else { return }
        NSApp.sendAction(selector, to: target, from: item)
    }

    @objc private func cut(_ sender: NSMenuItem) { forward(sender) }
    @objc private func copy(_ sender: NSMenuItem) { forward(sender) }
    @objc private func paste(_ sender: NSMenuItem) { forward(sender) }
    @objc private func selectAll(_ sender: NSMenuItem) { forward(sender) }

    private func editorAction(for item: NSMenuItem) -> (() -> Void)? {
        guard let id = item.representedObject as? String else { return nil }
        let (responder, document) = activeFocus
        if id == "undo" || id == "redo" {
            let undo = id == "undo"
            let text = responder as? NSText
            let manager = text?.undoManager
            let title = undo ? manager?.undoMenuItemTitle ?? "Undo" : manager?.redoMenuItemTitle ?? "Redo"
            if item.title != title { item.title = title }
            if text != nil {
                guard let manager, undo ? manager.canUndo : manager.canRedo else { return nil }
                return { undo ? manager.undo() : manager.redo() }
            }
            guard let document, undo ? document.canUndo : document.canRedo else { return nil }
        }
        guard document != nil else { return nil }
        return { self.action(id) }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(runApp(_:)):
            if item.representedObject as? String == "show" { return !recent().isEmpty }
            return true
        case #selector(run(_:)): return editorAction(for: item) != nil
        default:
            guard let target = editTarget(for: item) else { return false }
            return (target as? NSMenuItemValidation)?.validateMenuItem(item) ?? true
        }
    }

    @objc private func runApp(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { action(id) }
    }

    @objc private func run(_ sender: NSMenuItem) { editorAction(for: sender)?() }
}
