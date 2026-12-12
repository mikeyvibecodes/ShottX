// Link like WindowReview and launch the standalone executable with --built-in --ui-test.
import AppKit

@testable import Shottx

@main @MainActor
struct ReviewLibrary {
    private struct Failure: Error {
        let step: String
        init(_ step: String) { self.step = step }
    }

    static func main() {
        let app = NSApplication.shared
        guard DisplayPlacement.requestedScreen != nil,
            CommandLine.arguments.contains("--ui-test"), Bundle.main.bundleIdentifier == nil,
            ProcessInfo.processInfo.processName.lowercased() != "shottx"
        else {
            print("FAIL run standalone with --ui-test and --built-in or --external")
            exit(2)
        }
        app.setActivationPolicy(.regular)
        Task { @MainActor in
            do {
                try await review()
                print("PASS Library review")
                fflush(stdout)
                app.terminate(nil)
            } catch {
                print("FAIL Library", (error as? Failure)?.step ?? "temporary fixture I/O")
                exit(1)
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 30) {
            print("FAIL Library timed out")
            exit(1)
        }
        app.run()
    }

    private static func wait(_ step: String, until ready: () -> Bool) async throws {
        for _ in 0..<100 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw Failure(step)
    }

    private static func review() async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "Library-\(UUID())", directoryHint: .isDirectory)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }

        // The search target must never be the default newest image.
        let target = folder.appending(path: "Ruby.png")
        let newest = folder.appending(path: "Lime.png")
        for (index, url) in [target.standardizedFileURL, newest.standardizedFileURL].enumerated() {
            let rect = CGRect(x: 0, y: 0, width: 160, height: 96)
            guard
                let image = Raster.render(
                    size: rect.size,
                    draw: { context in
                        context.setFillColor((index == 0 ? NSColor.systemRed : .systemGreen).cgColor)
                        context.fill(rect)
                    })
            else { throw Failure("render fixture") }
            try Export.png(image).write(to: url, options: .withoutOverwriting)
            let date = Date(timeIntervalSince1970: 1_700_000_000 + Double(index))
            try files.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }

        // @AppStorage writes to this command-line executable's own defaults domain.
        let defaults = UserDefaults.standard
        let original = defaults.object(forKey: "library.list")
        defer { defaults.set(original, forKey: "library.list") }
        var opened: [URL] = []
        Library.show(folder: folder) { opened.append($0.standardizedFileURL) }
        guard let window = NSApp.windows.first(where: { $0.representedURL == folder })
        else { throw Failure("fixture window") }
        defer { window.close() }
        func ready() -> Bool {
            window.isKeyWindow && window.isVisible && window.alphaValue == 1
                && window.attachedSheet == nil && DisplayPlacement.isOnRequestedScreen(window)
        }
        try await wait("selected display window", until: ready)

        // Read the local model only as an assertion. All actions are routed through
        // the actual native window. The test host has no system accessibility grant.
        guard let delegate = window.delegate,
            let model = Mirror(reflecting: delegate)
                .children.first(where: { $0.label == "model" })?.value as? LibraryModel,
            model.folder == folder
        else { throw Failure("local library model") }

        func click(_ x: CGFloat, _ y: CGFloat) throws {
            guard ready(), let view = window.contentView, view.bounds.width == 380 else {
                throw Failure("compact layout")
            }
            let point = CGPoint(x: x, y: view.bounds.maxY - y)
            for type in [NSEvent.EventType.leftMouseUp, .leftMouseDown] {
                guard
                    let event = NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
                else { throw Failure("local mouse event") }
                // TextKit and segmented controls may start nested tracking loops.
                if type == .leftMouseUp { NSApp.postEvent(event, atStart: true) } else { window.sendEvent(event) }
            }
        }
        func key(_ text: String, _ code: UInt16) throws {
            guard ready(),
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false,
                    keyCode: code)
            else { throw Failure("local key event") }
            window.sendEvent(event)
        }
        func search(_ query: String, count: Int) async throws {
            try await Task.sleep(for: .milliseconds(180))
            try click(94, 51)
            try await wait("search focus") { (window.firstResponder as? NSTextView)?.string == "" }
            guard let input = window.firstResponder as? NSTextView, input.string.isEmpty
            else { throw Failure("empty search field") }
            input.insertText(query, replacementRange: input.selectedRange())
            try await wait("search for " + query) { model.visible.count == count && model.query == query }
            try await Task.sleep(for: .milliseconds(200))
        }

        try await wait("two generated images") { model.visible.count == 2 && model.query.isEmpty }
        try await Task.sleep(for: .milliseconds(250))
        try await search("ruby", count: 1)
        try key("\r", 36)
        try await Task.sleep(for: .milliseconds(350))
        try await wait("Return from search") { !opened.isEmpty }
        guard opened == [target.standardizedFileURL] else { throw Failure("Return expected Ruby.png once") }
        print("PASS filtered Return opened Ruby.png")

        try key("\u{1b}", 53)
        try await wait("Escape restores both images") { model.visible.count == 2 && model.query.isEmpty }
        try await search("missing", count: 0)
        try key("\r", 36)
        try click(354, 51)
        try await wait("clear empty results") {
            model.visible.count == 2 && model.query.isEmpty && (window.firstResponder as? NSTextView)?.string == ""
        }
        guard opened == [target.standardizedFileURL] else { throw Failure("unexpected open during cancellation") }
        print("PASS Escape, no-match Return and Clear Search")

        let initialList = defaults.bool(forKey: "library.list")
        for list in [!initialList, initialList] {
            let name = list ? "List" : "Grid"
            try click(list ? 47 : 22, 20)
            try await wait(name + " layout") {
                defaults.bool(forKey: "library.list") == list
            }
            print("PASS", name, "mode")
        }
        try await search("lime", count: 1)
        try key("\r", 36)
        try await wait("Return after mode switches") { opened.count > 1 }
        guard opened == [target.standardizedFileURL, newest.standardizedFileURL] else {
            throw Failure("expected Lime.png once after switching")
        }
        print("PASS filtered Return opened Lime.png after switching modes")
    }
}
