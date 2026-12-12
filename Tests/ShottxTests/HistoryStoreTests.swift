import CoreGraphics
import Foundation
import ImageIO
import XCTest

@testable import Shottx

final class HistoryStoreTests: XCTestCase {
    private let files = FileManager.default
    private let crop = CGRect(x: 1, y: 0, width: 3, height: 2)

    private func temporaryFolder() throws -> URL {
        let root = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root.appending(path: "History", directoryHint: .isDirectory)
    }

    private func image(width: Int = 5) throws -> CGImage {
        let gray = CGColorSpaceCreateDeviceGray()
        let data = Data(repeating: 255, count: width * 2)
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        return try XCTUnwrap(
            CGImage(
                width: width, height: 2, bitsPerComponent: 8, bitsPerPixel: 8,
                bytesPerRow: width, space: gray, bitmapInfo: [], provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    private func storedPNGs(_ directory: URL) throws -> Set<UUID> {
        let names = try files.contentsOfDirectory(atPath: directory.path)
        return Set(names.filter { $0.hasSuffix(".png") }.compactMap { UUID(uuidString: String($0.dropLast(4))) })
    }

    private func expectHistoryError(omitting secrets: [String], during operation: () -> Void) {
        // Finish delivery of notifications queued by earlier tests before observing.
        let drained = expectation(description: "Earlier notifications delivered")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)

        let received = expectation(description: "History error")
        let observer = NotificationCenter.default.addObserver(
            forName: Notification.Name("HistoryError"), object: nil, queue: nil
        ) { note in
            defer { received.fulfill() }
            XCTAssertTrue(Thread.isMainThread)
            guard let message = note.object as? String else { return XCTFail("Missing error message") }
            XCTAssertFalse(message.isEmpty)
            for secret in secrets { XCTAssertFalse(message.contains(secret)) }
            XCTAssertNil(note.userInfo)
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        operation()
        wait(for: [received], timeout: 2)
    }

    func testRoundTripEditablePageAndOnlyReferencedImages() throws {
        let directory = try temporaryFolder()
        let store = HistoryStore(directory: directory)
        let overlay = UUID()
        let mark = Mark(
            tool: .overlay, a: .zero, b: CGPoint(x: 2, y: 1), opacity: 0.75,
            asset: overlay, turns: 1)
        let page = Page(base: UUID(), crop: crop, marks: [mark], scale: 2, source: "Preview")
        store.record(
            page, assets: [page.base: try image(), overlay: try image(width: 2), UUID(): try image()], limit: 3)
        store.flush()

        let attrs = try files.attributesOfItem(atPath: directory.path)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try storedPNGs(directory), [page.base, overlay])
        for file in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            let attributes = try files.attributesOfItem(atPath: file.path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        }

        let (loaded, images) = try XCTUnwrap(HistoryStore(directory: directory).load().first)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(try encoder.encode(loaded), try encoder.encode(page))
        XCTAssertEqual(Set(images.keys), [page.base, overlay])
        XCTAssertEqual(images[overlay]?.width, 2)
        let base = try XCTUnwrap(images[page.base])
        store.clear()
        // A loaded image must still draw after its PNG has been evicted.
        let context = try XCTUnwrap(
            CGContext(
                data: nil, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        context.draw(base, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertEqual(context.data?.load(as: UInt8.self), 255)
    }

    func testEditingDoesNotReorderOrRewriteSharedAssets() throws {
        let directory = try temporaryFolder()
        let store = HistoryStore(directory: directory)
        let shared = UUID()
        let overlay = Mark(tool: .overlay, a: .zero, b: CGPoint(x: 2, y: 2), asset: shared)
        var oldest = Page(base: UUID(), crop: crop, marks: [overlay])
        let second = Page(base: shared, crop: crop)
        let newest = Page(base: UUID(), crop: crop)
        store.record(oldest, assets: [oldest.base: try image(), shared: try image(width: 6)], limit: 2)
        store.record(second, assets: [:], limit: 2)
        oldest.source = "Edited"
        store.record(oldest, assets: [oldest.base: try image(width: 9)], limit: 2)
        let loaded = store.load()
        XCTAssertEqual(loaded.map { $0.0.id }, [second.id, oldest.id])
        XCTAssertEqual(loaded.last?.0.source, "Edited")
        XCTAssertEqual(loaded.last?.1[oldest.base]?.width, 5)
        XCTAssertEqual(loaded.first?.1[shared]?.width, 6)
        XCTAssertTrue(loaded.first?.1[shared] === loaded.last?.1[shared])

        store.record(newest, assets: [newest.base: try image()], limit: 2)
        XCTAssertEqual(store.load().map { $0.0.id }, [newest.id, second.id])
        XCTAssertEqual(try storedPNGs(directory), [newest.base, shared])
        store.record(second, assets: [:], limit: 1)
        XCTAssertEqual(store.load().map { $0.0.id }, [newest.id])
        XCTAssertEqual(try storedPNGs(directory), [newest.base])
    }

    func testIncompleteEditPreservesPriorSnapshotAndRemovingOverlayPrunesIt() throws {
        let directory = try temporaryFolder()
        let store = HistoryStore(directory: directory)
        let overlay = UUID()
        let original = Page(
            base: UUID(), crop: crop, marks: [Mark(tool: .overlay, a: .zero, b: .zero, asset: overlay)])
        store.record(original, assets: [original.base: try image(), overlay: try image()], limit: 2)
        var edit = original
        edit.base = UUID()
        edit.marks[0].asset = UUID()
        store.record(edit, assets: [edit.base: try image()], limit: 2)
        XCTAssertEqual(store.load().first?.0.base, original.base)
        XCTAssertEqual(try storedPNGs(directory), [original.base, overlay])

        edit.marks = []
        store.record(edit, assets: [edit.base: try image()], limit: 2)
        XCTAssertEqual(store.load().first?.0.base, edit.base)
        XCTAssertEqual(try storedPNGs(directory), [edit.base])
    }

    func testMissingAssetSkipsOnlyAffectedPageAndCanBeRestored() throws {
        let directory = try temporaryFolder()
        let store = HistoryStore(directory: directory)
        let first = Page(base: UUID(), crop: crop)
        let second = Page(base: UUID(), crop: crop)
        store.record(first, assets: [first.base: try image()], limit: 2)
        store.record(second, assets: [second.base: try image()], limit: 2)
        store.flush()
        try files.removeItem(at: directory.appending(path: second.base.uuidString + ".png"))
        XCTAssertEqual(store.load().map { $0.0.id }, [first.id])

        let reopened = HistoryStore(directory: directory)
        reopened.record(second, assets: [second.base: try image()], limit: 2)
        XCTAssertEqual(store.load().map { $0.0.id }, [second.id, first.id])
    }

    func testMissingCaptureDoesNotEvictRestoredAnnotationsOnNextSave() throws {
        let directory = try temporaryFolder()
        let store = HistoryStore(directory: directory)
        let first = Page(
            base: UUID(), crop: crop, marks: [Mark(tool: .text, a: .zero, b: .zero, text: "Keep me")])
        let second = Page(
            base: UUID(), crop: crop, marks: [Mark(tool: .text, a: .zero, b: .zero, text: "Missing")])
        store.record(first, assets: [first.base: try image()], limit: 2)
        store.record(second, assets: [second.base: try image()], limit: 2)
        store.flush()
        try files.removeItem(at: directory.appending(path: second.base.uuidString + ".png"))

        let reopened = HistoryStore(directory: directory)
        XCTAssertEqual(reopened.load().map { $0.0.id }, [first.id])
        let latest = Page(base: UUID(), crop: crop)
        reopened.record(latest, assets: [latest.base: try image()], limit: 2)
        reopened.flush()

        let index = try Data(contentsOf: directory.appending(path: "pages.json"))
        XCTAssertEqual(try JSONDecoder().decode([Page].self, from: index).map(\.id), [latest.id, first.id])
        XCTAssertEqual(try storedPNGs(directory), [latest.base, first.base])
        let restored = HistoryStore(directory: directory).load()
        XCTAssertEqual(restored.map { $0.0.id }, [latest.id, first.id])
        XCTAssertEqual(restored.last?.0.marks.first?.text, "Keep me")
    }

    func testOverlayCorruptedAfterRestoreDoesNotConsumeRetentionSlot() throws {
        let directory = try temporaryFolder()
        let store = HistoryStore(directory: directory)
        let first = Page(base: UUID(), crop: crop)
        let overlay = UUID()
        let second = Page(
            base: first.base, crop: crop, marks: [Mark(tool: .overlay, a: .zero, b: .zero, asset: overlay)])
        store.record(first, assets: [first.base: try image()], limit: 2)
        store.record(second, assets: [overlay: try image()], limit: 2)
        XCTAssertEqual(store.load().count, 2)

        let url = directory.appending(path: overlay.uuidString + ".png")
        var damaged = try Data(contentsOf: url)
        let idat = try XCTUnwrap(damaged.range(of: Data("IDAT".utf8)))
        damaged[idat.upperBound] ^= 1
        try damaged.write(to: url, options: .atomic)
        let latest = Page(base: UUID(), crop: crop)
        store.record(latest, assets: [latest.base: try image()], limit: 2)
        XCTAssertEqual(store.load().map { $0.0.id }, [latest.id, first.id])
        XCTAssertEqual(try storedPNGs(directory), [latest.base, first.base])
    }

    func testUnreadablePriorImageAbortsRetentionWithoutPublishingOrPruning() throws {
        let directory = try temporaryFolder()
        let store = HistoryStore(directory: directory)
        let first = Page(base: UUID(), crop: crop)
        let second = Page(base: UUID(), crop: crop)
        store.record(first, assets: [first.base: try image()], limit: 2)
        store.record(second, assets: [second.base: try image()], limit: 2)
        store.flush()
        let index = directory.appending(path: "pages.json")
        let prior = try Data(contentsOf: index)
        let png = directory.appending(path: second.base.uuidString + ".png")
        let saved = directory.deletingLastPathComponent().appending(path: "saved.png")
        try files.moveItem(at: png, to: saved)
        try files.createSymbolicLink(at: png, withDestinationURL: saved)
        XCTAssertEqual(store.load().map { $0.0.id }, [first.id])

        let latest = Page(base: UUID(), crop: crop)
        let replacement = try image()
        expectHistoryError(omitting: [directory.path, png.lastPathComponent]) {
            store.record(latest, assets: [latest.base: replacement], limit: 2)
            store.flush()
        }
        XCTAssertEqual(try Data(contentsOf: index), prior)
        XCTAssertEqual(try storedPNGs(directory), [second.base, first.base])
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: png.path), saved.path)
    }

    func testMalformedEntriesDoNotHideGoodPagesOrPreventSubsequentEdits() throws {
        let directory = try temporaryFolder()
        let store = HistoryStore(directory: directory)
        let first = Page(base: UUID(), crop: crop)
        var second = Page(base: first.base, crop: CGRect(x: -4, y: -1, width: 9, height: 4))
        store.record(first, assets: [first.base: try image()], limit: 3)
        store.flush()

        let index = directory.appending(path: "pages.json")
        let encoder = JSONEncoder()
        let good = try String(decoding: encoder.encode(first), as: UTF8.self)
        let other = try String(decoding: encoder.encode(second), as: UTF8.self)
        let mixed = #"[\#(good),null,42,{"id":"private text"},[],\#(other),\#(good)]"#
        try Data(mixed.utf8).write(to: index)
        expectHistoryError(omitting: ["private text", first.base.uuidString, directory.path]) {
            XCTAssertEqual(store.load().map { $0.0.id }, [first.id, second.id])
        }
        XCTAssertEqual(try Data(contentsOf: index), Data(mixed.utf8))
        second.source = "Edited"
        store.record(second, assets: [:], limit: 3)
        let loaded = store.load()
        XCTAssertEqual(loaded.map { $0.0.id }, [first.id, second.id])
        XCTAssertEqual(loaded.last?.0.source, second.source)
        XCTAssertEqual(try JSONDecoder().decode([Page].self, from: Data(contentsOf: index)).count, 2)
    }

    func testRejectsUnsafeCropScaleAndMarkValuesIndependently() throws {
        let directory = try temporaryFolder()
        let store = HistoryStore(directory: directory)
        let valid = Page(
            base: UUID(), crop: CGRect(x: -10, y: 1, width: 10_000, height: 9_000),
            marks: [Mark(tool: .pen, a: .zero, b: .zero, points: [CGPoint(x: -1.5, y: 3)])])
        store.record(valid, assets: [valid.base: try image()], limit: 30)
        store.flush()

        let extreme = CGPoint(x: 1e100, y: -1e100)
        var invalid = [
            CGRect.zero, CGRect(x: 0, y: 0, width: -1, height: 1),
            CGRect(x: 0, y: 0, width: 400_001, height: 1),
            CGRect(x: 0, y: 0, width: 10_000, height: 9_001),
            CGRect(origin: extreme, size: crop.size),
        ].map { Page(base: valid.base, crop: $0) }
        invalid += [0, -1, 1e-100, 1e100].map { Page(base: valid.base, crop: crop, scale: $0) }
        let marks = [
            Mark(tool: .line, a: extreme, b: .zero),
            Mark(tool: .ruler, a: .zero, b: extreme),
            Mark(tool: .pen, a: .zero, b: .zero, points: [.zero, extreme]),
            Mark(tool: .arrow, a: .zero, b: .zero, bend: extreme),
            Mark(tool: .rect, a: .zero, b: .zero, weight: 1e100),
            Mark(tool: .text, a: .zero, b: .zero, weight: -1),
            Mark(tool: .rect, a: .zero, b: .zero, opacity: 1.5),
            Mark(tool: .rect, a: .zero, b: .zero, style: Int.max),
            Mark(tool: .counter, a: .zero, b: .zero, text: String(Int.max)),
            Mark(tool: .text, a: .zero, b: .zero, turns: Int.max),
        ]
        invalid += marks.map { Page(base: valid.base, crop: crop, marks: [$0]) }
        try JSONEncoder().encode(invalid + [valid]).write(to: directory.appending(path: "pages.json"))
        XCTAssertEqual(store.load().map { $0.0.id }, [valid.id])
    }

    func testInvalidSaveReportsErrorAndPreservesPriorSnapshot() throws {
        let directory = try temporaryFolder()
        let store = HistoryStore(directory: directory)
        var page = Page(base: UUID(), crop: crop, source: "Personal capture")
        store.record(page, assets: [page.base: try image()], limit: 1)
        store.flush()
        page.scale = .nan
        page.marks = [Mark(tool: .text, a: .zero, b: .zero, text: "Private annotation")]
        expectHistoryError(omitting: [directory.path, page.source, page.marks[0].text, page.id.uuidString]) {
            store.record(page, assets: [:], limit: 1)
            store.flush()
        }
        XCTAssertEqual(store.load().first?.0.scale, 1)
    }

    func testBrokenEmptyAndOversizedIndexesRecoverOnNextSuccessfulSave() throws {
        let directory = try temporaryFolder()
        let store = HistoryStore(directory: directory)
        let index = directory.appending(path: "pages.json")
        let page = Page(base: UUID(), crop: crop)
        store.record(page, assets: [page.base: try image()], limit: 2)
        store.flush()
        var oversized = try Data(contentsOf: index)
        oversized.append(Data(repeating: 32, count: 8 * 1024 * 1024))
        for broken in [Data(), Data("[{".utf8), Data("{}".utf8), oversized] {
            try broken.write(to: index, options: .atomic)
            XCTAssertTrue(store.load().isEmpty)
            store.record(Page(base: UUID(), crop: crop), assets: [:], limit: 2)
            store.flush()
            XCTAssertEqual(try Data(contentsOf: index), broken)
            store.record(page, assets: [page.base: try image()], limit: 2)
            XCTAssertEqual(store.load().map { $0.0.id }, [page.id])
            XCTAssertEqual(try JSONDecoder().decode([Page].self, from: Data(contentsOf: index)).count, 1)
        }
    }

    func testReadAndWriteHonorMaximumEntryCount() throws {
        let directory = try temporaryFolder()
        let store = HistoryStore(directory: directory)
        let base = UUID()
        let pages = (0..<112).map { _ in Page(base: base, crop: crop) }
        store.record(pages[0], assets: [base: try image()], limit: Int.max)
        store.flush()
        let index = directory.appending(path: "pages.json")
        try JSONEncoder().encode(pages).write(to: index)
        XCTAssertEqual(store.load().map { $0.0.id }, pages.prefix(100).map(\.id))
        let latest = Page(base: base, crop: crop)
        store.record(latest, assets: [:], limit: Int.max)
        store.flush()
        let saved = try JSONDecoder().decode([Page].self, from: Data(contentsOf: index))
        XCTAssertEqual(saved.map(\.id), [latest.id] + pages.prefix(99).map(\.id))
    }

    func testOversizedSaveDoesNotPublishAnUnreadableIndexOrEvictAssets() throws {
        let directory = try temporaryFolder()
        let store = HistoryStore(directory: directory)
        let original = Page(base: UUID(), crop: crop)
        store.record(original, assets: [original.base: try image()], limit: 1)
        store.flush()
        let index = directory.appending(path: "pages.json")
        let prior = try Data(contentsOf: index)
        let large = Page(base: UUID(), crop: crop, source: String(repeating: "x", count: 8 * 1024 * 1024))
        store.record(large, assets: [large.base: try image()], limit: 1)
        store.flush()
        XCTAssertEqual(try Data(contentsOf: index), prior)
        XCTAssertEqual(try storedPNGs(directory), [original.base])
        XCTAssertEqual(store.load().map { $0.0.id }, [original.id])
    }

    func testCorruptPNGsAreSkippedAndRepairedUsingSuppliedImages() throws {
        let directory = try temporaryFolder()
        let store = HistoryStore(directory: directory)
        let original = Page(base: UUID(), crop: crop)
        let overlay = UUID()
        let edited = Page(
            base: original.base, crop: crop,
            marks: [
                Mark(tool: .overlay, a: .zero, b: CGPoint(x: 2, y: 1), asset: overlay)
            ])
        store.record(original, assets: [original.base: try image()], limit: 2)
        store.record(edited, assets: [overlay: try image(width: 2)], limit: 2)
        store.flush()
        let url = directory.appending(path: overlay.uuidString + ".png")
        let png = try Data(contentsOf: url)
        var damaged = png
        let idat = try XCTUnwrap(damaged.range(of: Data("IDAT".utf8)))
        damaged[idat.upperBound] ^= 1
        for bad in [Data(), Data("not a PNG".utf8), Data(png.dropLast(12)), damaged] {
            try bad.write(to: url, options: .atomic)
            XCTAssertEqual(store.load().map { $0.0.id }, [original.id])
            store.record(edited, assets: [overlay: try image(width: 7)], limit: 2)
            let loaded = store.load()
            XCTAssertEqual(loaded.map { $0.0.id }, [edited.id, original.id])
            XCTAssertEqual(loaded.first?.1[overlay]?.width, 7)
        }
    }

    func testOversizedImageIsRejectedOnSaveAndRestore() throws {
        let directory = try temporaryFolder()
        let store = HistoryStore(directory: directory)
        let first = Page(base: UUID(), crop: crop)
        let second = Page(base: UUID(), crop: crop)
        let oversized = try image(width: 400_001)
        store.record(first, assets: [first.base: try image()], limit: 1)
        store.record(second, assets: [second.base: oversized], limit: 1)
        XCTAssertEqual(store.load().map { $0.0.id }, [first.id])
        XCTAssertEqual(try storedPNGs(directory), [first.base])

        // A real, narrow PNG can exceed the dimension limit without using much memory.
        let url = directory.appending(path: first.base.uuidString + ".png")
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, oversized, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        XCTAssertTrue(store.load().isEmpty)
        store.record(first, assets: [first.base: try image()], limit: 1)
        XCTAssertEqual(store.load().first?.1[first.base]?.width, 5)
    }

    func testClearAttemptsEveryRemovalAndReportsRemainingFiles() throws {
        let directory = try temporaryFolder()
        let store = HistoryStore(directory: directory)
        let page = Page(base: UUID(), crop: crop)
        store.record(page, assets: [page.base: try image()], limit: 1)
        store.flush()
        // Directories cannot be unlinked as files, even when tests run as root.
        let index = directory.appending(path: "pages.json")
        try files.removeItem(at: index)
        try files.createDirectory(at: index, withIntermediateDirectories: false)
        let blocked = directory.appending(path: UUID().uuidString + ".png")
        try files.createDirectory(at: blocked, withIntermediateDirectories: false)
        let other = directory.appending(path: "unrelated.tmp")
        try Data([42]).write(to: other)
        let linked = directory.appending(path: UUID().uuidString + ".png")
        try files.createSymbolicLink(at: linked, withDestinationURL: other)
        try Data([1]).write(to: directory.appending(path: UUID().uuidString + ".tmp"))
        expectHistoryError(omitting: [directory.path, blocked.lastPathComponent]) { store.clear() }
        XCTAssertEqual(
            Set(try files.contentsOfDirectory(atPath: directory.path)),
            [index.lastPathComponent, blocked.lastPathComponent, other.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: other), Data([42]))

        try files.removeItem(at: index)
        try Data([2]).write(to: directory.appending(path: UUID().uuidString + ".png"))
        expectHistoryError(omitting: [directory.path, blocked.lastPathComponent]) {
            store.record(page, assets: [:], limit: 0)
            store.flush()
        }
        XCTAssertEqual(
            Set(try files.contentsOfDirectory(atPath: directory.path)),
            [blocked.lastPathComponent, other.lastPathComponent])
    }

    func testZeroLimitAndClearDrainPendingWritesAndPreserveUnrelatedFiles() throws {
        let directory = try temporaryFolder()
        let store = HistoryStore(directory: directory)
        let page = Page(base: UUID(), crop: crop)
        store.record(page, assets: [:], limit: 0)
        store.flush()
        XCTAssertFalse(files.fileExists(atPath: directory.path))
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        let other = directory.appending(path: "unrelated.png")
        try Data([42]).write(to: other)
        store.record(page, assets: [page.base: try image()], limit: 1)
        store.record(page, assets: [:], limit: 0)
        XCTAssertTrue(store.load().isEmpty)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: directory.path), [other.lastPathComponent])
        store.record(page, assets: [page.base: try image()], limit: 1)
        store.clear()
        XCTAssertTrue(store.load().isEmpty)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: directory.path), [other.lastPathComponent])
    }

    func testSymlinkedFoldersAndFilesCannotRedirectHistory() throws {
        let directory = try temporaryFolder()
        let store = HistoryStore(directory: directory)
        let page = Page(base: UUID(), crop: crop)
        store.record(page, assets: [page.base: try image()], limit: 1)
        store.flush()
        let root = directory.deletingLastPathComponent()
        let alias = root.appending(path: "alias")
        try files.createSymbolicLink(at: alias, withDestinationURL: directory)
        let linked = HistoryStore(directory: alias)
        XCTAssertTrue(linked.load().isEmpty)
        linked.clear()
        let nested = HistoryStore(directory: alias.appending(path: "nested"))
        nested.record(page, assets: [page.base: try image()], limit: 1)
        nested.flush()
        XCTAssertFalse(files.fileExists(atPath: directory.appending(path: "nested").path))
        XCTAssertEqual(store.load().first?.0.id, page.id)

        for name in [page.base.uuidString + ".png", "pages.json"] {
            let original = directory.appending(path: name)
            let outside = root.appending(path: name)
            try files.moveItem(at: original, to: outside)
            let contents = try Data(contentsOf: outside)
            try files.createSymbolicLink(at: original, withDestinationURL: outside)
            XCTAssertTrue(store.load().isEmpty)
            let replacement = try image(width: 9)
            expectHistoryError(omitting: [directory.path, outside.path, name]) {
                store.record(page, assets: [page.base: replacement], limit: 1)
                store.flush()
            }
            XCTAssertEqual(try Data(contentsOf: outside), contents)
            XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: original.path), outside.path)
            try files.removeItem(at: original)
            try files.moveItem(at: outside, to: original)
        }
    }

    func testEmptyReplacementPreservesHistoryWhenIndexIsSymlinked() throws {
        try assertReplacementPreservesHistoryWithSymlinkedIndex([])
    }

    func testNonemptyReplacementPreservesHistoryWhenIndexIsSymlinked() throws {
        try assertReplacementPreservesHistoryWithSymlinkedIndex([Document(try image(width: 7))])
    }

    private func assertReplacementPreservesHistoryWithSymlinkedIndex(_ replacement: [Document]) throws {
        let directory = try temporaryFolder()
        let store = HistoryStore(directory: directory)
        let overlay = UUID()
        let page = Page(
            base: UUID(), crop: crop, marks: [Mark(tool: .overlay, a: .zero, b: .zero, asset: overlay)])
        store.record(page, assets: [page.base: try image(), overlay: try image(width: 2)], limit: 1)
        store.flush()

        let index = directory.appending(path: "pages.json")
        let outside = directory.deletingLastPathComponent().appending(path: "pages.json")
        let priorIndex = try Data(contentsOf: index)
        let pngs = [page.base, overlay].map { directory.appending(path: $0.uuidString + ".png") }
        let priorImages = try pngs.map { try Data(contentsOf: $0) }
        try files.moveItem(at: index, to: outside)
        try files.createSymbolicLink(at: index, withDestinationURL: outside)

        expectHistoryError(omitting: [directory.path, outside.path, page.base.uuidString]) {
            store.replaceHistory(with: replacement)
            store.flush()
        }
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: index.path), outside.path)
        XCTAssertEqual(try Data(contentsOf: outside), priorIndex)
        XCTAssertEqual(try storedPNGs(directory), [page.base, overlay])
        XCTAssertEqual(try pngs.map { try Data(contentsOf: $0) }, priorImages)
    }

    func testChangingLimitReplacesExactOrderWithoutRenamingOrDuplicatingPages() throws {
        let store = HistoryStore(directory: try temporaryFolder())
        let recent = Document(try image())
        let active = Document(try image(width: 7))
        let retained = [recent, active].map { $0.page.id }
        store.replaceHistory(with: [recent, active])
        store.replaceHistory(with: [recent, active])
        XCTAssertEqual(store.load().map { $0.0.id }, retained)
        store.replaceHistory(with: [active])
        XCTAssertEqual(store.load().map { $0.0.id }, [retained[1]])
        store.replaceHistory(with: [])
        XCTAssertTrue(store.load().isEmpty)
    }
}
