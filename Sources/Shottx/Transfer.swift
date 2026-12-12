import AppKit
import ImageIO
import UniformTypeIdentifiers

@MainActor
func readPasteboard(_ board: NSPasteboard) -> CGImage? {
    for type in [NSPasteboard.PasteboardType.png, .tiff] {
        if let data = board.data(forType: type), let image = decodeImage(data) { return image }
    }
    let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
    guard let urls = board.readObjects(forClasses: [NSURL.self], options: options) as? [URL] else { return nil }
    for url in urls where url.isFileURL {
        if let image = Raster.read(url) { return image }
    }
    return nil
}

private func decodeImage(_ data: Data) -> CGImage? {
    if let source = CGImageSourceCreateWithData(data as CFData, nil), let image = Raster.decode(source) {
        return image
    }
    return LongPNG.decode(data)

}

@MainActor
func putImage(_ image: CGImage, on board: NSPasteboard = .general) async throws {
    try Task.checkCancellation()
    let copy = ClipboardWrite(board)
    try await copy.write(TransferPNG.prepare(image))
}

// Reserve a turn before starting an asynchronous copy, without taking ownership
// of the pasteboard until we have a complete representation to publish.
@MainActor
final class ClipboardWrite {
    private static let latest = NSMapTable<NSPasteboard, ClipboardWrite>.weakToWeakObjects()
    private let board: NSPasteboard
    private let changeCount: Int

    init(_ board: NSPasteboard = .general) {
        self.board = board
        changeCount = board.changeCount
        Self.latest.setObject(self, forKey: board)
    }

    var isCurrent: Bool {
        Self.latest.object(forKey: board) === self && board.changeCount == changeCount
    }

    func claim() throws -> NSPasteboard {
        try Task.checkCancellation()
        guard isCurrent else { throw CancellationError() }
        board.clearContents()
        return board
    }

    func write(_ png: TransferPNG) async throws {
        let data = try await png.data()
        guard try claim().setData(data, forType: .png) else { throw CocoaError(.fileWriteUnknown) }
    }
}

// A drag can be read both as a file promise and as public.png. Encode once,
// starting immediately, and share in-flight work for the same immutable snapshot.
final class TransferPNG: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    @MainActor private static var pending: [ObjectIdentifier: TransferPNG] = [:]

    @MainActor static func prepare(_ image: CGImage) -> TransferPNG {
        let key = ObjectIdentifier(image)
        if let png = pending[key] { return png }
        let png = TransferPNG {
            // Keep the image alive until its identity is removed from the table.
            defer { DispatchQueue.main.async { pending[ObjectIdentifier(image)] = nil } }
            return try Export.png(image)
        }
        pending[key] = png
        return png
    }

    // All access to result is serialized behind the initial encode on this queue.
    private let queue = DispatchQueue(label: "app.shottx.transfer.png", qos: .userInitiated)
    private var result: Result<Data, Error> = .failure(CocoaError(.fileWriteUnknown))

    init(encode: @escaping @Sendable () throws -> Data) {
        super.init()
        queue.async { [self] in result = Result(catching: encode) }
    }

    func data() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in continuation.resume(with: result) }
        }
    }

    // Only synchronous AppKit consumers may need to wait for the remaining encode.
    func promisedData() throws -> Data {
        try queue.sync { try result.get() }
    }

    func pasteboard(
        _ pasteboard: NSPasteboard?, item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {
        guard type == .png, let bytes = try? promisedData() else { return }
        item.setData(bytes, forType: type)
    }
}

