import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import zlib

enum HistoryLimits {
    static let entries = 100  // Maximum in Settings.
    static let indexBytes = 8 * 1024 * 1024
    static let pngBytes = 384 * 1024 * 1024  // Room for an incompressible RGBA canvas.

    // Match Raster's per-channel budget, checking dimensions before multiplication.
    static func fits(_ width: Int, _ height: Int, depth: Int = 8) -> Bool {
        (1...16).contains(depth) && Raster.fits(width, height, depth: depth)
    }

    static func validMask(_ rect: CGRect?) -> Bool {
        guard let rect else { return true }
        return rect.size.width >= 0 && rect.size.height >= 0
            && valid(rect.origin) && valid(rect.endPoint)
    }

    static func valid(_ point: CGPoint) -> Bool {
        abs(point.x) <= 1_000_000 && abs(point.y) <= 1_000_000
    }
}

private extension Mark {
    var validForHistory: Bool {
        HistoryLimits.valid(a) && HistoryLimits.valid(b)
            && HistoryLimits.validMask(mask) && HistoryLimits.validMask(maskFrame)
            && (bend.map(HistoryLimits.valid) ?? true) && points.allSatisfy(HistoryLimits.valid)
            && (1...16).contains(weight) && (0...1).contains(opacity)
            && (0...5).contains(style) && (0...3).contains(turns) && color <= 0xffffff
            && (tool != .overlay || asset != nil)
            && (tool != .counter || Int(text) != Int.max)
    }
}

private extension Page {
    var validForHistory: Bool {
        // Crops can include transparent margins and marks can extend off the canvas.
        // Check the signed size, since CGRect.width and height standardize negatives.
        guard HistoryLimits.valid(crop.origin), HistoryLimits.validMask(baseMask),
            let width = Int(exactly: crop.size.width), let height = Int(exactly: crop.size.height),
            HistoryLimits.fits(width, height), (0.125...16).contains(scale)
        else { return false }
        return marks.allSatisfy(\.validForHistory)
    }

    var historyAssets: Set<UUID> {
        var ids: Set<UUID> = [base]
        for mark in marks {
            if let id = mark.asset { ids.insert(id) }
        }
        return ids
    }
}

private struct HistoryIndex: Decodable {
    var pages: [Page] = []
    var skipped = false

    init(skipped: Bool = false) { self.skipped = skipped }

    init(from decoder: Decoder) throws {
        var entries = try decoder.unkeyedContainer()
        var seen = Set<UUID>()
        while !entries.isAtEnd && entries.currentIndex < HistoryLimits.entries {
            // Advance the array even if decoding this particular page fails.
            let entry = try entries.superDecoder()
            guard let page = try? Page(from: entry), page.validForHistory,
                seen.insert(page.id).inserted
            else {
                skipped = true
                continue
            }
            pages.append(page)
        }
        if !entries.isAtEnd { skipped = true }
    }
}

// Never include paths, captured text or underlying decoder errors in UI messages.
private func reportHistoryError(_ message: String) {
    DispatchQueue.main.async {
        NotificationCenter.default.post(name: Notification.Name("HistoryError"), object: message)
    }
}

// Accessed only on the history queue. Keep file identities, never decoded images.
private final class VerifiedPNGs {
    var files: [UUID: stat] = [:]

    func contains(_ id: UUID, matching info: stat) -> Bool {
        guard let old = files[id] else { return false }
        return old.st_dev == info.st_dev && old.st_ino == info.st_ino && old.st_size == info.st_size
            && old.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec
            && old.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec
            && old.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec
            && old.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec
    }
}

final class HistoryStore {
    // Reopening the same directory also waits for any saves already in flight.
    private static let queue = DispatchQueue(
        label: "Shottx.History", qos: .utility,
        autoreleaseFrequency: .workItem)
    private let directory: URL?
    private let verified = VerifiedPNGs()

    init(directory: URL? = nil) {
        self.directory = directory
    }

    func record(_ page: Page, assets: [UUID: CGImage], limit: Int) {
        // Don't retain images kept only for undo while earlier PNGs are encoding.
        let images = limit > 0 ? page.historyAssets.map { ($0, assets[$0]) } : []
        Self.queue.async { [directory, verified] in
            guard limit > 0 else {
                Self.clear(directory, verified: verified)
                return
            }
            do {
                let folder = try HistoryFolder(directory, verified: verified, create: true)
                try folder?.save(page, images: images, limit: min(limit, HistoryLimits.entries))
            } catch {
                reportHistoryError(String(localized: "Could not save this capture to history."))
            }
        }
    }

