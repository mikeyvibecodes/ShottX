import AppKit
import CoreServices
import ImageIO
import SwiftUI
@preconcurrency import Vision

@MainActor
enum Library {
    private static var current: Window?

    static func show(folder: URL, open: @escaping (URL) -> Void) {
        let controller = current ?? Window()
        current = controller
        controller.present(folder.resolvingSymlinksInPath(), open: open)
    }

    @MainActor
    private final class Window: NSObject, NSWindowDelegate {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 580),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        var model: LibraryModel?

        override init() {
            super.init()
            window.title = "Screenshot Library"
            window.isReleasedWhenClosed = false
            window.contentMinSize = NSSize(width: 380, height: 380)
            window.center()
            if !CommandLine.arguments.contains("--ui-test") {
                window.setFrameAutosaveName("ShottxScreenshotLibrary")
            }
            window.delegate = self
        }

        func present(_ folder: URL, open: @escaping (URL) -> Void) {
            if let model, model.folder == folder {
                model.open = open
                model.refresh()
            } else {
                model?.close()
                let next = LibraryModel(folder: folder, open: open)
                model = next
                window.representedURL = folder
                let host = NSHostingView(rootView: LibraryView(model: next))
                host.sizingOptions = []
                window.contentView = host
                next.start()
            }
            if window.isMiniaturized { window.deminiaturize(nil) }
            NSApp.activate()
            DisplayPlacement.present(window)
        }

        func windowDidBecomeKey(_ notification: Notification) { model?.refresh() }

        func windowWillClose(_ notification: Notification) {
            model?.close()
            if current === self { current = nil }
        }
    }
}

// The URL identifies a row. The file version identifies its thumbnail, recognized
// text and the specific file the user agreed to move to the Trash.
struct LibraryFile: Identifiable, Hashable, Sendable {
    let url: URL
    let inode: UInt64
    private let device: dev_t
    private let singleLink: Bool
    let modified: Date
    let bytes: Int64
    // A same-size rewrite can restore mtime. Keep the full precision of the
    // filesystem change timestamp for both the text and image caches.
    fileprivate let changed: String

    var id: URL { url }
    var name: String { url.lastPathComponent }

    init?(_ url: URL) {
        var info = stat()
        let status = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return lstat(path, &info)
        }
        guard status == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        self.url = url
        inode = info.st_ino
        device = info.st_dev
        singleLink = info.st_nlink == 1
        bytes = info.st_size
        changed = "\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
        let time = info.st_mtimespec
        modified = Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
    }

    func isCurrent() async -> Bool { LibraryFile(url) == self }

    // A rename changes ctime. Check the data generation separately for the chosen
    // file only, without weakening the version checks for OCR, thumbnails or Trash.
    fileprivate var generation: NSObjectProtocol? {
        guard singleLink,
            let value = try? url.resourceValues(forKeys: [.generationIdentifierKey]).generationIdentifier,
            LibraryFile(url) == self
        else { return nil }
        return value
    }

    fileprivate func isRename(of previous: LibraryFile, generation: NSObjectProtocol?) -> Bool {
        guard url != previous.url, device == previous.device, inode == previous.inode,
            bytes == previous.bytes, modified == previous.modified, let generation, let current = self.generation
        else { return false }
        return generation.isEqual(current)
    }

    static func scan(_ folder: URL) async throws -> [LibraryFile] {
        let extensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "webp", "tif", "tiff", "bmp", "gif"]
        let urls = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [], options: [.skipsHiddenFiles]
        )
        var files: [LibraryFile] = []
        for url in urls where extensions.contains(url.pathExtension.lowercased()) {
            try Task.checkCancellation()
            if let item = LibraryFile(url) { files.append(item) }
        }
        return files
    }

    func trash() async throws {
        guard LibraryFile(url) == self else {
            throw CocoaError(
                .fileReadUnknown,
                userInfo: [
                    NSLocalizedDescriptionKey: "“\(name)” changed or was removed. Check the library and try again."
                ])
        }
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    func image(maxPixels: Int) -> CGImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard maxPixels > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        if let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions),
            let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        {
            return thumbnail
        }
        // Image I/O can refuse extreme-height PNGs the editor itself exports.
        guard url.pathExtension.lowercased() == "png", let image = Raster.read(url) else { return nil }
        let scale = min(1, CGFloat(maxPixels) / CGFloat(max(image.width, image.height)))
        let size = CGSize(
            width: max(1, round(CGFloat(image.width) * scale)),
            height: max(1, round(CGFloat(image.height) * scale)))
        return Raster.resize(image, size: size)
    }

    func recognize() async -> String? {
        // Vision supports cancellation during perform(). Only cancel crosses threads.
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        return await withTaskCancellationHandler {
            autoreleasepool {
                guard !Task.isCancelled, LibraryFile(url) == self,
                    let image = image(maxPixels: 4096), !Task.isCancelled
                else { return nil }
                do {
                    try VNImageRequestHandler(cgImage: image).perform([request])
                    return request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                } catch {
                    return nil
                }
            }
        } onCancel: {
            request.cancel()
        }
    }
}

