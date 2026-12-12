import AppKit

@MainActor
enum ShortcutNotice {
    static let key = "didReviewCaptureShortcuts"

    static func alert() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Avoid shortcut conflicts with Shottr"
        alert.informativeText = """
            Quit Shottr or disable overlapping global shortcuts before using Shottx. Otherwise a shortcut may open the wrong app or fail to register. Uninstalling Shottr is optional.

            Shottx defaults to ⇧⌘1 for Full Screen, ⇧⌘2 for Area Capture and ⌃⌥⌘O for Text/QR. Many editor shortcuts match Shottr. You can change global shortcuts in Settings → Hotkeys.
            """
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Review Hotkeys")
        return alert
    }

    static func reviewOnFirstLaunch(defaults: UserDefaults = .standard) -> Bool {
        guard !defaults.bool(forKey: key) else { return false }
        let dialog = alert()
        NSApp.activate(ignoringOtherApps: true)
        DisplayPlacement.center(dialog.window, force: true)
        let result = dialog.runModal()
        defaults.set(true, forKey: key)
        return result == .alertSecondButtonReturn
    }
}
