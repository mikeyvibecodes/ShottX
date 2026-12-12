import AppKit

@MainActor
enum Output {
    static let pendingExports = PendingExports()

    static func perform(
        _ action: String, image: CGImage, scale: CGFloat, source: String,
        keepPreview: Bool = false, currentEditor: @escaping @MainActor () -> Editor?,
        edit: @escaping (CGImage) -> Void, notify: @escaping (String) -> Void
    ) async throws {
        try Task.checkCancellation()
        switch action {
        case "edit":
            edit(image)
        case "copy":
            let copy = EditorClipboard.general.copyImage(image)
            try await withTaskCancellationHandler {
                try await copy.value
            } onCancel: {
                copy.cancel()
            }
            notify("Image copied")
        case "save":
            _ = try await Export.save(image, scale: scale, app: source)
            notify("Image saved")
        case "saveAs":
            NSApp.activate()
            guard try await Export.saveAs(image, scale: scale, app: source) != nil else {
                throw CancellationError()
            }
            notify("Image saved")
        case "ocr", "read":
            let copy = ClipboardWrite()
            let defaults = UserDefaults.standard
            let text = try await Recognition.read(
                image, language: defaults.string(forKey: "language") ?? "",
                joinLines: defaults.bool(forKey: "joinLines"))
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Failure.noText
            }
            try copyText(text, for: copy)
            notify("Text copied")
        case "print":
            if try printImage(image, scale: scale) { notify("Print job sent") }
        case "pin", "thumbnail":
            let thumbnail = action == "thumbnail"
            let autoHide = thumbnail && !keepPreview && UserDefaults.standard.bool(forKey: "autoHide")
            let panel = Floating.show(image, scale: scale, thumbnail: thumbnail, autoHide: autoHide) {
                selection, image, complete in
                performFloatingAction(
                    selection, editor: currentEditor(),
                    onError: { error in
                        showError(error)
                        complete(.failure(error))
                    }
                ) {
                    try await perform(
                        selection, image: image, scale: scale, source: source,
                        currentEditor: currentEditor, edit: edit, notify: notify)
                    complete(.success(()))
                }
            }
            guard panel != nil else { throw Failure.noDisplay }
            notify(thumbnail ? "Thumbnail shown" : "Image pinned")
        case "upload":
            let message = try await upload(
                profile: UploadService.Profile.active(), confirm: confirmUpload, recoverLink: offerCopyLink
            ) {
                approved in
                // Encode off the main actor and keep local filenames out of uploads.
                let data = try await TransferPNG.prepare(image).data()
                return try await UploadService.send(data, filename: UUID().uuidString + ".png", approved: approved)
            }
            notify(message)
        default:
            throw Failure.unsupported
        }
    }

    // A pin can outlive its original document. Protect the editor that is
    // open at click time, before Escape can race the asynchronous transfer.
    @discardableResult
    static func performFloatingAction(
        _ action: String, editor: Editor?, onError: @escaping @MainActor (Error) -> Void,
        perform: @escaping @MainActor () async throws -> Void
    ) -> Task<Void, Never> {
        let transfers = ["copy", "ocr", "read", "upload"].contains(action)
        let copied = transfers ? editor.map { $0.escapeActions.beginCopy(in: $0.doc) } : nil
        return pendingExports.start(action, onError: onError) {
            try await perform()
            copied?()
        }
    }

    private static func copyText(_ text: String, for copy: ClipboardWrite) throws {
        guard try copy.claim().setString(text, forType: .string) else { throw Failure.clipboard }
    }

    private static func confirmUpload(_ message: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Upload this screenshot?"
        alert.informativeText = message
        alert.addButton(withTitle: "Upload")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    private static func offerCopyLink() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Your upload link is ready"
        alert.informativeText =
            "The link wasn’t copied automatically. Replace the current clipboard contents with the link?"
        alert.addButton(withTitle: "Keep Clipboard")
        alert.addButton(withTitle: "Copy Link")
        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn
    }

    static func upload(
        profile: UploadService.Profile, confirm: (String) -> Bool,
        clipboard: @MainActor () -> ClipboardWrite = { ClipboardWrite() },
        recoverLink: @MainActor () -> Bool = { false },
        send: @MainActor (UploadService.Profile) async throws -> String
    ) async throws -> String {
        guard try confirm(profile.confirmationMessage()) else { throw CancellationError() }
        try Task.checkCancellation()
        let copy = profile.provider == .s3 && profile.link == .none ? nil : clipboard()
        let result = try await send(profile)
        try Task.checkCancellation()
        // The server may return no link, or a newer copy may have taken precedence.
        guard let copy, let url = URL(string: result, encodingInvalidCharacters: false),
            url.scheme?.lowercased() == "https", url.host()?.isEmpty == false
        else { return "Upload complete" }
        if copy.isCurrent, (try? copyText(result, for: copy)) != nil { return "Upload link copied" }
        try Task.checkCancellation()
        guard recoverLink() else { return "Upload complete" }
        try copyText(result, for: clipboard())
        return "Upload link copied"
    }

    static func printView(_ image: CGImage, scale: CGFloat) -> NSImageView {
        let density = scale.isFinite && scale > 0 ? scale : 1
        let size = NSSize(width: CGFloat(image.width) / density, height: CGFloat(image.height) / density)
        let view = NSImageView(frame: NSRect(origin: .zero, size: size))
        view.image = NSImage(cgImage: image, size: size)
        return view
    }

    private static func printImage(_ image: CGImage, scale: CGFloat) throws -> Bool {
        guard NSPrintOperation.current == nil else { throw Failure.printBusy }
        let operation = NSPrintOperation(view: printView(image, scale: scale))
        operation.jobTitle = "Screenshot"
        operation.showsPrintPanel = true
        operation.printInfo.horizontalPagination = .fit
        operation.printInfo.verticalPagination = .fit
        operation.printInfo.isHorizontallyCentered = true
        operation.printInfo.isVerticallyCentered = true
        NSApp.activate()
        if operation.run() { return true }
        guard operation.printInfo.jobDisposition == .cancel else { throw Failure.printFailed }
        return false
    }

    private enum Failure: LocalizedError {
        case noText, noDisplay, clipboard, printBusy, printFailed, unsupported

        var errorDescription: String? {
            switch self {
            case .noDisplay: return "Couldn’t display the image. Check your display and try again."
            case .noText: return "No text or codes found in the image."
            case .clipboard: return "Couldn’t copy to the clipboard."
            case .printBusy: return "Another print job is in progress."
            case .printFailed: return "Couldn’t print the screenshot."
            case .unsupported: return "This image action is unavailable."
            }
        }
    }
}
