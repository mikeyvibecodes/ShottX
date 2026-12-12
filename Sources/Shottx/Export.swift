import AppKit
import Darwin
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

enum Export {
    enum Format: String {
        case auto, png, jpeg
    }

    private enum ExportError: LocalizedError {
        case unsupportedType, unsupportedGIFType, invalidTarget, targetChanged, gifTooLarge, render, encode

        var errorDescription: String? {
            switch self {
            case .unsupportedType: return "Use a PNG or JPEG filename extension."
            case .unsupportedGIFType: return "Use a GIF filename extension."
            case .invalidTarget: return "Choose a regular file or a new filename."
            case .targetChanged: return "The selected file changed or was removed. Choose where to save again."
            case .gifTooLarge: return "The combined GIF canvas is too large. Reduce the image dimensions."
            case .render: return "Couldn’t resize the image for export."
            case .encode: return "Couldn’t encode the image in the selected format."
            }
        }
    }

    enum Key {
        static let folder = "save.folder"
        static let format = "save.format"
        static let quality = "save.jpegQuality"
        static let downscale = "save.downscale"
        static let template = "save.template"
    }

    static let defaultTemplate = "Screenshot {date} at {time}"
    static let defaultQuality = 0.9

    static func clampedQuality(_ value: Double) -> Double {
        value.isFinite ? min(1, max(0.01, value)) : defaultQuality
    }

    // Read preferences once so the save panel and encoder agree even if preferences change.
    struct Settings: Sendable {
        let folder: URL
        let format: Format
        let quality: Double
        let downscale: Bool
        let template: String

        init(defaults: UserDefaults = .standard) {
            folder = destination(defaults.string(forKey: Key.folder) ?? "")
            format = Format(rawValue: defaults.string(forKey: Key.format) ?? "") ?? .auto
            let value = defaults.object(forKey: Key.quality) as? Double ?? defaultQuality
            quality = clampedQuality(value)
            downscale = defaults.bool(forKey: Key.downscale)
            template = defaults.string(forKey: Key.template) ?? defaultTemplate
        }

        fileprivate func prepare(_ image: CGImage, scale: CGFloat) async throws -> (CGImage, UTType) {
            try Task.checkCancellation()
            let output: CGImage
            if downscale, scale.isFinite, scale > 1 {
                let width = max(1, Int((CGFloat(image.width) / scale).rounded()))
                let height = max(1, Int((CGFloat(image.height) / scale).rounded()))
                output = try render(image, width: width, height: height, scaleToFit: true)
            } else {
                output = image
            }
            // JPEG cannot represent a 400,000-pixel scrolling capture.
            if max(output.width, output.height) > 65_000 { return (output, .png) }
            switch format {
            case .auto: return (output, prefersJPEG(output) ? .jpeg : .png)
            case .png: return (output, .png)
            case .jpeg: return (output, .jpeg)
            }
        }

        func save(_ image: CGImage, scale: CGFloat, app: String) async throws -> URL {
            let stem = filename(template, app: app)
            let (output, type) = try await prepare(image, scale: scale)
            let data = try encode([output], as: type, quality: quality)
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // An exclusive create handles races with other saves and with other processes.
            let ext = type == .png ? "png" : "jpg"
            var number = 1
            while true {
                let name = number == 1 ? stem : "\(stem) \(number)"
                let url = folder.appendingPathComponent("\(name).\(ext)", isDirectory: false)
                do {
                    try data.write(to: url, options: .withoutOverwriting)
                    return url
                } catch let error as NSError
                    where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError
                {
                    try Task.checkCancellation()
                    number += 1
                }
            }
        }
    }

    static func configuredFolder(_ path: String) -> URL? {
        path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : nil
    }

    fileprivate static func destination(_ path: String) -> URL {
        configuredFolder(path) ?? .desktopDirectory
    }

    static var folder: URL { Settings().folder }

    @MainActor private static var choosingFolder: Task<URL?, Never>?

