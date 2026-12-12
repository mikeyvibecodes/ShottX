import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import Shottx

final class FilePromiseTests: XCTestCase {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func snapshot() throws -> CGImage {
        try XCTUnwrap(
            Raster.render(size: CGSize(width: 3, height: 2)) { context in
                context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: 2, height: 1))
                context.setFillColor(red: 0, green: 1, blue: 0, alpha: 0.5)
                context.fill(CGRect(x: 1, y: 1, width: 1, height: 1))
                context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
                context.fill(CGRect(x: 2, y: 1, width: 1, height: 1))
            })
    }

    private static func checkPNG(_ url: URL) throws {
        XCTAssertEqual(url.pathExtension, "png")
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.png.identifier)
        let image = try XCTUnwrap(Raster.decode(source))
        XCTAssertEqual(image.width, 3)
        XCTAssertEqual(image.height, 2)
        let map = PixelMap(image)
        let rows = (0..<2).map { y in
            (0..<3).map { x in PixelMap.format(map.color(at: CGPoint(x: x, y: y)), as: "HEX") }
        }
        XCTAssertEqual(rows, [["#FF0000", "#FF0000", "#00000000"], ["#00000000", "#00FF0080", "#0000FF"]])
    }

    @MainActor private func publish(_ provider: NSFilePromiseProvider, on board: NSPasteboard) throws
        -> NSFilePromiseReceiver
    {
        board.clearContents()
        XCTAssertTrue(board.writeObjects([provider]))
        (provider as? EditorPNGPromise)?.offerPNG(on: board)
        XCTAssertEqual(board.pasteboardItems?.count, 1)
        let receivers = try XCTUnwrap(
            board.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver])
        XCTAssertEqual(receivers.count, 1)
        let receiver = try XCTUnwrap(receivers.first)
        XCTAssertEqual(receiver.fileTypes, [UTType.png.identifier])
        return receiver
    }

    // A private board supports the representations but cannot allocate a drag
    // destination. Scripts/ReviewDrag.swift checks actual delivery in a real
    // AppKit dragging session and is required by Scripts/verify.sh.
    @MainActor func testEditorPrivateBoardAdvertisesPromiseAndLosslessPNG() throws {
        let directory = try folder()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let provider = EditorPNGPromise(TransferPNG.prepare(try snapshot()))
        let receiver = try publish(provider, on: board)
        XCTAssertTrue(board.types?.contains(.png) == true)
        XCTAssertEqual(receiver.fileTypes, [UTType.png.identifier])
        let png = try XCTUnwrap(board.data(forType: .png))
        let url = directory.appendingPathComponent("direct.png")
        try png.write(to: url, options: .withoutOverwriting)
        try Self.checkPNG(url)
    }

    @MainActor func testQuitWaitsForAnAcceptedFilePromise() async throws {
        let url = try folder().appendingPathComponent("capture.png")
        nonisolated(unsafe) let provider = EditorPNGPromise(TransferPNG.prepare(try snapshot()))
        let queue = provider.operationQueue(for: provider)
        let written = expectation(description: "Accepted file promise finished")
        queue.isSuspended = true
        queue.addOperation {
            provider.filePromiseProvider(provider, writePromiseTo: url) { error in
                XCTAssertNil(error)
                written.fulfill()
            }
        }
        XCTAssertEqual(Output.pendingExports.terminationReply { _ in }, .terminateCancel)
        queue.isSuspended = false
        await fulfillment(of: [written], timeout: 5)
        let deadline = ContinuousClock.now + .seconds(2)
        while EditorPNGPromise.hasPendingWrites && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(Output.pendingExports.terminationReply { _ in }, .terminateNow)
        try Self.checkPNG(url)
    }

    @MainActor func testFloatingPromisePreservesCollisionAndRecoversOnItsWriteQueue() async throws {
        let directory = try folder()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let image = try snapshot()
        let saved = expectation(description: "Dismiss after a successful write")
        saved.assertForOverFulfill = true
        // AppKit invokes the nonisolated writer on its own queue. Finish each write before reusing it.
        nonisolated(unsafe) let provider = EditorPNGPromise(TransferPNG.prepare(image), tiffSource: image) {
            saved.fulfill()
        }
        let receiver = try publish(provider, on: board)
        XCTAssertNotNil(board.data(forType: .tiff))
        let type = try XCTUnwrap(receiver.fileTypes.first)
        let url = directory.appending(path: provider.filePromiseProvider(provider, fileNameForType: type))
        let original = Data("Keep this file".utf8)
        try original.write(to: url, options: .withoutOverwriting)

        let rejected = expectation(description: "Refuse to overwrite")
        let queue = provider.operationQueue(for: provider)
        queue.addOperation {
            provider.filePromiseProvider(provider, writePromiseTo: url) { error in
                XCTAssertEqual((error as? CocoaError)?.code, .fileWriteFileExists)
                rejected.fulfill()
            }
        }
        await fulfillment(of: [rejected], timeout: 5)
        XCTAssertEqual(try Data(contentsOf: url), original)
        try FileManager.default.removeItem(at: url)

        let written = expectation(description: "Retry the same PNG")
        queue.addOperation {
            provider.filePromiseProvider(provider, writePromiseTo: url) { error in
                XCTAssertNil(error)
                written.fulfill()
            }
        }
        await fulfillment(of: [written, saved], timeout: 5, enforceOrder: true)
        try Self.checkPNG(url)
        XCTAssertEqual(try Data(contentsOf: url), board.data(forType: .png))
    }
}
