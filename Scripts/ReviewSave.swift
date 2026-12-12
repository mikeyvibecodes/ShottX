import AppKit
import ImageIO
import UniformTypeIdentifiers

@testable import Shottx

/// Standalone native save panels. All actions go directly to this process's panel.
@main @MainActor
struct ReviewSave {
    private struct Failure: Error {
        let step: String
        init(_ step: String) { self.step = step }
    }

    private static var display: NSNumber? {
        DisplayPlacement.requestedScreen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
    }

    static func main() {
        let app = NSApplication.shared
        guard Bundle.main.bundleIdentifier == nil, ProcessInfo.processInfo.processName.lowercased() != "shottx",
            DisplayPlacement.constrained, CommandLine.arguments.contains("--ui-test"),
            let screen = display
        else {
            print("FAIL standalone process on requested display required")
            exit(2)
        }
        app.setActivationPolicy(.regular)
        DispatchQueue.global().asyncAfter(deadline: .now() + 35) {
            print("FAIL save walkthrough timed out")
            exit(1)
        }
        Task {
            do { try await review(screen) } catch {
                print("FAIL", (error as? Failure)?.step ?? "temporary export")
                exit(1)
            }
            print("PASS cancellation and separate writer checks")
            fflush(stdout)
            app.terminate(nil)
        }
        app.run()
    }

    private static func fixture(_ color: NSColor) throws -> CGImage {
        let rect = CGRect(x: 0, y: 0, width: 160, height: 96)
        guard
            let image = Raster.render(
                size: rect.size,
                draw: { context in
                    context.setFillColor(color.cgColor)
                    context.fill(rect)
                })
        else { throw Failure("generated image") }
        return image
    }

    private static func review(_ screen: NSNumber) async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "ReviewSave-\(UUID())", directoryHint: .isDirectory)
        try files.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }

        let stem = UUID().uuidString
        let defaults = UserDefaults.standard
        defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain)
        defaults.setVolatileDomain(
            [
                Export.Key.folder: folder.path, Export.Key.template: stem, Export.Key.format: "png",
                Export.Key.quality: 0.9, Export.Key.downscale: false,
            ], forName: UserDefaults.argumentDomain)
        guard Export.folder.path == folder.path, Export.Settings().template == stem else {
            throw Failure("isolated save settings")
        }

        let before = try fixture(.systemTeal)
        let after = try fixture(.systemOrange)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 640), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.title = "Save Review"
        defer { window.orderOut(nil) }
        DisplayPlacement.center(window, force: true)
        guard display == screen, DisplayPlacement.isOnRequestedScreen(window) else { throw Failure("display") }
        NSApp.activate(ignoringOtherApps: true)
        DisplayPlacement.present(window)

        func wait(_ step: String, allowing panel: NSSavePanel? = nil, until ready: () -> Bool) async throws {
            for _ in 0..<160 {
                guard display == screen, window.isVisible, DisplayPlacement.isOnRequestedScreen(window),
                    NSApp.windows.filter(\.isVisible).allSatisfy({ candidate in
                        candidate === window
                            || (candidate === panel && DisplayPlacement.isOnRequestedScreen(candidate))
                    })
                else { throw Failure("unexpected window or display") }
                if ready() { return }
                try await Task.sleep(for: .milliseconds(40))
            }
            throw Failure(step)
        }

        func focused() -> Bool {
            NSApp.isActive && NSApp.keyWindow === window && window.attachedSheet == nil && window.alphaValue == 1
        }

        func inFixtureFolder(_ panel: NSSavePanel) -> Bool {
            guard let directory = panel.directoryURL, directory.isFileURL else { return false }
            return directory.resolvingSymlinksInPath().path == folder.path
        }

        try await wait("host focus", until: focused)

        for gif in [false, true] {
            let name = gif ? "Comparison.gif" : stem + ".png"
            let step = gif ? "GIF" : "Save As"
            var notifications: [String] = []
            var edited = false
            var finished = false
            let save = Task { @MainActor in
                defer { finished = true }
                if gif {
                    let result = try await Export.saveGIF(before: before, after: after, window: window)
                    guard result == nil else { throw Failure("GIF cancellation") }
                } else {
                    do {
                        try await Output.perform(
                            "saveAs", image: before, scale: 1, source: "Review", currentEditor: { nil },
                            edit: { _ in edited = true }, notify: { notifications.append($0) })
                        throw Failure("Save As reported success on cancel")
                    } catch is CancellationError {}
                }
            }
            defer { save.cancel() }
            let panel = try await findPanel(window, sheet: gif, screen: screen)
            try await wait("initial save destination", allowing: panel) {
                inFixtureFolder(panel) && panel.nameFieldStringValue == name
            }
            panel.cancel(nil)
            try await wait("save panel dismissal", allowing: panel) {
                finished && !panel.isVisible && focused()
            }
            try await save.value
            guard !edited, notifications.isEmpty,
                try files.contentsOfDirectory(atPath: folder.path).isEmpty
            else { throw Failure("cancel wrote a file, notified or edited") }
            print("PASS", step, "native cancel without edits, success notices or files")

            // A remote macOS save panel may ignore synthetic confirmation.
            // Exercise the actual writers separately with a unique, private URL.
            let url = folder.appending(path: stem + (gif ? ".gif" : ".png"), directoryHint: .notDirectory)
            let selection = try Export.Selection(validating: url)
            if gif {
                try await Export.writeGIF(before: before, after: after, to: selection)
            } else {
                try await Export.writeSelection(before, to: selection, quality: 0.9)
            }
            guard try files.contentsOfDirectory(atPath: folder.path) == [url.lastPathComponent] else {
                throw Failure("unexpected writer output")
            }
            try readback(url, type: gif ? .gif : .png, frames: gif ? 2 : 1)
            try files.removeItem(at: url)
            print(gif ? "PASS direct GIF writer and two decoded frames" : "PASS direct PNG writer and decode")
        }
        print("UNVERIFIED native Save confirmation")
    }

    private static func findPanel(_ host: NSWindow, sheet: Bool, screen: NSNumber) async throws -> NSSavePanel {
        for _ in 0..<160 {
            let others = NSApp.windows.filter { $0 !== host && $0.isVisible }
            guard display == screen, NSApp.isActive, host.isVisible, DisplayPlacement.isOnRequestedScreen(host),
                others.count <= 1
            else { throw Failure("lost focus or display") }
            if let candidate = others.first {
                guard let panel = candidate as? NSSavePanel, !(panel is NSOpenPanel),
                    DisplayPlacement.isOnRequestedScreen(panel), panel.attachedSheet == nil,
                    sheet
                        ? host.attachedSheet === panel && panel.sheetParent === host
                        : host.attachedSheet == nil && panel.sheetParent == nil
                else { throw Failure("unexpected save window") }
                if NSApp.keyWindow === panel, panel.isKeyWindow, panel.alphaValue == 1 { return panel }
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw Failure("save panel focus")
    }

    private static func readback(_ url: URL, type: UTType, frames: Int) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            CGImageSourceGetType(source) as String? == type.identifier, CGImageSourceGetCount(source) == frames
        else { throw Failure("export type or frame count") }
        for index in 0..<frames {
            guard let image = CGImageSourceCreateImageAtIndex(source, index, nil),
                image.width == 160, image.height == 96
            else { throw Failure("export frame decode") }
            let sample = PixelMap(image).color(at: image.pixels.middle)
            let difference = sample.blueComponent - sample.redComponent
            guard index == 0 ? difference > 0.1 : difference < -0.1 else {
                throw Failure("wrong export pixels or frame order")
            }
        }
    }
}