    @MainActor static func selectFolder(startingAt folder: URL) async -> URL? {
        if let choosingFolder { return await choosingFolder.value }
        let task = Task<URL?, Never> {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.directoryURL = folder
            panel.prompt = "Choose"
            panel.message = "Choose a folder for Shottx screenshots"
            NSApp.activate()
            guard await panel.begin() == .OK else { return nil }
            return panel.url
        }
        choosingFolder = task
        defer { choosingFolder = nil }
        return await task.value
    }

    @MainActor static func save(_ image: CGImage, scale: CGFloat, app: String) async throws -> URL {
        if configuredFolder(UserDefaults.standard.string(forKey: Key.folder) ?? "") == nil {
            guard let url = await selectFolder(startingAt: folder) else { throw CancellationError() }
            UserDefaults.standard.set(url.path, forKey: Key.folder)
        }
        return try await Settings().save(image, scale: scale, app: app)
    }

    @MainActor
    static func saveAs(_ image: CGImage, scale: CGFloat, app: String) async throws -> URL? {
        let settings = Settings()
        let stem = filename(settings.template, app: app)
        let (output, type) = try await settings.prepare(image, scale: scale)
        let name = stem + (type == .png ? ".png" : ".jpg")
        let types: [UTType] =
            max(output.width, output.height) > 65_000
            ? [.png] : (type == .png ? [.png, .jpeg] : [.jpeg, .png])
        guard let selection = try await chooseFile(name: name, types: types, folder: settings.folder) else {
            return nil
        }
        try await writeSelection(output, to: selection, quality: settings.quality)
        return selection.url
    }

    @MainActor
    static func saveGIF(before: CGImage, after: CGImage, window: NSWindow) async throws -> URL? {
        guard
            let selection = try await chooseFile(
                name: "Comparison.gif", types: [.gif], folder: folder,
                window: window)
        else { return nil }
        try await writeGIF(before: before, after: after, to: selection)
        return selection.url
    }

    // Capture the proposed file during AppKit validation. Only an OK response for
    // that same URL authorizes using the snapshot, even if the path now exists.
    @MainActor
    private final class SaveDelegate: NSObject, NSOpenSavePanelDelegate {
        private(set) var selection: Selection?

        func panel(_ sender: Any, validate url: URL) throws {
            selection = try Selection(validating: url)
        }
    }

    @MainActor
    private static func chooseFile(
        name: String, types: [UTType], folder: URL,
        window: NSWindow? = nil
    ) async throws -> Selection? {
        try Task.checkCancellation()
        let panel = NSSavePanel()
        let delegate = SaveDelegate()
        panel.delegate = delegate
        panel.directoryURL = folder
        panel.canCreateDirectories = true
        panel.allowedContentTypes = types
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = name
        let response: NSApplication.ModalResponse
        if let window {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = await panel.begin()
        }
        guard response == .OK, let url = panel.url else { return nil }
        guard let selection = delegate.selection, selection.url == url else { throw ExportError.targetChanged }
        return selection
    }

    struct Selection: Sendable {
        let url: URL
        private let original: stat?
        private static let commitLock = NSLock()

        init(newFile url: URL) {
            self.url = url
            original = nil
        }

        init(validating url: URL) throws {
            self.url = url
            original = try Self.inspect(url.path)
        }

