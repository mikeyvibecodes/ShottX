import AppKit

@MainActor
enum LegacySelector {
    /// The shared picker leaves the desktop live when there is no frozen frame.
    /// Only the caller captures pixels, after the panels have been dismissed.
    static func pick() async -> CGRect? {
        guard !Task.isCancelled else { return nil }
        return await Selector.pickLive(screens: NSScreen.screens)
    }
}
