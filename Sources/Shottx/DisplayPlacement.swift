import AppKit

/// Global capture shortcuts follow the pointer. A diagnostic launch can instead
/// constrain windows to the laptop panel or to a single external monitor.
@MainActor
enum DisplayPlacement {
    private static let laptop = CommandLine.arguments.contains("--built-in")
    private static let external = CommandLine.arguments.contains("--external")
    static let constrained = laptop || external

    // Pin a diagnostic run to the original display even when the lid opens.
    // Refuse ambiguous external displays and never fall back to another screen.
    private static func identifier(_ screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    private static let requestedID: CGDirectDisplayID? = {
        guard laptop != external else { return nil }
        let matches = NSScreen.screens.compactMap { identifier($0) }.filter {
            (CGDisplayIsBuiltin($0) != 0) == laptop
        }
        return matches.count == 1 ? matches.first : nil
    }()

    static var requestedScreen: NSScreen? {
        guard let requestedID else { return nil }
        return NSScreen.screens.first { identifier($0) == requestedID }
    }

    static var destination: NSScreen? {
        if constrained { return requestedScreen }
        return NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
    }

    // AppKit can replace NSScreen instances when activation changes the menu bar.
    static func isOnRequestedScreen(_ window: NSWindow) -> Bool {
        guard let panel = requestedScreen, let screen = window.screen else { return false }
        return identifier(panel) == identifier(screen) && panel.frame.contains(window.frame)
    }

    /// A Space change on activation can move a new window to the main display.
    /// For a constrained run, verify placement after activation before revealing it.
    static func present(_ window: NSWindow, activate: Bool = true) {
        if constrained {
            window.alphaValue = 0
            let center = NotificationCenter.default
            center.removeObserver(placement, name: NSWindow.didChangeScreenNotification, object: window)
            center.addObserver(
                placement, selector: #selector(PlacementObserver.changed(_:)),
                name: NSWindow.didChangeScreenNotification, object: window)
        }
        center(window)
        if activate {
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFrontRegardless()
        }
        guard constrained else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak window] in
            guard let window, window.isVisible else { return }
            center(window)
            guard isOnRequestedScreen(window) else {
                print("Placement failed", describe(window))
                window.orderOut(nil)
                return
            }
            window.alphaValue = 1
        }
    }

    private static let placement = PlacementObserver()

    @MainActor private final class PlacementObserver: NSObject {
        @objc func changed(_ note: Notification) {
            guard let window = note.object as? NSWindow, window.isVisible, !isOnRequestedScreen(window) else {
                return
            }
            guard requestedScreen != nil else {
                window.orderOut(nil)
                return
            }
            center(window)
        }
    }

    static func describe(_ window: NSWindow) -> String {
        "\(window.title) frame \(window.frame) on \(window.screen?.localizedName ?? "none"), active \(NSApp.isActive), key \(window.isKeyWindow), visible \(window.isVisible), alpha \(window.alphaValue)"
    }

    static func center(_ window: NSWindow, force: Bool = false) {
        guard let screen = destination, force || !screen.frame.contains(window.frame) else { return }
        let area = screen.visibleFrame
        let size = window.frame.size
        window.setFrameOrigin(CGPoint(x: floor(area.midX - size.width / 2), y: floor(area.midY - size.height / 2)))
    }
}

/// Frozen and legacy selection panels describe one particular display. AppKit
/// may propose the active display's coordinates when ordering a borderless panel.
@MainActor
class SelectionPanel: NSPanel {
    let displayFrame: NSRect
    override var canBecomeKey: Bool { true }

    init(on screen: NSScreen) {
        displayFrame = screen.frame
        super.init(
            contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
            defer: false)
        NotificationCenter.default.addObserver(
            self, selector: #selector(restoreDisplay),
            name: NSWindow.didMoveNotification, object: self)
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { displayFrame }

    @objc private func restoreDisplay() {
        guard frame != displayFrame else { return }
        setFrame(displayFrame, display: false)
    }
}