        private static var fileError: POSIXError {
            POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        private static func inspect(_ path: String, in directory: Int32 = AT_FDCWD) throws -> stat? {
            var info = stat()
            guard fstatat(directory, path, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { return nil }
                throw fileError
            }
            guard info.st_mode & S_IFMT == S_IFREG else { throw ExportError.invalidTarget }
            return info
        }

        fileprivate func write(_ data: Data) throws {
            try Task.checkCancellation()
            guard let original else {
                try data.write(to: url, options: .withoutOverwriting)
                return
            }

            // Stage all bytes before rechecking. Use the same directory descriptor
            // for the temporary file, the final no-follow lookup and the rename.
            let directory = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard directory >= 0 else { throw Self.fileError }
            defer { close(directory) }
            let name = url.lastPathComponent
            let temp = ".shottx-\(UUID().uuidString).tmp"
            let file = openat(directory, temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard file >= 0 else { throw Self.fileError }
            var committed = false
            defer { if !committed { unlinkat(directory, temp, 0) } }
            let output = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            try output.write(contentsOf: data)
            try output.close()

            // Two Shottx saves can have the same approval. Only one may commit.
            try Self.commitLock.withLock {
                try Task.checkCancellation()
                guard let current = try Self.inspect(name, in: directory),
                    current.st_dev == original.st_dev, current.st_ino == original.st_ino,
                    current.st_size == original.st_size,
                    current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
                    current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec,
                    current.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec,
                    current.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec
                else { throw ExportError.targetChanged }
                guard renameat(directory, temp, directory, name) == 0 else { throw Self.fileError }
                committed = true
            }
        }
    }

    static func writeSelection(_ image: CGImage, to url: URL, quality: Double, replacing: Bool = false) async throws
    {
        let selection = try replacing ? Selection(validating: url) : Selection(newFile: url)
        try await writeSelection(image, to: selection, quality: quality)
    }

    static func writeSelection(_ image: CGImage, to selection: Selection, quality: Double) async throws {
        try Task.checkCancellation()
        guard let type = UTType(filenameExtension: selection.url.pathExtension), type == .png || type == .jpeg
        else {
            throw ExportError.unsupportedType
        }
        try selection.write(encode([image], as: type, quality: quality))
    }

    static func png(_ image: CGImage) throws -> Data {
        try encode([image], as: .png)
    }

    static func gif(before: CGImage, after: CGImage, to url: URL) throws {
        try Selection(newFile: url).write(gifData(before: before, after: after))
    }

    nonisolated static func writeGIF(before: CGImage, after: CGImage, to selection: Selection) async throws {
        try Task.checkCancellation()
        guard UTType(filenameExtension: selection.url.pathExtension) == .gif else {
            throw ExportError.unsupportedGIFType
        }
        try selection.write(gifData(before: before, after: after))
    }

    private static func gifData(before: CGImage, after: CGImage) throws -> Data {
        let width = max(before.width, after.width)
        let height = max(before.height, after.height)
        // A tall and a wide capture can together exceed the editor's canvas limits.
        guard width <= 65_000, height <= 65_000, width * height <= 90_000_000 else {
            throw ExportError.gifTooLarge
        }
        let frames = try [before, after].map { image in
            if image.width == width && image.height == height { return image }
            return try render(image, width: width, height: height, scaleToFit: false)
        }
        return try encode(frames, as: .gif)
    }

    private static func encode(_ frames: [CGImage], as type: UTType, quality: Double = defaultQuality) throws
        -> Data
    {
        let data = NSMutableData()
        guard
            let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, frames.count, nil)
        else { throw ExportError.encode }
        var options: [CFString: Any] = [:]
        if type == .jpeg {
            options[kCGImageDestinationLossyCompressionQuality] = quality
        } else if type == .gif {
            let loop = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]]
            CGImageDestinationSetProperties(destination, loop as CFDictionary)
            options[kCGImagePropertyGIFDictionary] = [kCGImagePropertyGIFDelayTime: 1.0]
        }
        for frame in frames {
            CGImageDestinationAddImage(destination, frame, options as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else { throw ExportError.encode }
        return data as Data
    }

    private static func render(_ image: CGImage, width: Int, height: Int, scaleToFit: Bool) throws -> CGImage {
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        guard
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw ExportError.render }
        context.interpolationQuality = .high
        let rect =
            scaleToFit
            ? CGRect(x: 0, y: 0, width: width, height: height)
            : CGRect(
                x: (width - image.width) / 2, y: (height - image.height) / 2,
                width: image.width, height: image.height)
        context.draw(image, in: rect)
        guard let result = context.makeImage() else { throw ExportError.render }
        return result
    }

