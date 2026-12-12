import AppKit
import ImageIO
import UniformTypeIdentifiers

@testable import Shottx

/// AppKit allocates file promise destinations on a drag pasteboard. Use the
/// actual session, allow only local drops and deliver to a new temporary folder.
@main @MainActor
final class ReviewDrag: NSView, NSDraggingSource {
    private var provider: EditorPNGPromise?
    private var receiver: NSFilePromiseReceiver?
    private var expected: Data?
    private let directory = FileManager.default.temporaryDirectory.appending(
        path: UUID().uuidString, directoryHint: .isDirectory)

    private func finish(_ failure: String? = nil) -> Never {
        try? FileManager.default.removeItem(at: directory)
        if let failure {
            print("FAIL " + failure)
            exit(1)
        }
        print("PASS AppKit drag delivered one PNG with matching bytes and six decoded pixels")
        exit(0)
    }

    override func mouseDown(with event: NSEvent) {
        guard provider == nil, let window, window.isKeyWindow, DisplayPlacement.isOnRequestedScreen(window),
            NSEvent.pressedMouseButtons == 0
        else { finish("Drag interrupted") }
        guard
            let image = Raster.render(
                size: CGSize(width: 3, height: 2),
                draw: { context in
                    context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
                    context.fill(CGRect(x: 0, y: 0, width: 2, height: 1))
                    context.setFillColor(red: 0, green: 1, blue: 0, alpha: 0.5)
                    context.fill(CGRect(x: 1, y: 1, width: 1, height: 1))
                    context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
                    context.fill(CGRect(x: 2, y: 1, width: 1, height: 1))
                })
        else { finish("Drag fixture") }
        expected = try? Export.png(image)
        let writer = EditorPNGPromise(TransferPNG.prepare(image))
        provider = writer
        let item = NSDraggingItem(pasteboardWriter: writer)
        item.setDraggingFrame(
            CGRect(x: 8, y: 8, width: 90, height: 60), contents: NSImage(cgImage: image, size: .zero))
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext)
        -> NSDragOperation
    {
        context == .withinApplication ? .copy : []
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        let board = session.draggingPasteboard
        provider?.offerPNG(on: board)
        guard let items = board.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver],
            items.count == 1, let item = items.first, item.fileTypes == [UTType.png.identifier]
        else { finish("Missing PNG file promise") }
        receiver = item
        item.receivePromisedFiles(atDestination: directory, options: [:], operationQueue: OperationQueue()) {
            [self] url, error in
            Task { @MainActor in
                guard error == nil else { finish("Receiving the promised file") }
                verify(url)
            }
        }
    }

    private func verify(_ url: URL) {
        guard url.deletingLastPathComponent().resolvingSymlinksInPath() == directory.resolvingSymlinksInPath(),
            receiver?.fileNames == [url.lastPathComponent],
            (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) == [url.lastPathComponent],
            let expected, (try? Data(contentsOf: url)) == expected,
            let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            CGImageSourceGetType(source) as String? == UTType.png.identifier,
            let image = Raster.decode(source), image.width == 3, image.height == 2
        else { finish("Promised filename, bytes or dimensions") }
        let map = PixelMap(image)
        let colors = (0..<6).map { index in
            PixelMap.format(map.color(at: CGPoint(x: index % 3, y: index / 3)), as: "HEX")
        }
        guard colors == ["#FF0000", "#FF0000", "#00000000", "#00000000", "#00FF0080", "#0000FF"]
        else { finish("Promised colors or transparency") }
        finish()
    }

    static func main() throws {
        let app = NSApplication.shared
        guard Bundle.main.bundleIdentifier == nil, CommandLine.arguments.contains("--ui-test"),
            let screen = DisplayPlacement.requestedScreen, NSEvent.pressedMouseButtons == 0
        else { exit(2) }
        app.setActivationPolicy(.regular)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 300, height: 120),
            styleMask: [.titled], backing: .buffered, defer: false, screen: screen)
        window.title = "Shottx • Temporary drag test"
        let view = ReviewDrag(frame: window.contentView!.bounds)
        try FileManager.default.createDirectory(at: view.directory, withIntermediateDirectories: false)
        window.contentView = view
        DisplayPlacement.center(window, force: true)
        Task { @MainActor in
            DisplayPlacement.present(window)
            app.activate(ignoringOtherApps: true)
            // Wait for the previous diagnostic to relinquish activation and
            // the placement observer to reveal this window before starting.
            var stableSamples = 0
            for _ in 0..<60 {
                try? await Task.sleep(for: .milliseconds(50))
                guard NSEvent.pressedMouseButtons == 0 else { view.finish("Pointer in use") }
                let ready =
                    app.isActive && window.isVisible && window.isKeyWindow && window.alphaValue == 1
                    && DisplayPlacement.isOnRequestedScreen(window)
                stableSamples = ready ? stableSamples + 1 : 0
                if stableSamples == 4 { break }
            }
            guard stableSamples == 4 else {
                view.finish("Drag fixture did not become ready. " + DisplayPlacement.describe(window))
            }
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
                guard
                    let e = NSEvent.mouseEvent(
                        with: type, location: CGPoint(x: type == .leftMouseDown ? 50 : 125, y: 50),
                        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
                else { view.finish("Drag events") }
                let delay = type == .leftMouseDown ? 0.0 : type == .leftMouseDragged ? 0.08 : 0.25
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { app.postEvent(e, atStart: false) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 7) {
            view.finish("Timed out awaiting AppKit file delivery")
        }
        app.run()
    }
}