// Serialize decodes so scrolling quickly can't start hundreds of ImageIO jobs.
actor LibraryThumbnails {
    private let cache = NSCache<NSString, CGImage>()

    init() {
        cache.countLimit = 200
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    func load(_ file: LibraryFile, pixels: Int) -> CGImage? {
        guard !Task.isCancelled, LibraryFile(file.url) == file else { return nil }
        let key =
            "\(pixels):\(file.inode):\(file.changed):\(file.modified.timeIntervalSince1970):\(file.bytes):\(file.url.path)"
            as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let image = autoreleasepool(invoking: { file.image(maxPixels: pixels) }),
            !Task.isCancelled, LibraryFile(file.url) == file
        else { return nil }
        cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }
}

enum LibrarySort: String, CaseIterable {
    case newest = "Newest First", oldest = "Oldest First", name = "Name", size = "Largest First"

    func precedes(_ a: LibraryFile, _ b: LibraryFile) -> Bool {
        switch self {
        case .newest where a.modified != b.modified: return a.modified > b.modified
        case .oldest where a.modified != b.modified: return a.modified < b.modified
        case .size where a.bytes != b.bytes: return a.bytes > b.bytes
        default: return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}

@MainActor
final class LibraryModel: ObservableObject {
    let folder: URL
    let thumbnails = LibraryThumbnails()
    var open: (URL) -> Void
    @Published var query = "" {
        didSet {
            if case .unavailable = choice, term != oldValue.trimmingCharacters(in: .whitespacesAndNewlines) {
                choice = .first
            }
            filter()
        }
    }
    @Published var sort = LibrarySort.newest {
        didSet {
            files.sort(by: sort.precedes)
            filter()
        }
    }

    // Losing a chosen version on disk is different from starting a new search.
    // Only a verified rename may reclaim the selection after it becomes visible.
    private enum OpenChoice {
        case first
        case selected(LibraryFile, generation: NSObjectProtocol?)
        case unavailable(renamed: LibraryFile?)
    }

    @Published private var choice = OpenChoice.first
    var selection: LibraryFile? {
        get {
            guard case let .selected(file, _) = choice else { return nil }
            return file
        }
        set { choice = newValue.map { .selected($0, generation: $0.generation) } ?? .first }
    }

    @Published var pendingTrash: LibraryFile?
    @Published var trashError: String?

    @Published private(set) var files: [LibraryFile] = []
    @Published private(set) var visible: [LibraryFile] = []
    @Published private(set) var loaded = false
    @Published private(set) var loadError: String?
    @Published private(set) var indexing = false
    @Published private(set) var indexed = 0
    @Published private(set) var failed = 0

    private var events: FSEventStreamRef?
    private var fallback: Task<Void, Never>?
    private(set) var scan: Task<Void, Never>?
    private var scanAgain = false
    private var live: Set<LibraryFile> = []
    private(set) var worker: Task<Void, Never>?
    private let recognize: @MainActor (LibraryFile) async -> String?
    private var text: [LibraryFile: String] = [:]
    private var failures: Set<LibraryFile> = []

    init(
        folder: URL, recognize: @escaping @MainActor (LibraryFile) async -> String? = { await $0.recognize() },
        open: @escaping (URL) -> Void
    ) {
        self.folder = folder
        self.recognize = recognize
        self.open = open
    }

    func start() {
        // File-level events also cover edits made in place without a directory write.
        // The window owns this model until close() invalidates the main-queue stream.
        var context = FSEventStreamContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()
        let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot
        events = FSEventStreamCreate(
            nil,
            { _, info, _, _, _, _ in
                guard let info else { return }
                MainActor.assumeIsolated {
                    Unmanaged<LibraryModel>.fromOpaque(info).takeUnretainedValue().refresh()
                }
            }, &context, [folder.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.25, FSEventStreamCreateFlags(flags))
        if let events {
            FSEventStreamSetDispatchQueue(events, .main)
            if !FSEventStreamStart(events) {
                FSEventStreamInvalidate(events)
                FSEventStreamRelease(events)
                self.events = nil
            }
        }
        if events == nil {
            fallback = Task { [weak self] in
                while let _ = try? await Task.sleep(for: .seconds(4)) {
                    guard let self else { return }
                    refresh()
                }
            }
        }
        refresh()
    }

    func close() {
        if let events {
            FSEventStreamStop(events)
            FSEventStreamInvalidate(events)
            FSEventStreamRelease(events)
            self.events = nil
        }
        fallback?.cancel()
        fallback = nil
        scan?.cancel()
        scan = nil
        scanAgain = false
        stopIndexing(clear: true)
    }

    func refresh() {
        guard scan == nil else {
            scanAgain = true
            return
        }
        scan = Task { [weak self, folder] in
            let result: [LibraryFile]
            let message: String?
            do {
                result = try await LibraryFile.scan(folder)
                message = nil
            } catch {
                result = []
                message = error.localizedDescription
            }
            guard !Task.isCancelled, let self else { return }
            if !loaded { loaded = true }
            if loadError != message { loadError = message }
            let snapshot = Set(result)
            if snapshot != live {
                live = snapshot
                files = result.sorted(by: sort.precedes)
                text = text.filter { snapshot.contains($0.key) }
                failures.formIntersection(live)
                indexed = text.count
                failed = failures.count
                filter()
            }
            scan = nil
            if scanAgain {
                scanAgain = false
                refresh()
            } else {
                // A worker waiting for a rescan also needs to resume if a
                // temporarily unavailable file is back at the same version.
                indexPending()
            }
        }
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var hasQuery: Bool { !term.isEmpty }
    var canIndex: Bool { !files.isEmpty }
    var isIndexingFiles: Bool { indexing && indexed + failed < files.count }

    private func filter() {
        let term = self.term
        visible =
            term.isEmpty
            ? files
            : files.filter {
                $0.name.localizedStandardContains(term) || text[$0]?.localizedStandardContains(term) == true
            }
        guard case let .selected(file, generation) = choice, !visible.contains(file) else { return }
        if live.contains(file) {
            // An ordinary filter change hid an otherwise valid selection.
            choice = .first
        } else {
            let renamed = files.first { $0.isRename(of: file, generation: generation) }
            if let renamed, visible.contains(renamed) {
                choice = .selected(renamed, generation: generation)
            } else {
                choice = .unavailable(renamed: renamed)
            }
        }
    }

    func startIndexing() {
        guard canIndex else { return }
        indexing = true
        failures.removeAll()
        failed = 0
        indexPending()
    }

    func stopIndexing(clear: Bool = false) {
        indexing = false
        worker?.cancel()
        worker = nil
        if clear {
            text.removeAll()
            failures.removeAll()
            indexed = 0
            failed = 0
            filter()
        }
    }

    private func indexPending() {
        guard isIndexingFiles, worker == nil else { return }
        let pending = files.filter { text[$0] == nil && !failures.contains($0) }
        guard !pending.isEmpty else { return }
        worker = Task(priority: .utility) { [weak self, recognize] in
            for item in pending {
                guard !Task.isCancelled else { return }
                guard self?.live.contains(item) == true else { continue }
                let recognized = await recognize(item)
                guard !Task.isCancelled else { return }
                // The filesystem event may still be waiting for delivery.
                let current = await item.isCurrent()
                guard !Task.isCancelled, let self else { return }
                guard live.contains(item) else { continue }
                guard current else {
                    worker = nil
                    refresh()
                    return
                }
                if let recognized {
                    text[item] = recognized
                    indexed = text.count
                    // Earlier results haven't changed. Insert just the new text match
                    // in the current sort order, unless its name already matched.
                    let term = self.term
                    if !term.isEmpty, !item.name.localizedStandardContains(term),
                        recognized.localizedStandardContains(term)
                    {
                        let previous = visible.lastIndex { self.sort.precedes($0, item) }
                        visible.insert(item, at: previous.map { $0 + 1 } ?? 0)
                        if case let .unavailable(renamed) = choice, renamed == item { selection = item }
                    }
                } else {
                    failures.insert(item)
                    failed = failures.count
                }
            }
            self?.worker = nil
            self?.indexPending()  // Include captures saved while Vision was running.
        }
    }

    // Only Open can fall back to the first result. Reveal and Trash require a selection.
    var openTarget: LibraryFile? {
        if case .first = choice { return visible.first }
        return selection
    }

    func openImage(_ file: LibraryFile) {
        // A click or Return can arrive before the change notification for this path.
        guard live.contains(file), LibraryFile(file.url) == file else {
            refresh()
            return
        }
        selection = file
        open(file.url)
    }

    @discardableResult
    func move(_ direction: MoveCommandDirection, layout: LibraryLayout) -> Bool {
        guard let selection, let current = visible.firstIndex(of: selection) else {
            selection = direction == .up || direction == .left ? visible.last : visible.first
            return selection != nil
        }
        let next: Int
        switch direction {
        case .left: next = current - 1
        case .right: next = current + 1
        case .up: next = current - layout.columns
        case .down:
            // A short final row is still reachable from every column above it.
            let nextRow = current - current % layout.columns + layout.columns
            guard nextRow < visible.count else { return false }
            next = min(current + layout.columns, visible.count - 1)
        @unknown default: return false
        }
        guard visible.indices.contains(next) else { return false }
        self.selection = visible[next]
        return true
    }

    func trash(_ item: LibraryFile) {
        Task {
            do { try await item.trash() } catch { trashError = error.localizedDescription }
            refresh()
        }
    }
}

struct LibraryLayout {
    let compact: Bool
    let list: Bool
    let columns: Int
    let previewWidth: CGFloat
    let previewHeight: CGFloat

    init(width: CGFloat, list: Bool, size: Int) {
        compact = width < 700
        self.list = list
        // Even in the narrowest window S, M and L should give distinct grids.
        let minimum = size == 0 ? 3 : size == 2 ? 1 : 2
        let preferred: CGFloat = size == 0 ? 148 : size == 2 ? 292 : 210
        let available = max(0, width - 20)
        columns = list ? 1 : max(minimum, Int(available / (preferred + 12)))
        previewWidth = list ? 70 : max(1, available / CGFloat(columns) - 12)
        previewHeight = list ? 44 : previewWidth * 0.62
    }
}

@MainActor
private struct LibraryView: View {
    @ObservedObject var model: LibraryModel
    @AppStorage("library.list") private var list = false
    @AppStorage("library.tileSize") private var size = 1
    @FocusState private var focus: Focus?
    private enum Focus { case search, items }

    var body: some View {
        GeometryReader { geometry in
            let layout = LibraryLayout(width: geometry.size.width, list: list, size: size)
            VStack(spacing: 0) {
                controls(compact: layout.compact)
                Divider()
                content(layout)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .textBackgroundColor))
                Divider()
                status(compact: layout.compact)
            }
        }
        .background(.bar)
        .defaultFocus($focus, .search)
        .onChange(of: model.visible.isEmpty) {
            if model.visible.isEmpty { focus = .search }
        }
        .alert(
            "Move “\(model.pendingTrash?.name ?? "")” to the Trash?",
            isPresented: present($model.pendingTrash), presenting: model.pendingTrash
        ) { file in
            Button("Move to Trash", role: .destructive) { model.trash(file) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This will move the saved image from its folder to the Trash.")
        }
        .alert("Couldn’t Move Image to Trash", isPresented: present($model.trashError)) {
            Button("OK") {}
        } message: {
            Text(model.trashError ?? "")
        }
    }

    private func present<T>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }

    private func controls(compact: Bool) -> some View {
        let layout = compact ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            toolbar
                .controlSize(compact ? .small : .regular)
            search.frame(maxWidth: compact ? .infinity : 224)
        }
        .padding(.horizontal, compact ? 12 : 16)
        .padding(.vertical, compact ? 10 : 13)
    }

    private var toolbar: some View {
        let openFirst = model.selection == nil && model.openTarget != nil && model.visible.count > 1
        return HStack(spacing: 10) {
            Picker("View", selection: $list) {
                Label("Grid", systemImage: "square.grid.2x2").tag(false)
                Label("List", systemImage: "list.bullet").tag(true)
            }
            .pickerStyle(.segmented)
            .labelStyle(.iconOnly)
            .labelsHidden()
            .fixedSize()
            .help("Switch between grid and list")

            Menu {
                Picker("Sort by", selection: $model.sort) {
                    ForEach(LibrarySort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.inline)
            } label: {
                Label(model.sort.rawValue, systemImage: "arrow.up.arrow.down")
            }
            .fixedSize()
            .help("Sort images")
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                Button(openFirst ? "Open First" : "Open", action: openTarget)
                    .keyboardShortcut("o")
                    .disabled(model.openTarget == nil)
                    .help(reselectionHelp ?? "Open the selected image or first result (Return or ⌘O)")
                Button("Reveal in Finder", systemImage: "folder") {
                    if let file = model.selection { reveal(file) }
                }
                .labelStyle(.iconOnly)
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(model.selection == nil)
                .help("Reveal in Finder (⇧⌘R)")
                Button("Move to Trash", systemImage: "trash") { model.pendingTrash = model.selection }
                    .labelStyle(.iconOnly)
                    .keyboardShortcut(focus == .search ? nil : KeyboardShortcut(.delete, modifiers: .command))
                    .disabled(model.selection == nil)
                    .help("Move to Trash (⌘Delete)")
            }
        }
    }

    private var reselectionHelp: String? {
        guard model.openTarget == nil, !model.visible.isEmpty else { return nil }
        return "The selected image is unavailable. Select a result or change your search."
    }

    private func openTarget() {
        guard let file = model.openTarget else { return }
        focus = .items
        model.openImage(file)
    }

    private func clearSearch() {
        model.query = ""
        focus = .search
    }

    private var search: some View {
        HStack(spacing: 6) {
            Button("Search", systemImage: "magnifyingglass") { focus = .search }
                .keyboardShortcut("f")
                .help("Search (⌘F)")
            TextField(
                model.indexing || model.indexed > 0 ? "Search names and text" : "Search names",
                text: $model.query
            )
            .textFieldStyle(.plain)
            .focused($focus, equals: .search)
            .onSubmit { openTarget() }
            .onKeyPress(keys: [.downArrow, .upArrow]) { key in
                guard key.modifiers.intersection([.command, .control, .option, .shift]).isEmpty,
                    !model.visible.isEmpty
                else { return .ignored }
                model.selection = key.key == .downArrow ? model.visible.first : model.visible.last
                focus = .items
                return .handled
            }
            .onExitCommand {
                model.query = ""
                if !model.visible.isEmpty { focus = .items }
            }
            .help(reselectionHelp ?? "↓ selects the first result. Return opens the selection or first result.")
            if !model.query.isEmpty {
                Button("Clear Search", systemImage: "xmark.circle.fill", action: clearSearch)
            }
        }
        .buttonStyle(.plain)
        .labelStyle(.iconOnly)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity)
        .frame(height: 26)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color.accentColor, lineWidth: focus == .search ? 2 : 0)
        }
    }

    @ViewBuilder private func content(_ layout: LibraryLayout) -> some View {
        if let error = model.loadError {
            ContentUnavailableView {
                Label("Can’t Read This Folder", systemImage: "folder.badge.questionmark")
            } description: {
                Text(error)
            } actions: {
                Button("Try Again") { model.refresh() }
            }
        } else if !model.loaded {
            ProgressView("Loading Images…")
        } else if model.files.isEmpty {
            ContentUnavailableView(
                "No Saved Images", systemImage: "photo.on.rectangle",
                description: Text("Images saved in “\(model.folder.lastPathComponent)” will appear here."))
        } else if model.visible.isEmpty {
            ContentUnavailableView {
                Label("No Results", systemImage: "magnifyingglass")
            } description: {
                if model.isIndexingFiles {
                    Text("Matching images will appear as text is indexed.")
                } else if model.indexed == 0 && model.failed == 0 {
                    Text("Try another name or choose Index Text to search inside images.")
                } else {
                    Text("Try another name or phrase.")
                }
            } actions: {
                Button("Clear Search", action: clearSearch)
            }
        } else {
            browser(layout)
        }
    }

    private func browser(_ layout: LibraryLayout) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: layout.columns),
                    spacing: list ? 2 : 12
                ) {
                    ForEach(model.visible) { file in
                        item(file, layout: layout)
                    }
                }
                .padding(list ? 8 : 16)
            }
            .focusable()
            .focusEffectDisabled()
            .focused($focus, equals: .items)
            .onMoveCommand { direction in
                if !model.move(direction, layout: layout), direction == .up { focus = .search }
            }
            .onKeyPress(.return, phases: .down) { _ in
                openTarget()
                return .handled
            }
            .onExitCommand {
                if model.hasQuery { clearSearch() } else { model.selection = nil }
            }
            .onChange(of: model.selection) {
                if let selected = model.selection { proxy.scrollTo(selected.id) }
            }
            .onChange(of: focus) {
                if focus == .items, let selected = model.selection { proxy.scrollTo(selected.id) }
            }
            .onChange(of: model.query) { scrollToResult(proxy) }
            .onChange(of: model.sort) { scrollToResult(proxy) }
            .onChange(of: layout.columns) {
                if let selected = model.selection { proxy.scrollTo(selected.id) }
            }
            .onChange(of: list) {
                if focus != .search { focus = .items }
                if let selected = model.selection { proxy.scrollTo(selected.id) }
            }
        }
    }

    private func scrollToResult(_ proxy: ScrollViewProxy) {
        if let selected = model.selection {
            proxy.scrollTo(selected.id)
        } else if let first = model.visible.first {
            proxy.scrollTo(first.id, anchor: .top)
        }
    }

    private func reveal(_ file: LibraryFile) {
        NSWorkspace.shared.activateFileViewerSelecting([file.url])
    }

    private func item(_ file: LibraryFile, layout: LibraryLayout) -> some View {
        LibraryTile(file: file, images: model.thumbnails, layout: layout, selected: model.selection == file)
            .contentShape(Rectangle())
            .onTapGesture {
                model.selection = file
                focus = .items
            }
            .simultaneousGesture(TapGesture(count: 2).onEnded { model.openImage(file) })
            .onDrag { NSItemProvider(object: file.url as NSURL) }
            .contextMenu {
                Button("Open", systemImage: "arrow.up.forward.square") { model.openImage(file) }
                Button("Reveal in Finder", systemImage: "folder") { reveal(file) }
                Divider()
                Button("Move to Trash", systemImage: "trash", role: .destructive) { model.pendingTrash = file }
            }
            .help(file.url.path)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(model.selection == file ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { model.openImage(file) }
    }

    private func status(compact: Bool) -> some View {
        let layout = compact ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            folderStatus
            HStack(spacing: 8) {
                LibraryIndexControl(model: model)
                if compact { Spacer(minLength: 0) }
                if !list {
                    if !compact { Divider().frame(height: 14) }
                    Picker("Thumbnail size", selection: $size) {
                        Text("S").tag(0)
                        Text("M").tag(1)
                        Text("L").tag(2)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .help("Small, medium or large thumbnails")
                }
            }
        }
        .controlSize(.small)
        .font(.callout)
        .padding(.horizontal, compact ? 12 : 16)
        .padding(.vertical, 8)
    }

    private var folderStatus: some View {
        HStack(spacing: 12) {
            Button {
                NSWorkspace.shared.open(model.folder)
            } label: {
                Label(model.folder.lastPathComponent, systemImage: "folder")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .buttonStyle(.plain)
            .help("Show \(model.folder.path) in Finder")
            .disabled(model.loadError != nil)
            Divider().frame(height: 14)
            Group {
                if !model.hasQuery {
                    Text(model.files.count == 1 ? "1 image" : "\(model.files.count) images")
                } else {
                    Text("\(model.visible.count) of \(model.files.count) images")
                }
            }
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .fixedSize()
            Spacer(minLength: 0)
            if let reselectionHelp {
                Text("Select an image to open")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(reselectionHelp)
            }
        }
    }
}

@MainActor
private struct LibraryIndexControl: View {
    @ObservedObject var model: LibraryModel

    var body: some View {
        let done = model.indexed + model.failed
        let count = model.files.count
        if model.isIndexingFiles {
            HStack(spacing: 8) {
                Text("Indexing \(done) of \(count)").monospacedDigit().fixedSize()
                ProgressView(value: Double(done), total: Double(count))
                    .progressViewStyle(.linear)
                    .frame(minWidth: 24, idealWidth: 88, maxWidth: 88)
                Button("Stop") { model.stopIndexing() }
                    .help("Stop indexing and keep searchable text from finished images")
            }
        } else if done > 0 || model.indexing {
            Menu {
                if !model.indexing {
                    Button("Resume Indexing") { model.startIndexing() }
                } else {
                    Button("Stop Indexing New Images") { model.stopIndexing() }
                }
                if model.failed > 0 {
                    Button("Retry \(model.failed) Skipped Images") { model.startIndexing() }
                }
                Divider()
                Button("Clear Text Index") { model.stopIndexing(clear: true) }
            } label: {
                let skipped = model.failed == 0 ? "" : " · \(model.failed) skipped"
                Label("\(model.indexed) indexed\(skipped)", systemImage: "text.viewfinder")
            }
            .fixedSize()
            .help("Recognized text stays in memory until the library closes.")
        } else {
            Button("Index Text", systemImage: "text.viewfinder") { model.startIndexing() }
                .disabled(!model.canIndex)
                .help(
                    "Use on-device text recognition to search inside these images. The index clears when you close the library."
                )
        }
    }
}

private struct LibraryTile: View {
    let file: LibraryFile
    let images: LibraryThumbnails
    let layout: LibraryLayout
    let selected: Bool
    @Environment(\.displayScale) private var scale
    @Environment(\.colorScheme) private var scheme
    @State private var thumbnail: (file: LibraryFile, image: CGImage?)?
    @State private var hovered = false

    var body: some View {
        // Keep the thumbnail task on a stable container across grid/list switches.
        let pixels = max(128, Int(ceil(layout.previewWidth * scale / 128)) * 128)
        ZStack {
            if layout.list {
                HStack(spacing: layout.compact ? 10 : 14) {
                    preview.frame(width: layout.previewWidth)
                    if layout.compact {
                        VStack(alignment: .leading, spacing: 4) {
                            name
                            HStack {
                                date
                                Spacer(minLength: 4)
                                fileSize
                            }
                            .font(.caption)
                        }
                    } else {
                        name.frame(maxWidth: .infinity, alignment: .leading)
                        date.frame(width: 208, alignment: .trailing)
                        fileSize.frame(width: 90, alignment: .trailing)
                    }
                }
                .padding(.vertical, 5)
                .padding(.leading, 8)
                .padding(.trailing, 16)
            } else {
                VStack(spacing: 4) {
                    preview.padding(.bottom, 3)
                    name.font(.callout.weight(.medium))
                    date.font(.caption)
                }
                .padding(7)
            }
        }
        .background {
            RoundedRectangle(cornerRadius: 9)
                .fill(selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(hovered ? 0.055 : 0))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 9).strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2)
        }
        .onHover { hovered = $0 }
        .task(id: Request(file: file, pixels: pixels)) {
            let decoded = await images.load(file, pixels: pixels)
            guard !Task.isCancelled else { return }
            thumbnail = (file, decoded)
        }
        .onDisappear { thumbnail = nil }
    }

    private var name: some View {
        Text(file.name).lineLimit(1).truncationMode(.middle)
    }

    private var fileSize: some View {
        Text(file.bytes.formatted(.byteCount(style: .file)))
            .monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
    }

    private var date: some View {
        ViewThatFits(in: .horizontal) {
            Text(file.modified.formatted(date: .abbreviated, time: .shortened)).fixedSize()
            Text(file.modified.formatted(date: .abbreviated, time: .omitted))
        }
        .lineLimit(1)
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }

    private struct Request: Hashable {
        let file: LibraryFile
        let pixels: Int
    }

    private var preview: some View {
        let mat =
            scheme == .dark
            ? Color(red: 29 / 255, green: 32 / 255, blue: 38 / 255) : Color(nsColor: .controlBackgroundColor)
        return ZStack {
            RoundedRectangle(cornerRadius: 5)
                .fill(mat)
                .overlay { RoundedRectangle(cornerRadius: 5).fill(.primary.opacity(0.045)) }
            if let thumbnail, thumbnail.file == file {
                if let image = thumbnail.image {
                    Image(decorative: image, scale: scale)
                        .resizable()
                        .scaledToFit()
                        .shadow(color: .black.opacity(0.14), radius: 2, y: 1)
                        .padding(layout.list ? 2 : 6)
                } else {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
                }
            }
        }
        .frame(height: layout.previewHeight)
    }
}