    private static func prefersJPEG(_ image: CGImage) -> Bool {
        // Nearest-neighbor sampling keeps text and flat fills from inventing extra colors.
        let width = min(128, image.width), height = min(128, image.height)
        guard width >= 32, height >= 32 else { return false }
        var sample = [UInt32](repeating: 0, count: width * height)
        sample.withUnsafeMutableBytes { bytes in
            let context = CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.interpolationQuality = .none
            context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        guard Set(sample).count > sample.count / 3 else { return false }
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return true
        default: break
        }
        // A single transparent pixel can be missed by the thumbnail. Check the full alpha plane.
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard
            let mask = CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue),
            let data = mask.data
        else { return false }
        mask.clip(to: bounds, mask: image)
        mask.setFillColor(gray: 1, alpha: 1)
        mask.fill(bounds)
        return withExtendedLifetime(mask) {
            UnsafeRawBufferPointer(start: data, count: image.width * image.height).allSatisfy { $0 == 255 }
        }
    }

    static func filename(_ template: String, app: String, date: Date = Date()) -> String {
        FilenameFields(app: app, date: date).stem(template)
    }

    struct FilenameFields {
        typealias Field = (token: String, label: String, value: String)
        let tokens: [Field]

        init(app: String, date: Date) {
            var calendar = Calendar(identifier: .iso8601)
            calendar.timeZone = .current
            calendar.locale = Locale(identifier: "en_US_POSIX")
            func part(_ component: Calendar.Component) -> Int { calendar.component(component, from: date) }
            func digits(_ number: Int, _ width: Int = 2) -> String { String(format: "%0*d", width, number) }

            let year = part(.year), month = part(.month), day = part(.day), weekday = part(.weekday)
            let hour = part(.hour), minute = part(.minute), second = part(.second)
            let ordinal = calendar.ordinality(of: .day, in: .year, for: date) ?? day
            let ticks = ((hour * 60 + minute) * 60 + second) * 5 + part(.nanosecond) / 200_000_000

            // Row order in the picker. The sample and the actual filename use these same values.
            tokens = [
                ("%Y", "Year", digits(year, 4)), ("%j", "Day of year", digits(ordinal, 3)),
                ("%p", "AM/PM", hour < 12 ? "AM" : "PM"),
                ("%y", "Year", digits(year % 100)), ("%A", "Weekday", calendar.weekdaySymbols[weekday - 1]),
                ("%M", "Minute", digits(minute)),
                ("%m", "Month", digits(month)), ("%a", "Weekday", calendar.shortWeekdaySymbols[weekday - 1]),
                ("%S", "Second", digits(second)),
                ("%B", "Month", calendar.monthSymbols[month - 1]), ("%W", "ISO week", digits(part(.weekOfYear))),
                ("%t", "Timecode", Self.timecode(ticks)),
                ("%b", "Month", calendar.shortMonthSymbols[month - 1]), ("%q", "Quarter", String(part(.quarter))),
                ("%%", "Literal percent", "%"),
                ("%d", "Day", digits(day)), ("%H", "Hour (24h)", digits(hour)),
                ("{app}", "App", app.isEmpty ? "Shottx" : app),
                ("{date}", "Date", "\(digits(year, 4))-\(digits(month))-\(digits(day))"),
                ("%I", "Hour (12h)", digits((hour + 11) % 12 + 1)),
                ("{time}", "Time", "\(digits(hour)).\(digits(minute)).\(digits(second))"),
            ]
        }

        // Four base-26 letters fit a local day in 200 ms steps. Equal codes use the normal Save suffix.
        private static func timecode(_ ticks: Int) -> String {
            var ticks = ticks
            var letters = Array(repeating: UInt8(ascii: "a"), count: 4)
            for index in letters.indices.reversed() {
                letters[index] += UInt8(ticks % 26)
                ticks /= 26
            }
            return String(decoding: letters, as: UTF8.self)
        }

        private static let aliases = [
            "%V": "%W", "%Q": "%q", "{week}": "%W", "{quarter}": "%q", "{timecode}": "%t",
        ]

        // Both the field editor and the exporter consume a whole token, including escaped %%.
        private func match(_ input: Substring) -> (token: String, value: String)? {
            guard input.first == "%" || input.first == "{" else { return nil }
            if let field = tokens.first(where: { input.hasPrefix($0.token) }) {
                return (field.token, field.value)
            }
            guard let alias = Self.aliases.first(where: { input.hasPrefix($0.key) }),
                let field = tokens.first(where: { $0.token == alias.value })
            else { return nil }
            return (alias.key, field.value)
        }

        func tokenRanges(in template: String) -> [NSRange] {
            var input = template[...]
            var ranges: [NSRange] = []
            var offset = 0
            while let first = input.first {
                if let field = match(input) {
                    let length = field.token.utf16.count
                    ranges.append(NSRange(location: offset, length: length))
                    offset += length
                    input = input.dropFirst(field.token.count)
                } else {
                    offset += first.utf16.count
                    input = input.dropFirst()
                }
            }
            return ranges
        }

        func stem(_ template: String) -> String {
            // Only scan the original template. An app name can itself contain token syntax.
            var input = template[...]
            var name = ""
            // Bound intermediate work even for a pasted template containing thousands of {app} tokens.
            var remaining = 1024
            expansion: while !input.isEmpty {
                let fragment: Substring
                if let field = match(input) {
                    fragment = field.value[...]
                    input = input.dropFirst(field.token.count)
                } else {
                    fragment = input.prefix(1)
                    input = input.dropFirst()
                }
                for character in fragment {
                    remaining -= character.utf8.count
                    if remaining < 0 { break expansion }
                    name.append(character)
                }
            }
            return safeStem(name)
        }

        func example(_ template: String, format: Format) -> String {
            stem(template) + (format == .jpeg ? ".jpg" : ".png")
        }
    }

    private static func safeStem(_ name: String) -> String {
        // Foundation includes the joiners used in emoji and other scripts in controlCharacters.
        let forbidden = CharacterSet.controlCharacters.subtracting(CharacterSet(charactersIn: "\u{200C}\u{200D}"))
            .union(.newlines).union(CharacterSet(charactersIn: "/:\\"))
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))
        var stem = name.components(separatedBy: forbidden).joined(separator: "-").trimmingCharacters(in: trim)
        if ["png", "jpg", "jpeg"].contains((stem as NSString).pathExtension.lowercased()) {
            stem = (stem as NSString).deletingPathExtension.trimmingCharacters(in: trim)
        }
        // Leave room for a collision suffix and extension, including on decomposing filesystems.
        var result = ""
        var remaining = 220
        for character in stem {
            remaining -= String(character).decomposedStringWithCanonicalMapping.utf8.count
            if remaining < 0 { break }
            result.append(character)
        }
        result = result.trimmingCharacters(in: trim)
        return result.isEmpty ? "Screenshot" : result
    }
}