    /// On a settings change, persist precisely the pages that are still visible.
    /// A changed limit must never generate new IDs or duplicate an old capture.
    func replaceHistory(with documents: [Document]) {
        let retained = documents.prefix(HistoryLimits.entries)
        let pages = retained.map(\.page)
        var assets: [UUID: CGImage] = [:]
        for document in retained {
            for id in document.page.historyAssets { assets[id] = document.assets[id] }
        }
        let images = Set(pages.flatMap(\.historyAssets)).map { ($0, assets[$0]) }
        Self.queue.async { [directory, verified] in
            do {
                guard let folder = try HistoryFolder(directory, verified: verified, create: !pages.isEmpty)
                else { return }
                // A limit change is not an explicit Clear History request. Preserve the
                // last snapshot on a filesystem error, even when memory is empty.
                _ = try folder.readIndex()
                try folder.publish(pages, images: images)
            } catch {
                reportHistoryError(String(localized: "Could not update the saved history."))
            }
        }
    }

    func load() -> [(Page, [UUID: CGImage])] {
        Self.queue.sync {
            do {
                verified.files.removeAll()
                guard let folder = try HistoryFolder(directory, verified: verified) else { return [] }
                let index = try folder.readIndex()
                var cache: [UUID: CGImage] = [:]
                let loaded = index.pages.compactMap { page -> (Page, [UUID: CGImage])? in
                    var assets: [UUID: CGImage] = [:]
                    for id in page.historyAssets {
                        guard let image = cache[id] ?? (try? folder.image(id)) else { return nil }
                        cache[id] = image
                        assets[id] = image
                    }
                    return (page, assets)
                }
                if index.skipped || loaded.count != index.pages.count {
                    reportHistoryError(String(localized: "Some captures could not be restored from history."))
                }
                return loaded
            } catch {
                reportHistoryError(String(localized: "Could not open capture history."))
                return []
            }
        }
    }

    func flush() {
        Self.queue.sync {}
    }

    func clear() {
        Self.queue.sync { Self.clear(directory, verified: verified) }
    }

    private static func clear(_ directory: URL?, verified: VerifiedPNGs) {
        verified.files.removeAll()
        do {
            try HistoryFolder(directory, verified: verified)?.clear()
        } catch {
            reportHistoryError(
                String(localized: "Could not clear all history files. Some captures may remain on disk."))
        }
    }
}

private final class HistoryFolder {
    private let handle: UnsafeMutablePointer<DIR>
    private let verified: VerifiedPNGs
    private var fd: Int32 { dirfd(handle) }
    private let index = "pages.json"

    // Anchor all operations to open directories. Even a swapped symlink cannot
    // redirect a write or a cleanup outside the history folder.
    init?(_ customDirectory: URL?, verified: VerifiedPNGs, create: Bool = false) throws {
        self.verified = verified
        let directory =
            customDirectory
            ?? URL.applicationSupportDirectory
            .appending(path: "Shottx/History", directoryHint: .isDirectory)
        let parts = directory.standardized.pathComponents.dropFirst()
        guard directory.isFileURL, !parts.isEmpty else { throw CocoaError(.fileReadInvalidFileName) }
        // macOS exposes its temporary folders through /var and /tmp aliases.
        let root = parts.first == "var" || parts.first == "tmp" ? "/private" : "/"
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var current = open(root, flags)
        guard current >= 0 else { throw CocoaError(.fileReadUnknown) }
        for part in parts {
            var next = openat(current, part, flags)
            if next < 0, errno == ENOENT, create {
                mkdirat(current, part, 0o700)
                next = openat(current, part, flags)
            }
            let missing = next < 0 && errno == ENOENT
            close(current)
            if missing && !create { return nil }
            guard next >= 0 else { throw CocoaError(.fileReadUnknown) }
            current = next
        }
        if customDirectory == nil, create {
            var info = stat()
            guard fstat(current, &info) == 0, info.st_uid == geteuid(),
                info.st_mode & 0o777 == 0o700 || fchmod(current, 0o700) == 0
            else {
                close(current)
                throw CocoaError(.fileWriteNoPermission)
            }
        }
        guard let handle = fdopendir(current) else {
            close(current)
            throw CocoaError(.fileReadUnknown)
        }
        self.handle = handle
    }

