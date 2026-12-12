import AppKit
import XCTest

@testable import Shottx

final class TransferTests: XCTestCase {
    private func image(width: Int = 8) throws -> CGImage {
        try XCTUnwrap(
            Raster.render(size: CGSize(width: width, height: 4)) { context in
                context.setFillColor(red: 1, green: 0, blue: 0, alpha: 0.5)
                context.fill(CGRect(x: 0, y: 0, width: width, height: 4))
            })
    }

    @MainActor private func privateBoard() -> NSPasteboard {
        let board = NSPasteboard.withUniqueName()
        board.clearContents()
        XCTAssertTrue(board.setString("original", forType: .string))
        return board
    }

    @MainActor func testImageCopyAndSharedEncoding() async throws {
        let board = privateBoard()
        defer { board.releaseGlobally() }
        let snapshot = try image()
        let first = TransferPNG.prepare(snapshot)
        XCTAssertTrue(first === TransferPNG.prepare(snapshot))
        try await putImage(snapshot, on: board)
        let data = try await first.data()
        XCTAssertEqual(board.data(forType: .png), data)
        XCTAssertEqual(readPasteboard(board)?.width, snapshot.width)
        XCTAssertNil(board.string(forType: .string))
    }

    @MainActor func testNewestRequestWinsInBothCompletionOrders() async throws {
        let board = privateBoard()
        defer { board.releaseGlobally() }
        for olderFinishesFirst in [true, false] {
            let initial = board.changeCount
            let older = ClipboardWrite(board)
            let newer = ClipboardWrite(board)
            let oldPNG = TransferPNG.prepare(try image(width: 4))
            let newPNG = TransferPNG.prepare(try image(width: 12))
            if !olderFinishesFirst { try await newer.write(newPNG) }
            do {
                try await older.write(oldPNG)
                XCTFail("Superseded copy succeeded")
            } catch is CancellationError {}
            if olderFinishesFirst {
                XCTAssertEqual(board.changeCount, initial)
                try await newer.write(newPNG)
            }
            XCTAssertEqual(readPasteboard(board)?.width, 12)
        }
    }

    @MainActor func testInterveningOwnerAndCancellationPreserveContents() async throws {
        let board = privateBoard()
        defer { board.releaseGlobally() }
        let older = ClipboardWrite(board)
        let png = TransferPNG.prepare(try image())
        board.clearContents()
        XCTAssertTrue(board.setString("new owner", forType: .string))
        let count = board.changeCount
        do {
            try await older.write(png)
            XCTFail("Copy replaced another owner's contents")
        } catch is CancellationError {}
        let current = ClipboardWrite(board)
        let task = Task { try await current.write(png) }
        task.cancel()
        do {
            try await task.value
            XCTFail("Cancelled copy succeeded")
        } catch is CancellationError {}
        XCTAssertEqual(board.changeCount, count)
        XCTAssertEqual(board.string(forType: .string), "new owner")
    }

    @MainActor func testFailedBackgroundEncodeKeepsOriginalClipboard() async throws {
        struct EncodingFailure: Error {}
        let board = privateBoard()
        defer { board.releaseGlobally() }
        let count = board.changeCount
        let older = ClipboardWrite(board)
        let failed = TransferPNG {
            XCTAssertFalse(Thread.isMainThread)
            throw EncodingFailure()
        }
        do {
            try await ClipboardWrite(board).write(failed)
            XCTFail("Expected encoding failure")
        } catch is EncodingFailure {}
        XCTAssertThrowsError(try older.claim()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(board.changeCount, count)
        XCTAssertEqual(board.string(forType: .string), "original")
    }

    @MainActor func testDragPublishesOneItemBeforeEncodingFinishesAndSharesBytes() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("promised.png")
        let snapshot = try image()
        let ready = DispatchSemaphore(value: 0)
        let encoded = expectation(description: "Single PNG encode")
        encoded.assertForOverFulfill = true
        let provider = EditorPNGPromise(
            TransferPNG {
                XCTAssertFalse(Thread.isMainThread)
                XCTAssertEqual(ready.wait(timeout: .now() + 5), .success)
                encoded.fulfill()
                return try Export.png(snapshot)
            })
        board.clearContents()
        XCTAssertTrue(board.writeObjects([provider]))
        XCTAssertTrue(board.types?.contains(.png) == true)
        provider.offerPNG(on: board)
        XCTAssertEqual(board.pasteboardItems?.count, 1)
        let receivers = board.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver]
        XCTAssertEqual(receivers?.first?.fileTypes, [NSPasteboard.PasteboardType.png.rawValue])
        ready.signal()
        await fulfillment(of: [encoded], timeout: 5)
        XCTAssertNotIdentical(provider.operationQueue(for: provider), OperationQueue.main)
        try await writePromise(provider, to: url)
        XCTAssertEqual(board.data(forType: .png), try Data(contentsOf: url))
        XCTAssertEqual(readPasteboard(board)?.width, snapshot.width)
        do {
            try await writePromise(provider, to: url)
            XCTFail("File promise overwrote an existing file")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteFileExists)
        }
    }

    @MainActor func testDragPasteboardRetainsBothProvidersWithoutTheEditor() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let image = try image()
        weak var promise: EditorPNGPromise?
        autoreleasepool {
            let provider = EditorPNGPromise(TransferPNG { try Export.png(image) })
            promise = provider
            board.clearContents()
            XCTAssertTrue(board.writeObjects([provider]))
            provider.offerPNG(on: board)
        }
        XCTAssertNotNil(promise)
        XCTAssertEqual(readPasteboard(board)?.width, image.width)
        XCTAssertNotNil(promise?.delegate)
    }

    @MainActor func testFloatingDragKeepsPreviewUntilSuccessfulWrite() async throws {
        let snapshot = try image()
        let saved = expectation(description: "Dismiss only after successful retry")
        saved.assertForOverFulfill = true
        let provider = EditorPNGPromise(TransferPNG.prepare(snapshot), tiffSource: snapshot) {
            saved.fulfill()
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        let existing = Data("Already there".utf8)
        try existing.write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try await writePromise(provider, to: url)
            XCTFail("Overwrote destination")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteFileExists)
        }
        XCTAssertEqual(try Data(contentsOf: url), existing)
        XCTAssertNotNil(provider.pasteboardPropertyList(forType: .tiff))
        try FileManager.default.removeItem(at: url)
        try await writePromise(provider, to: url)
        await fulfillment(of: [saved], timeout: 2)
        XCTAssertEqual(Raster.read(url)?.pixels, snapshot.pixels)
    }

    @MainActor private func writePromise(_ provider: EditorPNGPromise, to url: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            provider.filePromiseProvider(provider, writePromiseTo: url) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }
}