// The macOS 14 SwiftUI TextField doesn't expose its selection. Use the field editor so
// inserting a token replaces the selection and participates in native text editing.
struct FilenameField: NSViewRepresentable {
    @Binding var text: String
    let editor: Editor

    // AppKit selections are UTF-16 offsets. Never split a composed character at either edge.
    nonisolated static func replacementRange(in text: String, selection: NSRange?) -> NSRange {
        let source = text as NSString
        let end = NSRange(location: source.length, length: 0)
        guard let selection, selection.location >= 0, selection.location < source.length,
            selection.length >= 0, selection.length <= source.length - selection.location
        else { return end }
        if selection.length > 0 { return source.rangeOfComposedCharacterSequences(for: selection) }
        let character = source.rangeOfComposedCharacterSequence(at: selection.location)
        if character.location == selection.location { return selection }
        return NSRange(location: NSMaxRange(character), length: 0)
    }

    @MainActor final class Editor: NSObject, NSTextFieldDelegate {
        weak var field: NSTextField?
        var text: Binding<String> = .constant("")
        private let fields = Export.FilenameFields(app: "", date: .now)
        private var lastSelection: NSRange?

        // Keep the editable string plain so highlighting never affects typing, copy or undo.
        func display(_ value: String, in field: NSTextField) {
            let styled = NSMutableAttributedString(
                string: value,
                attributes: [
                    .font: field.font ?? NSFont.systemFont(ofSize: 13),
                    .foregroundColor: NSColor.textColor,
                ])
            highlight(value) { range, color in
                styled.addAttribute(.backgroundColor, value: color, range: range)
            }
            field.attributedStringValue = styled
        }