    deinit { closedir(handle) }

    func readIndex() throws -> HistoryIndex {
        // Only invalid contents are recoverable. An I/O failure must not cause a
        // later save to overwrite a potentially good index and prune its images.
        do {
            guard let data = try withFile(index, maxBytes: HistoryLimits.indexBytes, map)
            else { return HistoryIndex() }
            return try JSONDecoder().decode(HistoryIndex.self, from: data)
        } catch is DecodingError {
            return HistoryIndex(skipped: true)
        } catch CocoaError.fileReadCorruptFile {
            return HistoryIndex(skipped: true)
        }
    }

    func save(_ page: Page, images: [(UUID, CGImage?)], limit: Int) throws {
        guard page.validForHistory else { throw CocoaError(.fileWriteUnknown) }
        var previous = try readIndex()
        if let position = previous.pages.firstIndex(where: { $0.id == page.id }) {
            previous.pages[position] = page
        } else {
            previous.pages.insert(page, at: 0)
        }

        // Count only pages that can be restored. Supplied images can repair shared
        // assets, and publish must still reject an incomplete incoming edit.
        var available: [UUID: Bool] = [:]
        for (id, image) in images where image != nil { available[id] = true }
        var pages: [Page] = []
        for candidate in previous.pages {
            if pages.count == limit { break }
            if candidate.id != page.id {
                let ids = candidate.historyAssets
                for id in ids where available[id] == nil { available[id] = try hasImage(id) }
                guard ids.allSatisfy({ available[$0] == true }) else {
                    previous.skipped = true
                    continue
                }
            }
            pages.append(candidate)
        }

        try publish(pages, images: images)
        if previous.skipped {
            reportHistoryError(String(localized: "Some previous captures could not be recovered from history."))
        }
    }

    func publish(_ pages: [Page], images: [(UUID, CGImage?)]) throws {
        guard pages.allSatisfy(\.validForHistory), Set(pages.map(\.id)).count == pages.count else {
            throw CocoaError(.fileWriteUnknown)
        }
        // Publish the index last. Until then the old snapshot must remain usable.
        let metadata = try JSONEncoder().encode(pages)
        guard metadata.count <= HistoryLimits.indexBytes else { throw CocoaError(.fileWriteUnknown) }
        let retained = Set(pages.flatMap(\.historyAssets))
        var added: [String] = []
        do {
            for (id, supplied) in images where retained.contains(id) {
                let name = id.uuidString + ".png"
                if try hasImage(id) { continue }
                guard let supplied else { throw CocoaError(.fileNoSuchFile) }
                try writePNG(supplied, to: name)
                added.append(name)
            }
            try write(metadata, to: index)
        } catch {
            for name in added { unlinkat(fd, name, 0) }
            throw error
        }
        verified.files = verified.files.filter { retained.contains($0.key) }
        if !prune(keeping: retained) {
            reportHistoryError(String(localized: "Could not remove all expired capture history files."))
        }
    }

    // Always open the current file without following links. Only unchanged,
    // previously decoded files can skip the PNG checksum and ImageIO work.
    private func hasImage(_ id: UUID) throws -> Bool {
        try withPNG(id) { file, info in
            if verified.contains(id, matching: info) { return true }
            return try decode(id, file, info) != nil
        } ?? false
    }

    func image(_ id: UUID) throws -> CGImage? {
        try withPNG(id) { file, info in try decode(id, file, info) }
    }

    private func withPNG<T>(_ id: UUID, _ body: (Int32, stat) throws -> T?) throws -> T? {
        do {
            return try withFile(id.uuidString + ".png", maxBytes: HistoryLimits.pngBytes, body)
        } catch CocoaError.fileReadCorruptFile {
            return nil
        }
    }

    private func decode(_ id: UUID, _ file: Int32, _ info: stat) throws -> CGImage? {
        let image = Self.decodePNG(try map(file, info))
        verified.files[id] = image == nil ? nil : info
        return image
    }

