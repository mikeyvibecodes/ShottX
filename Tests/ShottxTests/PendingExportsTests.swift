import AppKit
import XCTest

@testable import Shottx

@MainActor
final class PendingExportsTests: XCTestCase {
    func testImmediateQuitAndOverlappingSavesRequireRetryUntilBothFinish() async {
        let pending = PendingExports()
        var notices = [String]()
        func quit() -> NSApplication.TerminateReply {
            pending.terminationReply { notices.append($0) }
        }

        XCTAssertEqual(quit(), .terminateNow)
        let save = pending.start("save", onError: { XCTFail($0.localizedDescription) }) {}
        XCTAssertEqual(quit(), .terminateCancel)
        let panel = AsyncStream<Void>.makeStream()
        let saveAs = pending.start("saveAs", onError: { XCTFail($0.localizedDescription) }) {
            for await _ in panel.stream {}
        }
        await save.value
        XCTAssertEqual(quit(), .terminateCancel)
        panel.continuation.finish()
        await saveAs.value
        XCTAssertEqual(quit(), .terminateNow)
        XCTAssertEqual(notices.count, 2)
        XCTAssertTrue(notices.allSatisfy { $0.contains("quit again") })
    }

    func testCancelledPanelAndWriteFailureReleaseBeforeReportingError() async {
        let pending = PendingExports()
        for error in [CancellationError() as Error, CocoaError(.fileWriteOutOfSpace)] {
            var reported = false
            let task = pending.start(
                "saveAs",
                onError: { _ in
                    reported = true
                    XCTAssertEqual(pending.terminationReply { _ in }, .terminateNow)
                }
            ) { throw error }
            XCTAssertEqual(pending.terminationReply { _ in }, .terminateCancel)
            await task.value
            XCTAssertTrue(reported)
        }
    }

    func testAutomatedSaveIsProtectedWhileEarlierActionsRun() async {
        let pending = Output.pendingExports
        let delivered = await Application.performActions(
            ["copy", "save", "thumbnail"],
            reportError: { _ in XCTAssertEqual(pending.terminationReply { _ in }, .terminateNow) }
        ) { action in
            let reply = pending.terminationReply { _ in }
            XCTAssertEqual(reply, action == "thumbnail" ? .terminateNow : .terminateCancel)
            if action == "save" { throw CancellationError() }
        }
        XCTAssertTrue(delivered)
        XCTAssertEqual(pending.terminationReply { _ in }, .terminateNow)
        let copy = pending.start("copy", onError: { XCTFail($0.localizedDescription) }) {}
        XCTAssertEqual(pending.terminationReply { _ in }, .terminateNow)
        await copy.value
    }
}