        private func highlight(_ value: String, apply: (NSRange, NSColor) -> Void) {
            var previousEnd = -1
            for range in fields.tokenRanges(in: value) {
                // Distinguish adjacent fields such as %Y%m%d without inserting spaces.
                let adjacent = range.location == previousEnd
                apply(range, NSColor.controlAccentColor.withAlphaComponent(adjacent ? 0.15 : 0.28))
                previousEnd = adjacent ? -1 : NSMaxRange(range)
            }
        }

        private func highlightEditor() {
            guard let view = field?.currentEditor() as? NSTextView, !view.hasMarkedText(),
                let layout = view.layoutManager
            else { return }
            let string = view.string
            layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(0..<string.utf16.count))
            highlight(string) { range, color in
                layout.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: range)
            }
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            highlightEditor()
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field else { return }
            text.wrappedValue = field.currentEditor()?.string ?? field.stringValue
            highlightEditor()
        }

        func control(_ control: NSControl, textShouldEndEditing fieldEditor: NSText) -> Bool {
            lastSelection = fieldEditor.selectedRange
            return true
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            if let field { display(field.stringValue, in: field) }
        }

        func update(_ value: String, in field: NSTextField) {
            if let view = field.currentEditor() as? NSTextView {
                guard !view.hasMarkedText(), view.string != value else { return }
                view.string = value
                view.setSelectedRange(NSRange(location: value.utf16.count, length: 0))
                highlightEditor()
            } else if field.stringValue != value {
                lastSelection = nil
                display(value, in: field)
            }
        }

        func insert(_ token: String) {
            guard let field else { return }
            let selection = field.currentEditor()?.selectedRange ?? lastSelection
            if field.currentEditor() == nil { field.window?.makeFirstResponder(field) }
            if let view = field.currentEditor() as? NSTextView {
                let range = FilenameField.replacementRange(in: view.string, selection: selection)
                view.insertText(token, replacementRange: range)
                view.scrollRangeToVisible(view.selectedRange())
            } else {
                let value = text.wrappedValue
                let range = FilenameField.replacementRange(in: value, selection: selection)
                text.wrappedValue = (value as NSString).replacingCharacters(in: range, with: token)
            }
        }
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.setAccessibilityLabel("Filename template")
        field.placeholderString = "Screenshot"
        field.bezelStyle = .roundedBezel
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.delegate = editor
        editor.field = field
        editor.display(text, in: field)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        editor.text = $text
        editor.update(text, in: field)
    }
}

struct SaveSettings: View {
    @AppStorage(Export.Key.folder) private var path = ""
    @AppStorage(Export.Key.format) private var format = Export.Format.auto
    @AppStorage(Export.Key.quality) private var quality = Export.defaultQuality
    @AppStorage(Export.Key.downscale) private var downscale = false
    @AppStorage(Export.Key.template) private var template = Export.defaultTemplate
    @State private var editor = FilenameField.Editor()