    private static func decodePNG(_ data: Data) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard Self.intactPNG(data), let source = CGImageSourceCreateWithData(data as CFData, options),
            CGImageSourceGetCount(source) == 1,
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int,
            let depth = properties[kCGImagePropertyDepth] as? Int,
            HistoryLimits.fits(width, height, depth: depth),
            let image = CGImageSourceCreateImageAtIndex(source, 0, options),
            image.width == width, image.height == height,
            CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        else { return LongPNG.decode(data) }
        return image
    }

    // ImageIO can return a lazy image with statusComplete even for a truncated
    // stream. Verify chunk boundaries and checksums without decompressing pixels.
    private static func intactPNG(_ data: Data) -> Bool {
        guard data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else { return false }
        return data.withUnsafeBytes { bytes in
            func word(_ offset: Int) -> UInt32 {
                bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian
            }
            var offset = 8
            var hasPixels = false
            while bytes.count - offset >= 12 {
                let length = Int(word(offset))
                guard length <= bytes.count - offset - 12 else { return false }
                let type = word(offset + 4)
                let payload = bytes.baseAddress!.advanced(by: offset + 4).assumingMemoryBound(to: UInt8.self)
                guard crc32(0, payload, UInt32(length + 4)) == word(offset + 8 + length) else { return false }
                if type == 0x49444154 && length > 0 { hasPixels = true }  // IDAT
                offset += length + 12
                if type == 0x49454e44 { return hasPixels && length == 0 && offset == bytes.count }  // IEND
            }
            return false
        }
    }

    func clear() throws {
        // Failure to remove the index must never prevent removal of the images.
        let removedIndex = unlinkat(fd, index, 0) == 0 || errno == ENOENT
        let removedFiles = prune(keeping: [])
        var info = stat()
        let indexGone = fstatat(fd, index, &info, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT
        let remaining = removableFiles(keeping: [])
        guard removedIndex, removedFiles, indexGone, remaining.complete, remaining.names.isEmpty else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private func prune(keeping ids: Set<UUID>) -> Bool {
        let files = removableFiles(keeping: ids)
        var success = files.complete
        for name in files.names {
            if unlinkat(fd, name, 0) != 0 && errno != ENOENT { success = false }
        }
        return success
    }

    // Collect names before changing the directory, and rewind for verification.
    private func removableFiles(keeping ids: Set<UUID>) -> (names: [String], complete: Bool) {
        rewinddir(handle)
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(handle) else { return (names, errno == 0) }
            let count = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(decoding: $0.prefix(count), as: UTF8.self)
            }
            guard name.hasSuffix(".png") || name.hasSuffix(".tmp"),
                let id = UUID(uuidString: String(name.dropLast(4)))
            else { continue }
            if name.hasSuffix(".tmp") || !ids.contains(id) { names.append(name) }
        }
    }

    private func withFile<T>(_ name: String, maxBytes: Int, _ body: (Int32, stat) throws -> T?) throws -> T? {
        let file = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if file < 0, errno == ENOENT { return nil }
        guard file >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnknown) }
        guard info.st_size > 0, info.st_size <= maxBytes else { throw CocoaError(.fileReadCorruptFile) }
        return try body(file, info)
    }

    // ImageIO can retain the mapping and defer decoding until the image is drawn.
    private func map(_ file: Int32, _ info: stat) throws -> Data {
        guard let bytes = mmap(nil, Int(info.st_size), PROT_READ, MAP_PRIVATE, file, 0),
            bytes != MAP_FAILED
        else { throw CocoaError(.fileReadUnknown) }
        return Data(bytesNoCopy: bytes, count: Int(info.st_size), deallocator: .unmap)
    }

    private func writePNG(_ image: CGImage, to name: String) throws {
        guard HistoryLimits.fits(image.width, image.height, depth: image.bitsPerComponent) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let buffer = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination), buffer.length <= HistoryLimits.pngBytes else {
            throw CocoaError(.fileWriteUnknown)
        }
        try write(buffer as Data, to: name)
    }

    private func write(_ data: Data, to name: String) throws {
        let temp = UUID().uuidString + ".tmp"
        let file = openat(fd, temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { unlinkat(fd, temp, 0) }
        let output = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        try output.write(contentsOf: data)
        try output.close()
        guard renameat(fd, temp, fd, name) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}
