import CoreGraphics
import Foundation
import ImageIO
import XCTest

@testable import Shottx

@MainActor
final class LibraryStateTests: XCTestCase {
    private var model: LibraryModel!
    private var folder: URL!
    private let files = FileManager.default
    private var requests: [String] = []

    // Run the concurrent edit inside the recognition call so its result arrives
    // after the edit, independently of Vision speed or filesystem event latency.
    private var recognize: @MainActor (LibraryFile) async throws -> String? = { _ in
        XCTFail("Unexpected OCR request")
        return nil
    }

    override func setUp() async throws {
        folder = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        model = LibraryModel(
            folder: folder,
            recognize: { [weak self] file in
                guard let self else { return nil }
                requests.append(file.name)
                do {
                    return try await recognize(file)
                } catch {
                    XCTFail("Fixture edit failed: \(error)")
                    return nil
                }
            }
        ) { _ in XCTFail("Unexpected open") }
    }

    override func tearDown() async throws {
        model?.close()
        if let folder { try files.removeItem(at: folder) }
    }

    @discardableResult
    private func fixture(_ name: String, bytes: Int = 1, modified: TimeInterval = 0) throws -> URL {
        let url = folder.appending(path: name)
        try Data(repeating: 0, count: bytes).write(to: url)
        let date = Date(timeIntervalSince1970: 1_700_000_000 + modified)
        try files.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        return url
    }

    private func refresh() async {
        // Deliberately skip start(), which would subscribe to real filesystem events.
        model.refresh()
        await model.scan?.value
        XCTAssertNil(model.loadError)
    }

    private func index() async {
        model.startIndexing()
        // A changed file can schedule a rescan and another batch.
        for _ in 0..<8 {
            guard let task = model.scan ?? model.worker else { return }
            await task.value
        }
        XCTFail("Library kept scheduling work")
    }

    func testFirstImageEnablesIndexingEvenWhenSearchHasNoMatches() async throws {
        await refresh()
        XCTAssertFalse(model.canIndex)
        model.startIndexing()
        XCTAssertFalse(model.indexing)
        model.query = "receipt"
        let image = try fixture("Sun.png")
        await refresh()
        XCTAssertTrue(model.visible.isEmpty)
        XCTAssertTrue(model.canIndex)
        XCTAssertNil(model.worker)
        XCTAssertTrue(requests.isEmpty)

        recognize = { [unowned self] _ in
            XCTAssertTrue(model.isIndexingFiles)
            return "Receipt total"
        }
        await index()
        XCTAssertFalse(model.isIndexingFiles)
        XCTAssertEqual(model.visible.map(\.name), ["Sun.png"])
        model.stopIndexing(clear: true)
        XCTAssertTrue(model.visible.isEmpty)
        try files.removeItem(at: image)
        await refresh()
        XCTAssertFalse(model.canIndex)
        try fixture("New.png")
        await refresh()
        XCTAssertTrue(model.canIndex)
        XCTAssertNil(model.worker)
        XCTAssertEqual(requests, ["Sun.png"])
    }

    func testQuickOpenUsesVisibleSelectionOrFirstSortedMatchWithoutPreselecting() async throws {
        try fixture("Shot 2.png", modified: 1)
        try fixture("Shot 10.png", modified: 2)
        try fixture("Other.png", modified: 3)
        await refresh()
        let first = try XCTUnwrap(model.files.first { $0.name == "Shot 2.png" })
        let second = try XCTUnwrap(model.files.first { $0.name == "Shot 10.png" })
        var opened: [URL] = []
        model.open = { opened.append($0) }
        model.query = " \n "
        XCTAssertFalse(model.hasQuery)
        model.query = "  SHOT  "
        XCTAssertTrue(model.hasQuery)
        XCTAssertEqual(model.openTarget, second)
        XCTAssertNil(model.selection)
        XCTAssertNil(model.pendingTrash)
        model.sort = .name
        model.openImage(try XCTUnwrap(model.openTarget))
        XCTAssertEqual(model.selection, first)
        model.sort = .newest
        XCTAssertEqual(model.visible.first, second)
        model.openImage(try XCTUnwrap(model.openTarget))
        model.query = "10"
        XCTAssertNil(model.selection)
        model.openImage(try XCTUnwrap(model.openTarget))
        model.query = "missing"
        XCTAssertNil(model.openTarget)
        XCTAssertEqual(opened, [first.url, first.url, second.url])
        XCTAssertTrue(requests.isEmpty)
    }