@MainActor
final class DragHandle: NSView {
    private static let size = NSSize(width: 30, height: 30)
    private let image: () -> CGImage?
    private var start: NSPoint?
    private weak var movementLockedWindow: NSWindow?
    private let symbol = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)?
        .withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
                .applying(.init(paletteColors: [.labelColor])))

    init(image: @escaping () -> CGImage?) {
        self.image = image
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        toolTip = "Drag a PNG to Finder or another app"
        setAccessibilityElement(true)
        setAccessibilityRole(.handle)
        setAccessibilityLabel("Drag to export PNG")
        setAccessibilityHelp(toolTip)
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited],
                owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }
    override var intrinsicContentSize: NSSize { Self.size }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let symbol else { return }
        let origin = NSPoint(x: bounds.midX - symbol.size.width / 2, y: bounds.midY - symbol.size.height / 2)
        symbol.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1)
        NSColor.secondaryLabelColor.setFill()
        for column in [-14, -10, 10, 14] {
            for row in [-5, 0, 5] {
                let dot = CGRect(
                    x: bounds.midX + CGFloat(column) - 1, y: bounds.midY + CGFloat(row) - 1,
                    width: 2, height: 2)
                NSBezierPath(ovalIn: dot).fill()
            }
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    // The window server can start moving a unified title bar before AppKit
    // delivers mouseDown. Disable that behavior only over the PNG handle.
    override func mouseEntered(with event: NSEvent) {
        guard let window, window.isMovable else { return }
        movementLockedWindow = window
        window.isMovable = false
    }

    private func restoreMovement() {
        movementLockedWindow?.isMovable = true
        movementLockedWindow = nil
    }

    override func mouseExited(with event: NSEvent) { restoreMovement() }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        restoreMovement()
        super.viewWillMove(toWindow: newWindow)
    }

    override func mouseDown(with event: NSEvent) { start = event.locationInWindow }
    override func mouseUp(with event: NSEvent) { start = nil }

    override func mouseDragged(with event: NSEvent) {
        let location = event.locationInWindow
        guard let start, hypot(location.x - start.x, location.y - start.y) >= 4 else { return }
        self.start = nil
        guard let snapshot = image() else { return }

        let promise = EditorPNGPromise(TransferPNG.prepare(snapshot))
        let item = NSDraggingItem(pasteboardWriter: promise)
        let width = CGFloat(snapshot.width), height = CGFloat(snapshot.height)
        let scale = min(160 / width, 120 / height)
        let size = NSSize(width: max(1, width * scale), height: max(1, height * scale))
        let point = convert(location, from: nil)
        let frame = NSRect(
            x: point.x - size.width / 2, y: point.y - size.height / 2,
            width: size.width, height: size.height)
        item.setDraggingFrame(frame, contents: NSImage(cgImage: snapshot, size: size))
        beginDraggingSession(with: [item], event: event, source: promise)
    }
}

// Both representations own the same PNG, independent of the editor's lifetime.
final class EditorPNGPromise: NSFilePromiseProvider, NSFilePromiseProviderDelegate, NSDraggingSource {
    private static let queue = OperationQueue()

    // AppKit schedules accepted file promises here. The operation stays on
    // this queue until both encoding and the exclusive write have returned.
    static var hasPendingWrites: Bool { queue.operationCount > 0 }
    private let png: TransferPNG
    private let filename = Export.filename(Export.Settings().template, app: "Shottx") + ".png"

    private let tiffSource: CGImage?
    private let didSave: (@MainActor @Sendable () -> Void)?

    init(_ png: TransferPNG, tiffSource: CGImage? = nil, didSave: (@MainActor @Sendable () -> Void)? = nil) {
        self.png = png
        self.tiffSource = tiffSource
        self.didSave = didSave
        super.init()
        fileType = UTType.png.identifier
        delegate = self
    }

    // Advertise both representations when AppKit creates the drag, without
    // asking for PNG bytes on the mouse event's call stack.
    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + (tiffSource == nil ? [.png] : [.png, .tiff])
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        guard type == .tiff, let tiffSource else { return super.pasteboardPropertyList(forType: type) }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.tiff.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, tiffSource, nil)
        return CGImageDestinationFinalize(destination) ? data : nil
    }

    override func writingOptions(
        forType type: NSPasteboard.PasteboardType,
        pasteboard: NSPasteboard
    ) -> NSPasteboard.WritingOptions {
        type == .png ? .promised : super.writingOptions(forType: type, pasteboard: pasteboard)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext)
        -> NSDragOperation
    {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        offerPNG(on: session.draggingPasteboard)
    }

    // NSFilePromiseProvider handles only its own deferred types. Add the PNG
    // provider to the same item without replacing AppKit's file promise.
    @MainActor func offerPNG(on board: NSPasteboard) {
        board.pasteboardItems?.first?.setDataProvider(png, forTypes: [.png])
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        filename
    }

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { Self.queue }

    func filePromiseProvider(
        _ provider: NSFilePromiseProvider, writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        do {
            try png.promisedData().write(to: url, options: .withoutOverwriting)
            completionHandler(nil)
            if let didSave { Task { @MainActor in didSave() } }
        } catch {
            completionHandler(error)
        }
    }
}