    var body: some View {
        Form {
            Section {
                LabeledContent("Save to") {
                    let folder = Export.configuredFolder(path)?.path
                    Button {
                        Task { await chooseFolder() }
                    } label: {
                        HStack {
                            Label(
                                folder.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "Ask on first save",
                                systemImage: "folder"
                            )
                            .lineLimit(1).truncationMode(.middle)
                            Text(folder == nil ? "Choose…" : "Change…").foregroundStyle(.tint).fixedSize()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(folder ?? "Choose where to save screenshots")
                }
                LabeledContent("Format") {
                    if format == .auto {
                        Text("PNG for graphics and transparency, JPEG for photos")
                            .font(.callout).foregroundStyle(.secondary)
                    } else if format == .png {
                        Text("PNG is lossless").font(.callout).foregroundStyle(.secondary)
                    }
                    Picker("Format", selection: $format) {
                        Text("Auto").tag(Export.Format.auto)
                        Text("PNG").tag(Export.Format.png)
                        Text("JPEG").tag(Export.Format.jpeg)
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                }
                LabeledContent("JPEG quality") {
                    let percent = Export.clampedQuality(quality).formatted(.percent.precision(.fractionLength(0)))
                    Text("Smaller file").font(.callout)
                    Slider(value: sliderQuality, in: 0.01...1) { Text("JPEG quality") }
                        .labelsHidden().frame(maxWidth: 210)
                        .accessibilityValue(percent)
                    Text("Higher quality").font(.callout)
                    Text(verbatim: percent)
                        .foregroundStyle(.primary)
                        .monospacedDigit().frame(width: 44, alignment: .trailing)
                }
                .disabled(format == .png)
                .help(format == .png ? "PNG is lossless. Quality applies only to JPEG." : "Adjust JPEG quality")
                Toggle("Reduce Retina captures to 1×", isOn: $downscale)
            }
            Section {
                VStack(spacing: 6) {
                    HStack {
                        Text("Filename template").fontWeight(.medium)
                        Spacer()
                        Button("Reset") { template = Export.defaultTemplate }
                            .buttonStyle(.borderless).disabled(template == Export.defaultTemplate)
                    }
                    FilenameField(text: $template, editor: editor)
                        .frame(maxWidth: .infinity)
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        filenamePreview(at: context.date)
                    }
                    .font(.callout)
                }
            } footer: {
                Text("If a filename is already in use, Save adds a number.")
            }
        }
        .formStyle(.grouped)
    }

    // Keep dragging continuous, but only write a preference when the displayed percent changes.
    private var sliderQuality: Binding<Double> {
        Binding(
            get: { Export.clampedQuality(quality) },
            set: { value in
                let rounded = (value * 100).rounded() / 100
                if quality != rounded { quality = rounded }
            })
    }

    private func filenamePreview(at date: Date) -> some View {
        let fields = Export.FilenameFields(app: "Finder", date: date)
        let example = fields.example(template, format: format)
        let columns = Array(repeating: GridItem(.flexible(), alignment: .leading), count: 3)
        return VStack(spacing: 8) {
            HStack(spacing: 5) {
                Text("Click a token to insert it").fixedSize().foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text("Example").fixedSize().foregroundStyle(.secondary)
                Text(verbatim: example)
                    .fontWeight(.medium).monospacedDigit().lineLimit(1)
                    .truncationMode(.middle).help(example)
            }
            LazyVGrid(columns: columns, spacing: 4) {
                ForEach(fields.tokens, id: \.token) { field in
                    Button {
                        editor.insert(field.token)
                    } label: {
                        HStack(spacing: 6) {
                            Text(verbatim: field.token)
                                .font(.system(.callout, design: .monospaced, weight: .medium))
                                .padding(.horizontal, 5).frame(minWidth: 32, minHeight: 20)
                                .background(.tint.opacity(0.24), in: RoundedRectangle(cornerRadius: 4))
                            Text(field.label).lineLimit(1)
                            Text(verbatim: "(\(field.value))")
                                .foregroundStyle(.secondary).lineLimit(1).monospacedDigit()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Insert \(field.label), \(field.value)")
                    .help("Insert \(field.token) — \(field.label) (\(field.value))")
                }
            }
        }
    }

    @MainActor
    private func chooseFolder() async {
        if let url = await Export.selectFolder(startingAt: Export.destination(path)) {
            path = url.path
        }
    }
}