    private func selectApproval() async throws -> LibraryFile {
        try fixture("ATLAS.png", modified: 2)
        try fixture("042.png", modified: 1)
        await refresh()
        model.query = "ATLAS"
        recognize = { file in file.name == "ATLAS.png" ? "DRAFT" : "ATLAS APPROVED" }
        await index()
        XCTAssertEqual(model.visible.map(\.name), ["ATLAS.png", "042.png"])
        let approval = try XCTUnwrap(model.visible.last)
        model.selection = approval
        return approval
    }

    private func supportsGeneration(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.generationIdentifierKey]).generationIdentifier) != nil
    }

    func testRenamedTextMatchWaitsForFreshOCRThenOpensOnlyTheChosenImage() async throws {
        let approval = try await selectApproval()
        let canVerify = supportsGeneration(approval.url)
        let renamed = approval.url.deletingLastPathComponent().appending(path: "Signed.png")
        var opened: [URL] = []
        model.open = { opened.append($0) }
        recognize = { [unowned self] file in
            XCTAssertEqual(file.name, "Signed.png")
            XCTAssertEqual(model.visible.map(\.name), ["ATLAS.png"])
            XCTAssertNil(model.selection)
            XCTAssertNil(model.openTarget)
            return "ATLAS APPROVED"
        }
        try files.moveItem(at: approval.url, to: renamed)
        await refresh()
        await model.worker?.value
        XCTAssertEqual(requests, ["ATLAS.png", "042.png", "Signed.png"])
        XCTAssertEqual(model.visible.map(\.name), ["ATLAS.png", "Signed.png"])
        guard canVerify else {
            XCTAssertNil(model.openTarget)
            return
        }
        XCTAssertEqual(model.selection?.url, renamed)
        model.openImage(try XCTUnwrap(model.openTarget))
        XCTAssertEqual(opened, [renamed])
    }

    func testCanceledRenameIndexingCannotOpenDraftAndReselectionWinsOnResume() async throws {
        let approval = try await selectApproval()
        let draft = try XCTUnwrap(model.visible.first)
        recognize = { [unowned self] _ in
            model.stopIndexing()
            XCTAssertTrue(Task.isCancelled)
            return "ATLAS APPROVED"
        }
        try files.moveItem(at: approval.url, to: folder.appending(path: "Signed.png"))
        await refresh()
        await model.worker?.value
        XCTAssertEqual(model.visible, [draft])
        XCTAssertNil(model.openTarget)
        model.sort = .oldest
        await refresh()
        XCTAssertNil(model.openTarget)

        XCTAssertTrue(model.move(.down, layout: LibraryLayout(width: 380, list: true, size: 1)))
        XCTAssertEqual(model.openTarget, draft)
        recognize = { _ in "ATLAS APPROVED" }
        await index()
        XCTAssertEqual(model.visible.first?.name, "Signed.png")
        XCTAssertEqual(model.selection, draft)
        XCTAssertEqual(model.openTarget, draft)
    }

    func testFreshQueryCancelsPendingRenameAndRestoresFirstResultBehavior() async throws {
        let approval = try await selectApproval()
        recognize = { [unowned self] _ in
            XCTAssertNil(model.openTarget)
            model.query = "DRAFT"
            XCTAssertEqual(model.openTarget?.name, "ATLAS.png")
            model.query = "ATLAS"
            return "ATLAS APPROVED"
        }
        try files.moveItem(at: approval.url, to: folder.appending(path: "Signed.png"))
        await refresh()
        await model.worker?.value
        XCTAssertEqual(model.visible.count, 2)
        XCTAssertNil(model.selection)
        XCTAssertEqual(model.openTarget?.name, "ATLAS.png")
    }

    func testRenamedImageWithNoFreshTextMatchDoesNotOpenDraft() async throws {
        let approval = try await selectApproval()
        recognize = { _ in "Unrelated" }
        try files.moveItem(at: approval.url, to: folder.appending(path: "Signed.png"))
        await refresh()
        await model.worker?.value
        XCTAssertEqual(model.indexed, 2)
        XCTAssertEqual(model.visible.map(\.name), ["ATLAS.png"])
        XCTAssertNil(model.selection)
        model.query = "  ATLAS  "
        XCTAssertNil(model.openTarget)
        model.query = ""
        XCTAssertEqual(model.openTarget?.name, "ATLAS.png")
    }

    func testRenameWithSameLengthEditAndRestoredDateRequiresNewChoice() async throws {
        let approval = try await selectApproval()
        let handle = try FileHandle(forWritingTo: approval.url)
        try handle.write(contentsOf: Data([1]))
        try handle.close()
        try files.setAttributes([.modificationDate: approval.modified], ofItemAtPath: approval.url.path)
        try files.moveItem(at: approval.url, to: folder.appending(path: "Signed.png"))
        await refresh()
        await model.worker?.value
        let edited = try XCTUnwrap(model.visible.first { $0.name == "Signed.png" })
        XCTAssertEqual(edited.inode, approval.inode)
        XCTAssertEqual(edited.bytes, approval.bytes)
        XCTAssertEqual(edited.modified, approval.modified)
        XCTAssertNil(model.selection)
        XCTAssertNil(model.openTarget)
    }

    func testRemovingOneHardLinkCannotSelectTheSurvivingName() async throws {
        let original = try fixture("A.png")
        try files.linkItem(at: original, to: folder.appending(path: "B.png"))
        await refresh()
        let choice = try XCTUnwrap(model.files.first { $0.name == "A.png" })
        model.selection = choice
        try files.removeItem(at: original)
        await refresh()
        XCTAssertEqual(model.visible.map(\.name), ["B.png"])
        XCTAssertEqual(model.visible.first?.inode, choice.inode)
        XCTAssertNil(model.selection)
        XCTAssertNil(model.openTarget)
    }

    func testReplacementMatchingSameTextRequiresNewChoice() async throws {
        let approval = try await selectApproval()
        try Data([1]).write(to: approval.url, options: .atomic)
        await refresh()
        await model.worker?.value
        XCTAssertEqual(model.visible.count, 2)
        let replacement = try XCTUnwrap(model.visible.first { $0.url == approval.url })
        XCTAssertNotEqual(replacement, approval)
        XCTAssertNil(model.selection)
        XCTAssertNil(model.openTarget)
        model.selection = replacement
        XCTAssertEqual(model.openTarget, replacement)
        try files.removeItem(at: replacement.url)
        await refresh()
        XCTAssertEqual(model.visible.map(\.name), ["ATLAS.png"])
        XCTAssertNil(model.openTarget)
        model.query = "DRAFT"
        XCTAssertEqual(model.openTarget?.name, "ATLAS.png")
    }

    func testOpeningStaleVersionRescansWithoutOpeningReplacementOrRemovedFile() async throws {
        let url = try fixture("Shot.png")
        await refresh()
        let original = try XCTUnwrap(model.openTarget)
        model.selection = original
        let contents = Data([4, 3, 2, 1])
        try contents.write(to: url, options: .atomic)
        model.openImage(original)
        await model.scan?.value
        XCTAssertNil(model.selection)
        XCTAssertNil(model.openTarget)
        model.selection = try XCTUnwrap(model.visible.first)
        let replacement = try XCTUnwrap(model.openTarget)
        XCTAssertNotEqual(replacement, original)
        XCTAssertEqual(replacement, LibraryFile(original.url))
        XCTAssertEqual(try Data(contentsOf: url), contents)
        try files.removeItem(at: url)
        model.openImage(replacement)
        await model.scan?.value
        XCTAssertNil(model.openTarget)
        XCTAssertTrue(model.files.isEmpty)
    }

    func testNavigationEntersAtEitherEndAndReachesPartialLastRow() async throws {
        let grid = LibraryLayout(width: 380, list: false, size: 0)
        let list = LibraryLayout(width: 380, list: true, size: 0)
        XCTAssertFalse(model.move(.down, layout: grid))
        for i in 1...5 { try fixture("Item \(i).png") }
        await refresh()
        XCTAssertTrue(model.move(.down, layout: grid))
        XCTAssertEqual(model.selection, model.visible.first)
        XCTAssertFalse(model.move(.up, layout: grid))
        XCTAssertFalse(model.move(.left, layout: grid))
        model.move(.right, layout: grid)
        model.move(.right, layout: grid)
        XCTAssertEqual(model.selection?.name, "Item 3.png")
        XCTAssertTrue(model.move(.down, layout: grid))
        XCTAssertEqual(model.selection?.name, "Item 5.png")
        XCTAssertFalse(model.move(.down, layout: grid))
        XCTAssertFalse(model.move(.right, layout: grid))
        model.move(.up, layout: list)
        XCTAssertEqual(model.selection?.name, "Item 4.png")
        model.selection = nil
        XCTAssertTrue(model.move(.up, layout: grid))
        XCTAssertEqual(model.selection, model.visible.last)
        model.query = "Item 1"
        XCTAssertTrue(model.move(.left, layout: list))
        XCTAssertEqual(model.selection?.name, "Item 1.png")
        XCTAssertFalse(model.move(.down, layout: list))
    }

    func testLiveTextMatchesMergeWithNamesOnceInCurrentOrder() async throws {
        try fixture("C.png", modified: 3)
        try fixture("B receipt.png", modified: 2)
        try fixture("A.png", modified: 1)
        await refresh()
        model.query = " receipt "
        model.selection = model.visible.first
        recognize = { [unowned self] _ in
            if requests.count == 2 {
                XCTAssertEqual(model.visible.map(\.name), ["C.png", "B receipt.png"])
                model.sort = .name
            }
            return "Receipt total"
        }
        await index()
        XCTAssertEqual(model.visible.map(\.name), ["A.png", "B receipt.png", "C.png"])
        XCTAssertEqual(model.openTarget?.name, "B receipt.png")
        model.stopIndexing(clear: true)
        XCTAssertEqual(model.visible.map(\.name), ["B receipt.png"])
    }

    func testPendingResultsUseCurrentFilterAndSortAndDropHiddenSelection() async throws {
        try fixture("Shot 2.png", bytes: 2, modified: 3)
        try fixture("Shot 10.png", bytes: 3, modified: 2)
        try fixture("Other.jpg", bytes: 1, modified: 1)
        await refresh()
        XCTAssertEqual(model.visible.map(\.name), ["Shot 2.png", "Shot 10.png", "Other.jpg"])
        model.selection = model.visible.first
        recognize = { [unowned self] file in
            if requests.count == 1 {
                model.query = "  SHOT\n"
                model.sort = .oldest
                XCTAssertEqual(model.visible.map(\.name), ["Shot 10.png", "Shot 2.png"])
                XCTAssertEqual(model.selection?.name, "Shot 2.png")
                model.query = " "
                model.sort = .size
                XCTAssertEqual(model.visible.map(\.name), ["Shot 10.png", "Shot 2.png", "Other.jpg"])
                model.sort = .name
                XCTAssertEqual(model.visible.map(\.name), ["Other.jpg", "Shot 2.png", "Shot 10.png"])
                model.query = "  receipt  "
                XCTAssertTrue(model.visible.isEmpty)
                XCTAssertNil(model.selection)
            }
            return file.name == "Shot 10.png" ? "" : "Receipt total"
        }
        await index()
        XCTAssertEqual(model.indexed, 3)
        XCTAssertEqual(model.visible.map(\.name), ["Other.jpg", "Shot 2.png"])
        XCTAssertNil(model.selection)
        model.query = "Shot 10"
        XCTAssertEqual(model.visible.map(\.name), ["Shot 10.png"])
    }

    func testChangingGridAndListModesUsesCurrentColumnsForKeyboardSelection() async throws {
        for i in 1...6 { try fixture("Image \(i).png") }
        await refresh()
        let grids = (0...2).map { LibraryLayout(width: 380, list: false, size: $0) }
        XCTAssertEqual(grids.map(\.columns), [3, 2, 1])
        XCTAssertTrue(grids.allSatisfy { $0.compact && $0.previewHeight > 0 })
        let list = LibraryLayout(width: 380, list: true, size: 1)
        let wide = LibraryLayout(width: 1020, list: false, size: 1)
        XCTAssertFalse(wide.compact)
        XCTAssertEqual(wide.columns, 4)
        XCTAssertEqual(list.columns, 1)
        model.selection = model.visible.first
        recognize = { [unowned self] _ in
            switch requests.count {
            case 1:
                model.move(.down, layout: grids[1])
                XCTAssertEqual(model.selection?.name, "Image 3.png")
            case 2:
                model.move(.up, layout: list)
                XCTAssertEqual(model.selection?.name, "Image 2.png")
            case 3:
                model.move(.down, layout: wide)
                XCTAssertEqual(model.selection?.name, "Image 6.png")
            default:
                model.move(.down, layout: list)
            }
            return "indexed"
        }
        await index()
        XCTAssertEqual(model.indexed, 6)
        XCTAssertEqual(model.selection?.name, "Image 6.png")
    }

    func testRenameAndRemovalDuringOCRSkipObsoleteWorkAndIndexNewName() async throws {
        try fixture("A.png")
        let queued = try fixture("B.png")
        try fixture("C.png")
        await refresh()
        model.selection = model.visible.first
        recognize = { [unowned self] file in
            switch file.name {
            case "A.png":
                let canVerify = supportsGeneration(file.url)
                try files.moveItem(at: file.url, to: folder.appending(path: "Renamed.png"))
                try files.removeItem(at: queued)
                await refresh()
                XCTAssertNotEqual(model.selection, file)
                if canVerify {
                    XCTAssertEqual(model.selection?.name, "Renamed.png")
                    XCTAssertEqual(model.selection?.inode, file.inode)
                } else {
                    XCTAssertNil(model.openTarget)
                }
                return "obsolete"
            case "C.png":
                try files.removeItem(at: file.url)
                await refresh()
                return nil
            default:
                return "current"
            }
        }
        await index()
        XCTAssertEqual(requests, ["A.png", "C.png", "Renamed.png"])
        XCTAssertEqual(model.indexed, 1)
        XCTAssertEqual(model.failed, 0)
        model.query = "obsolete"
        XCTAssertTrue(model.visible.isEmpty)
        model.query = "current"
        XCTAssertEqual(model.visible.map(\.name), ["Renamed.png"])
    }

    func testReplacementBeforeFolderEventDiscardsResultAndRescans() async throws {
        try fixture("Original.png")
        await refresh()
        model.query = "stale"
        recognize = { [unowned self] file in
            if requests.count == 1 {
                try Data([1, 2, 3]).write(to: file.url, options: .atomic)
                // No explicit refresh. OCR finished before the folder notification.
                return "stale"
            }
            return "replacement"
        }
        await index()
        XCTAssertEqual(requests, ["Original.png", "Original.png"])
        XCTAssertTrue(model.visible.isEmpty)
        XCTAssertEqual(model.indexed, 1)
        model.query = "replacement"
        XCTAssertEqual(model.visible.first?.bytes, 3)
    }

    func testSameLengthEditWithRestoredModificationDateInvalidatesSearchAndSelection() async throws {
        let url = try fixture("Page.png", bytes: 4)
        await refresh()
        let old = try XCTUnwrap(model.files.first)
        recognize = { _ in "invoice" }
        await index()
        model.stopIndexing()
        model.query = "invoice"
        model.selection = try XCTUnwrap(model.visible.first)
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: Data([1, 2, 3, 4]))
        try handle.close()
        try files.setAttributes([.modificationDate: old.modified], ofItemAtPath: url.path)
        await refresh()
        let new = try XCTUnwrap(model.files.first)
        XCTAssertEqual(old.inode, new.inode)
        XCTAssertEqual(old.bytes, new.bytes)
        XCTAssertEqual(old.modified, new.modified)
        XCTAssertNotEqual(old, new)
        XCTAssertEqual(model.indexed, 0)
        XCTAssertTrue(model.visible.isEmpty)
        XCTAssertNil(model.selection)
        recognize = { _ in "updated" }
        await index()
        XCTAssertTrue(model.visible.isEmpty)
        model.query = "updated"
        XCTAssertEqual(model.visible, [new])
    }

    func testThumbnailCacheRejectsChangedAndRemovedFiles() async throws {
        let url = folder.appending(path: "Image.png")
        func writeImage(width: Int, height: Int) throws {
            let context = try XCTUnwrap(
                CGContext(
                    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let output = try XCTUnwrap(
                CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(output, try XCTUnwrap(context.makeImage()), nil)
            XCTAssertTrue(CGImageDestinationFinalize(output))
        }
        try writeImage(width: 32, height: 16)
        let old = try XCTUnwrap(LibraryFile(url))
        let landscape = await model.thumbnails.load(old, pixels: 16)
        XCTAssertEqual(landscape?.width, 16)
        XCTAssertEqual(landscape?.height, 8)
        try writeImage(width: 16, height: 32)
        let invalidated = await model.thumbnails.load(old, pixels: 16)
        XCTAssertNil(invalidated)
        let current = try XCTUnwrap(LibraryFile(url))
        let portrait = await model.thumbnails.load(current, pixels: 16)
        XCTAssertEqual(portrait?.width, 8)
        XCTAssertEqual(portrait?.height, 16)
        try files.removeItem(at: url)
        let removed = await model.thumbnails.load(current, pixels: 16)
        XCTAssertNil(removed)
    }

    func testReplacingSkippedFileRetriesOnlyItsNewVersion() async throws {
        try fixture("A.png")
        let skipped = try fixture("B.png")
        await refresh()
        recognize = { file in file.name == "A.png" ? "cached" : nil }
        await index()
        XCTAssertEqual(model.failed, 1)
        await refresh()
        XCTAssertNil(model.worker)
        recognize = { _ in "recovered" }
        try Data([4, 5]).write(to: skipped, options: .atomic)
        await refresh()
        await model.worker?.value
        XCTAssertEqual(requests, ["A.png", "B.png", "B.png"])
        XCTAssertEqual(model.failed, 0)
        XCTAssertEqual(model.indexed, 2)
        model.query = "cached"
        XCTAssertEqual(model.visible.map(\.name), ["A.png"])
        model.query = "recovered"
        XCTAssertEqual(model.visible.map(\.name), ["B.png"])
    }

    func testStopResumeAndLateCanceledResultPreserveOnlyValidText() async throws {
        try fixture("A.png")
        try fixture("B.png")
        await refresh()
        recognize = { [unowned self] file in
            if file.name == "A.png" { return "kept" }
            if requests.count == 2 {
                model.stopIndexing()
                XCTAssertTrue(Task.isCancelled)
                XCTAssertFalse(model.indexing)
                model.query = "kept"
                XCTAssertEqual(model.visible.map(\.name), ["A.png"])
                // Let the replacement worker finish before the canceled call returns.
                model.startIndexing()
                let resumed = try XCTUnwrap(model.worker)
                guard !resumed.isCancelled else {
                    XCTFail("Resume reused canceled task")
                    return nil
                }
                await resumed.value
                return "stale"
            }
            return "fresh"
        }
        await index()
        XCTAssertEqual(requests, ["A.png", "B.png", "B.png"])
        XCTAssertEqual(model.indexed, 2)
        model.query = "stale"
        XCTAssertTrue(model.visible.isEmpty)
        model.query = "fresh"
        XCTAssertEqual(model.visible.map(\.name), ["B.png"])
        model.selection = model.visible.first
        model.stopIndexing(clear: true)
        XCTAssertEqual(model.indexed, 0)
        XCTAssertTrue(model.visible.isEmpty)
        XCTAssertNil(model.selection)
    }

    func testRetrySkipsSuccessesAndCloseCancelsPendingScanAndOCR() async throws {
        try fixture("A.png")
        try fixture("B.png")
        await refresh()
        recognize = { file in file.name == "A.png" ? "finished" : nil }
        await index()
        XCTAssertEqual(model.indexed, 1)
        XCTAssertEqual(model.failed, 1)
        model.query = "finished"
        recognize = { [unowned self] _ in
            XCTAssertEqual(model.failed, 0)
            model.refresh()
            let pending = try XCTUnwrap(model.scan)
            model.close()
            XCTAssertTrue(pending.isCancelled)
            XCTAssertTrue(Task.isCancelled)
            await pending.value
            return "finished"
        }
        await index()
        XCTAssertEqual(requests, ["A.png", "B.png", "B.png"])
        XCTAssertFalse(model.indexing)
        XCTAssertEqual(model.indexed, 0)
        XCTAssertEqual(model.failed, 0)
        XCTAssertTrue(model.visible.isEmpty)
        XCTAssertNil(model.worker)
        XCTAssertNil(model.scan)
    }
}
