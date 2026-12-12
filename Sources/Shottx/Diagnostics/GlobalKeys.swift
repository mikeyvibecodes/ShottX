import AppKit

extension Application {
    func checkGlobalKeys() async -> String {
        guard DisplayPlacement.constrained, CGPreflightPostEventAccess() else {
            return "SKIP live shortcuts require --built-in or --external and event posting access"
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 410, height: 116),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Shottx • Shortcut test"
        window.isReleasedWhenClosed = false
        let text = NSTextField(labelWithString: "Checking 14 global shortcuts…")
        text.font = .systemFont(ofSize: 18, weight: .medium)
        text.alignment = .center
        text.frame = NSRect(x: 0, y: 45, width: 410, height: 28)
        window.contentView?.addSubview(text)
        NSApp.activate(ignoringOtherApps: true)
        DisplayPlacement.present(window)
        defer { window.close() }
        try? await Task.sleep(for: .milliseconds(450))
        guard window.isKeyWindow, window.isVisible, window.alphaValue == 1,
            DisplayPlacement.isOnRequestedScreen(window)
        else {
            return "FAIL shortcut fixture unavailable"
        }
        return await Hotkeys.shared.checkDefaults(live: true)
    }
}
