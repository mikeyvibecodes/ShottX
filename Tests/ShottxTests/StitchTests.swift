import CoreGraphics
import XCTest

@testable import Shottx

final class StitchTests: XCTestCase {
    private func image(_ width: Int, _ height: Int, pixel: (Int, Int) -> UInt32) throws -> CGImage {
        var pixels = [UInt32]()
        pixels.reserveCapacity(width * height)
        for y in 0..<height {
            for x in 0..<width { pixels.append(pixel(x, y)) }
        }
        let data = pixels.withUnsafeBytes { Data($0) }
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        let format = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        return try XCTUnwrap(
            CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: format), provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    private func color(_ x: Int, _ y: Int) -> UInt32 {
        var value = UInt32(truncatingIfNeeded: 211 * y + x) &* 0x9E3779B1
        value ^= value >> 13
        return 0xff000000 | value
    }

    private func viewport(_ offset: Int, width: Int = 111, height: Int = 127) throws -> CGImage {
        try image(width, height) { x, y in color(x, y + offset) }
    }

    private func assertIdentical(
        _ actual: CGImage, _ expected: CGImage,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        XCTAssertEqual(actual.width, expected.width, file: file, line: line)
        XCTAssertEqual(actual.height, expected.height, file: file, line: line)
        let a = try XCTUnwrap(actual.dataProvider?.data) as Data
        let b = try XCTUnwrap(expected.dataProvider?.data) as Data
        XCTAssertEqual(a, b, file: file, line: line)
    }

    func testVariableStepsBothDirectionsAndDuplicateFrames() async throws {
        let offsets = [0, 1, 65, 65, 158, 187, 188]
        for direction in [1, -1] {
            let stitcher = VerticalStitcher(direction: direction, limit: 2_000)
            let path = direction > 0 ? offsets : Array(offsets.reversed())
            var previous: Int?
            for offset in path {
                let step = try await stitcher.append(viewport(offset), expected: 46 * direction)
                XCTAssertEqual(step.motion, previous == offset ? .unchanged : .added)
                XCTAssertFalse(step.full)
                previous = offset
            }
            let result = try await stitcher.finish()
            try assertIdentical(result, viewport(0, height: 315))
        }
    }

    func testManualReversalsExtendEitherEndOnlyOnce() async throws {
        let stitcher = VerticalStitcher(direction: 0, limit: 1_000)
        for offset in [90, 30, 72, 134, 96, 41, 0, 92, 142, 151, 148] {
            _ = try await stitcher.append(viewport(offset))
        }
        let result = try await stitcher.finish()
        try assertIdentical(result, viewport(0, height: 278))
    }

    func testManualIdleRequiresScrollingAndIgnoresDuplicatesAndUnalignedFrames() async throws {
        let stitcher = VerticalStitcher(direction: 0, limit: 1_000)
        var idle = Scrolling.ManualIdle()
        let start = ContinuousClock.Instant.now
        idle.observe(try await stitcher.append(viewport(0)), at: start)
        idle.observe(try await stitcher.append(viewport(0)), at: start + .seconds(5))
        idle.observe(try await stitcher.append(viewport(7_000)), at: start + .seconds(10))
        XCTAssertFalse(idle.shouldFinish(at: start + .seconds(30)))

        let moved = start + .seconds(31)
        idle.observe(try await stitcher.append(viewport(40)), at: moved)
        idle.observe(try await stitcher.append(viewport(40)), at: moved + .seconds(1))
        idle.observe(try await stitcher.append(viewport(7_000)), at: moved + .seconds(2))
        XCTAssertFalse(idle.shouldFinish(at: moved + .milliseconds(2_999)))
        XCTAssertTrue(idle.shouldFinish(at: moved + .seconds(3)))
        let result = try await stitcher.finish()
        try assertIdentical(result, viewport(0, height: 167))
    }

    func testManualIdleResetsOnBacktrackingAndExtendingEitherEnd() async throws {
        for direction in [-1, 1] {
            let stitcher = VerticalStitcher(direction: 0, limit: 1_000)
            var idle = Scrolling.ManualIdle()
            let start = ContinuousClock.Instant.now
            idle.observe(try await stitcher.append(viewport(100)), at: start)
            idle.observe(try await stitcher.append(viewport(100 + 60 * direction)), at: start + .seconds(1))

            let backtrack = try await stitcher.append(viewport(100 + 30 * direction))
            XCTAssertEqual(backtrack.motion, .unchanged)
            idle.observe(backtrack, at: start + .seconds(3))
            XCTAssertFalse(idle.shouldFinish(at: start + .seconds(4)))

            let opposite = try await stitcher.append(viewport(100 - 10 * direction))
            idle.observe(opposite, at: start + .seconds(5))
            XCTAssertFalse(idle.shouldFinish(at: start + .seconds(6)))
            XCTAssertTrue(idle.shouldFinish(at: start + .seconds(8)))
            let result = try await stitcher.finish()
            try assertIdentical(result, viewport(direction > 0 ? 90 : 40, height: 197))
        }
    }

    func testStationaryChromeAndMovingContentWithSmallOverlap() async throws {
        func frame(_ offset: Int, height: Int = 140) throws -> CGImage {
            try image(240, height) { x, y in
                if y < 30 { return color(x, y + 5_000) }
                if y >= height - 18 { return color(x, height - y + 6_000) }
                if x < 125 || x >= 210 { return 0xff112233 }
                return color(x, y + offset)
            }
        }
        for direction in [1, -1] {
            let stitcher = VerticalStitcher(direction: direction, limit: 500)
            for offset in direction > 0 ? [0, 60, 137] : [137, 60, 0] {
                _ = try await stitcher.append(frame(offset))
            }
            let result = try await stitcher.finish()
            try assertIdentical(result, frame(0, height: 277))
        }
    }

    func testTotalPixelLimitIncludingPartialFirstAndLastFrames() async throws {
        for direction in [-1, 1] {
            for limit in [60, 127, 186] {
                let stitcher = VerticalStitcher(direction: direction, limit: limit)
                let first = try await stitcher.append(viewport(100))
                XCTAssertEqual(first.full, limit <= 127)
                XCTAssertEqual(first.notice != nil, first.full)
                let last = try await stitcher.append(viewport(100 + direction * 85))
                XCTAssertTrue(last.full)
                XCTAssertEqual(last.height, limit)
                XCTAssertEqual(last.limitReached, .requested)
                XCTAssertTrue(try XCTUnwrap(last.notice).contains("\(limit) px"))
                let result = try await stitcher.finish()
                try assertIdentical(result, viewport(direction == 1 ? 100 : 227 - limit, height: limit))
            }
        }
    }

    func testEffectiveHeightLimitIncludesEditorDimensionsAndArea() {
        typealias Limit = VerticalStitcher.HeightLimit
        let cases: [(width: Int, requested: Int, height: Int, reason: Limit)] = [
            (111, 450_000, 400_000, .dimension),
            (111, 65_000, 65_000, .requested),
            (225, 400_000, 400_000, .requested),
            (1_384, 100_000, 65_028, .area),
            (1_385, 100_000, 64_981, .area),
            (3_840, 100_000, 23_437, .area),
            (3_840, 23_437, 23_437, .requested),
            (65_000, Int.max, 1_384, .area),
        ]
        for entry in cases {
            let limit = Limit.effective(requested: entry.requested, width: entry.width)
            XCTAssertEqual(limit.height, entry.height)
            XCTAssertEqual(limit.reason, entry.reason)
            XCTAssertLessThanOrEqual(limit.height * entry.width, 90_000_000)
        }
    }

    func testEditorLimitNoticeWhenRequestedHeightIsHigher() async throws {
        let stitcher = VerticalStitcher(direction: 1, limit: 450_000)
        let frame = try viewport(0, width: 2, height: 400_000)
        let step = try await stitcher.append(frame)
        XCTAssertTrue(step.full)
        XCTAssertEqual(step.limitReached, .dimension)
        let notice = try XCTUnwrap(step.notice)
        XCTAssertTrue(notice.contains("400000 px"))
        XCTAssertTrue(notice.contains("editor"))
        let result = try await stitcher.finish()
        try assertIdentical(result, frame)
    }

    func testFinishedImageOwnsRowsAfterStitcherIsReleased() async throws {
        let frame = try viewport(0)
        func capture() async throws -> CGImage {
            let stitcher = VerticalStitcher(direction: -1, limit: 2_000)
            _ = try await stitcher.append(frame)
            let image = try await stitcher.finish()
            do {
                _ = try await stitcher.finish()
                XCTFail("A second finish cannot take ownership of the same rows")
            } catch { XCTAssertNotNil(error as? LocalizedError) }
            return image
        }
        let image = try await capture()
        try assertIdentical(image, frame)
    }

    func testManualCaptureStopsAtLimitOnReversal() async throws {
        let stitcher = VerticalStitcher(direction: 0, limit: 180)
        for offset in [100, 130, 105] {
            let step = try await stitcher.append(viewport(offset))
            XCTAssertNil(step.notice)
        }
        let step = try await stitcher.append(viewport(50))
        XCTAssertEqual(step.limitReached, .requested)
        XCTAssertEqual(step.height, 180)
        let result = try await stitcher.finish()
        try assertIdentical(result, viewport(77, height: 180))
    }

    // The source below only sees synthetic metadata and in-memory frames.
    private func target(
        window: CGWindowID = 7, owner: pid_t = 8, display: CGDirectDisplayID = 9,
        x: CGFloat = -500, scale: CGFloat = 2, top: CGFloat = -150
    ) -> Scrolling.Target {
        Scrolling.Target(
            window: window, owner: owner, bounds: CGRect(x: x, y: -300, width: 400, height: 300),
            display: display, displayFrame: CGRect(x: -800, y: 800, width: 800, height: 600),
            scale: scale, point: CGPoint(x: -300, y: top))
    }

    // This display sits above and left of the primary. The selection in Quartz
    // points runs from (-400, -200) to (-200, -100).
    private let region = CGRect(x: -400, y: 900, width: 200, height: 100)
    private let rightEdge = CGRect(x: -210, y: -180, width: 50, height: 20)

    private func window(
        _ id: CGWindowID, _ rect: CGRect, owner: pid_t = 42, layer: Int = 0,
        visible: Bool = true, alpha: Double = 1
    ) -> [String: Any] {
        [
            kCGWindowNumber as String: NSNumber(value: id),
            kCGWindowOwnerPID as String: NSNumber(value: owner),
            kCGWindowBounds as String: rect.dictionaryRepresentation,
            kCGWindowLayer as String: NSNumber(value: layer),
            kCGWindowIsOnscreen as String: NSNumber(value: visible),
            kCGWindowAlpha as String: NSNumber(value: alpha),
        ]
    }

    private func focus(
        _ ordered: [[String: Any]], hit: CGWindowID = 7, selection: CGRect? = nil
    ) -> Scrolling.Target? {
        Scrolling.Target.resolve(
            in: ordered, window: 7, hit: hit, region: selection ?? region, primaryTop: 800,
            display: 9, displayFrame: target().displayFrame, scale: 2)
    }

    func testFocusIgnoresHiddenControlsCursorAndWindowsBehindOrOutsideSelection() throws {
        let page = window(7, target().bounds, owner: 8)
        let controls = Int(CGWindowLevelForKey(.statusWindow))
        let ordered = [
            window(1, rightEdge, layer: controls, visible: false),
            window(2, rightEdge.offsetBy(dx: 10, dy: 0), layer: controls),
            window(3, rightEdge, layer: Int(CGWindowLevelForKey(.cursorWindow))),
            window(4, rightEdge, alpha: 0), window(5, .zero),
            page, window(6, rightEdge),
        ]
        XCTAssertEqual(focus(ordered), target())
        XCTAssertNil(focus([window(1, rightEdge)]))
        XCTAssertNil(focus([window(7, target().bounds, alpha: 0)]))
        XCTAssertNil(focus([window(7, rightEdge)]))
        var unknown = window(1, rightEdge)
        unknown.removeValue(forKey: kCGWindowBounds as String)
        XCTAssertNil(focus([unknown, page]))
        let lostHit = try XCTUnwrap(focus([page], hit: 10))
        XCTAssertThrowsError(try lostHit.verify(against: target()))
    }

    func testFocusAllowsExistingOverlaysButRejectsNewCoverageIncludingPinsAndSameAppWindows() throws {
        let page = window(7, target().bounds, owner: 8)
        let pinOwner = ProcessInfo.processInfo.processIdentifier
        let floating = Int(CGWindowLevelForKey(.floatingWindow))
        let pin = window(1, rightEdge, owner: pinOwner, layer: floating)
        let original = try XCTUnwrap(focus([pin, page]))
        try original.verify(against: original)
        try target().verify(against: original)
        let smaller = window(1, rightEdge.offsetBy(dx: 2, dy: 0), owner: pinOwner, layer: floating)
        try XCTUnwrap(focus([smaller, page])).verify(against: original)
        for overlay in [
            window(1, rightEdge.offsetBy(dx: -0.5, dy: 0), owner: pinOwner, layer: floating),
            window(1, rightEdge, owner: 12), window(2, rightEdge, owner: pinOwner, layer: floating),
            window(3, rightEdge, owner: 8, alpha: 0.1),
            window(4, CGRect(x: -401, y: -201, width: 1.5, height: 1.5)),
            window(5, CGRect(x: -300, y: -100.5, width: 1, height: 5)),
        ] {
            let changed = try XCTUnwrap(focus([overlay, page]))
            XCTAssertThrowsError(try changed.verify(against: original)) { error in
                XCTAssertTrue(error.localizedDescription.contains("covered"))
            }
        }
        // The rightmost backing pixel is included even when the drag ended partway through it.
        let fractional = region.insetBy(dx: 0.2, dy: 0)
        let sliver = window(2, rightEdge.offsetBy(dx: 9.9, dy: 0))
        let changed = try XCTUnwrap(focus([sliver, page], selection: fractional))
        XCTAssertThrowsError(try changed.verify(against: target()))
    }

    @MainActor
    func testObstructionBeforeFirstFrameExplainsWhyCaptureStopped() async throws {
        let page = window(7, target().bounds, owner: 8)
        let frame = try viewport(0)
        for hit: CGWindowID in [7, 10] {
            let popup = window(10, hit == 7 ? rightEdge : target().bounds)
            let covered = try XCTUnwrap(focus([popup, page], hit: hit))
            let source = Scrolling.Source(
                original: target(), current: { covered }, done: { false },
                canPost: { true }, post: { _ in XCTFail("Sent a wheel to an obstructed area") },
                grab: {
                    XCTFail("Captured an obstructed area")
                    return frame
                })
            do {
                _ = try await Scrolling.stitch(source: source, region: region, direction: 1, limit: 500, speed: 3)
                XCTFail("No safe frame is available")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("covered"))
            }
        }
    }

    @MainActor
    func testHoveringControlsPausesInputUntilThePanelIsHidden() async throws {
        let page = window(7, target().bounds, owner: 8)
        let panel = window(10, rightEdge, layer: Int(CGWindowLevelForKey(.statusWindow)))
        let covered = try XCTUnwrap(focus([panel, page]))
        let first = try viewport(0)
        let second = try viewport(30)
        var current = target()
        var preparations = 0, grabs = 0, wheels = 0
        let source = Scrolling.Source(
            original: current, current: { current }, done: { preparations > 3 },
            canPost: { true }, post: { _ in wheels += 1 },
            grab: {
                grabs += 1
                return grabs == 1 ? first : second
            }, wait: { _ in })
        let result = try await Scrolling.stitch(
            source: source, region: region, direction: 1, limit: 157, speed: 3,
            prepare: {
                preparations += 1
                let hovered = preparations == 2
                current = hovered ? covered : self.target()
                return !hovered
            })
        XCTAssertEqual(preparations, 3)
        XCTAssertEqual(grabs, 2)
        XCTAssertEqual(wheels, 1)
        try assertIdentical(XCTUnwrap(result?.image), viewport(0, height: 157))
    }

    @MainActor
    func testRightEdgeInterruptionStopsInputAndKeepsOnlyVerifiedFrames() async throws {
        let page = window(7, target().bounds, owner: 8)
        let covered = try XCTUnwrap(focus([window(10, rightEdge), page]))
        try await assertInterruptedScroll(targetAfter: covered, reason: "covered")
    }

    @MainActor
    func testMissingOrChangedTargetKeepsOnlyVerifiedFrames() async throws {
        try await assertInterruptedScroll(targetAfter: nil, reason: "window")
        try await assertInterruptedScroll(targetAfter: target(display: 10), reason: "display")
    }

    @MainActor
    func testLostPostingAccessKeepsOnlyVerifiedFrames() async throws {
        try await assertInterruptedScroll(targetAfter: target(), revokeAccess: true, reason: "permission")
    }

    @MainActor
    private func assertInterruptedScroll(
        targetAfter: Scrolling.Target?, revokeAccess: Bool = false, reason: String
    ) async throws {
        enum Interruption: CaseIterable { case beforeWheel, duringWait, duringGrab }
        let original = target()
        for direction in (revokeAccess ? [1, -1] : [1, -1, 0]) {
            let start = direction < 0 ? 120 : 0
            let step = direction < 0 ? -60 : 60
            let first = try viewport(start, width: 400, height: 200)
            let second = try viewport(start + step, width: 400, height: 200)
            let contaminated = try image(400, 200) { x, y in
                if x >= 380 && (40..<80).contains(y) { return 0xffff0000 }
                return color(x, y + start + step * 2)
            }
            for when in Interruption.allCases {
                var interrupted = false
                var grabs = 0, wheels = 0
                let source = Scrolling.Source(
                    original: original, current: { interrupted ? targetAfter : original }, done: { grabs > 3 },
                    canPost: { direction != 0 && !(interrupted && revokeAccess) }, post: { _ in wheels += 1 },
                    grab: {
                        grabs += 1
                        if grabs == 1 { return first }
                        if grabs == 2 { return second }
                        await Task.yield()
                        if when == .duringGrab { interrupted = true }
                        return contaminated
                    },
                    wait: { _ in
                        await Task.yield()
                        if grabs == 2 && when == .duringWait { interrupted = true }
                    })
                let result = try await Scrolling.stitch(
                    source: source, region: region, direction: direction, limit: 500, speed: 3,
                    update: { _, _ in
                        if grabs == 2 && when == .beforeWheel { interrupted = true }
                    })
                let partial = try XCTUnwrap(result)
                XCTAssertEqual(wheels, direction == 0 ? 0 : (when == .beforeWheel ? 1 : 2))
                XCTAssertEqual(grabs, when == .duringGrab ? 3 : 2)
                let notice = try XCTUnwrap(partial.notice)
                XCTAssertTrue(notice.contains(reason))
                XCTAssertTrue(notice.contains("Stopped at 260 px"))
                try assertIdentical(partial.image, viewport(min(start, start + step), width: 400, height: 260))
            }
        }
    }

    @MainActor
    func testAutomaticFirstFrameAndRetryRequirePostingAccess() async throws {
        let frame = try viewport(0)
        for allowedGrabs in [0, 2] {
            var allowed = allowedGrabs > 0
            var grabs = 0, wheels = 0
            let source = Scrolling.Source(
                original: target(), current: { self.target() }, done: { grabs > 2 },
                canPost: { allowed }, post: { _ in wheels += 1 },
                grab: {
                    grabs += 1
                    return frame
                }, wait: { _ in })
            do {
                // A duplicate second frame schedules a retry without another wheel event.
                let result = try await Scrolling.stitch(
                    source: source, region: region, direction: 1, limit: 500, speed: 3,
                    update: { _, _ in if grabs == allowedGrabs { allowed = false } })
                XCTAssertEqual(allowedGrabs, 2)
                let partial = try XCTUnwrap(result)
                XCTAssertTrue(try XCTUnwrap(partial.notice).contains("permission"))
                try assertIdentical(partial.image, frame)
            } catch {
                XCTAssertEqual(allowedGrabs, 0)
                XCTAssertTrue(error.localizedDescription.contains("Accessibility"))
            }
            XCTAssertEqual(grabs, allowedGrabs)
            XCTAssertEqual(wheels, allowedGrabs == 0 ? 0 : 1)
        }
    }

    @MainActor
    func testPartialOnCaptureOrWheelFailureButNeverOnTaskCancellation() async throws {
        let frame = try viewport(0)
        for failure in ["wheel", "capture", "cancel"] {
            var grabs = 0
            let source = Scrolling.Source(
                original: target(), current: { self.target() }, done: { grabs > 2 },
                canPost: { true },
                post: { _ in
                    if failure == "wheel" { throw CocoaError(.fileReadUnknown) }
                },
                grab: {
                    grabs += 1
                    if grabs == 1 { return frame }
                    if failure == "cancel" { throw CancellationError() }
                    throw CocoaError(.fileReadUnknown)
                }, wait: { _ in })
            do {
                let result = try await Scrolling.stitch(
                    source: source, region: region, direction: 1, limit: 500, speed: 3)
                XCTAssertNotEqual(failure, "cancel")
                let partial = try XCTUnwrap(result)
                XCTAssertTrue(try XCTUnwrap(partial.notice).contains("Stopped at"))
                try assertIdentical(partial.image, frame)
            } catch is CancellationError {
                XCTAssertEqual(failure, "cancel")
            }
            XCTAssertEqual(grabs, failure == "wheel" ? 1 : 2)
        }
    }

    @MainActor
    func testCancelDuringInterruptionDiscardsVerifiedRows() async throws {
        let frame = try viewport(0)
        var cancelled = false
        var grabs = 0, wheels = 0
        let source = Scrolling.Source(
            original: target(), current: { cancelled ? nil : self.target() }, done: { cancelled },
            canPost: { !cancelled }, post: { _ in wheels += 1 },
            grab: {
                grabs += 1
                return frame
            }, wait: { _ in cancelled = true })
        let result = try await Scrolling.stitch(
            source: source, region: region, direction: 1, limit: 500, speed: 3, cancelled: { cancelled })
        XCTAssertNil(result)
        XCTAssertEqual(grabs, 1)
        XCTAssertEqual(wheels, 1)
    }

    @MainActor
    func testChangedOrMissingTargetBlocksWheelAndCapture() async throws {
        let changes: [Scrolling.Target?] = [
            nil, target(window: 10), target(owner: 10), target(display: 10),
            target(x: -501), target(scale: 1), target(top: -149),
        ]
        let frame = try viewport(0)
        for change in changes {
            let source = Scrolling.Source(
                original: target(), current: { change }, done: { false },
                canPost: { true }, post: { _ in XCTFail("Posted to a changed target") },
                grab: {
                    XCTFail("Captured a changed target")
                    return frame
                })
            for wheel: Int32? in [nil, -40] {
                do {
                    _ = try await source.next(wheel: wheel, delay: 0)
                    XCTFail("Expected the capture to abort")
                } catch {
                    XCTAssertTrue(error.localizedDescription.contains("window"))
                }
            }
        }
    }

    @MainActor
    func testRevalidatesAfterPostingAndAfterGrab() async throws {
        let frame = try viewport(0)
        for changeDuringGrab in [false, true] {
            var current: Scrolling.Target? = target()
            var events: [String] = []
            let source = Scrolling.Source(
                original: target(), current: { current }, done: { false },
                canPost: { true }, post: { _ in events.append("wheel") },
                grab: {
                    events.append("grab")
                    await Task.yield()
                    current = nil
                    return frame
                },
                wait: { _ in
                    events.append("wait")
                    await Task.yield()
                    if !changeDuringGrab { current = nil }
                })
            do {
                _ = try await source.next(wheel: 40, delay: 100)
                XCTFail("A change during suspension invalidates the frame")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("window"))
            }
            XCTAssertEqual(events, changeDuringGrab ? ["wheel", "wait", "grab"] : ["wheel", "wait"])
        }
    }

    @MainActor
    func testAccessRevocationBlocksPostingButManualCaptureNeedsNoPermission() async throws {
        let frame = try viewport(0)
        var allowed = true, checks = 0, captures = 0
        let source = Scrolling.Source(
            original: target(), current: { self.target() }, done: { false },
            canPost: {
                checks += 1
                return allowed
            },
            post: { _ in XCTFail("Posted without permission") },
            grab: {
                captures += 1
                return frame
            })
        try source.checkAccess()
        allowed = false
        do {
            _ = try await source.next(wheel: -40, delay: 0)
            XCTFail("Access must be checked again before posting")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Accessibility"))
            XCTAssertTrue(error.localizedDescription.contains("Manual Scrolling"))
        }
        XCTAssertEqual(captures, 0)
        let manual = try await source.next(wheel: nil, delay: 0)
        XCTAssertNotNil(manual)
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(captures, 1)
    }

    @MainActor
    func testFinishBeforeFirstFrameOrDuringDelayDoesNotCapture() async throws {
        let frame = try viewport(0)
        var done = true, posts = 0
        let source = Scrolling.Source(
            original: target(), current: { self.target() }, done: { done },
            canPost: { !done }, post: { _ in posts += 1 },
            grab: {
                XCTFail("Captured after Finish")
                return frame
            },
            wait: { _ in
                await Task.yield()
                done = true
            })
        let first = try await source.next(wheel: nil, delay: 0)
        XCTAssertNil(first)
        done = false
        let delayed = try await source.next(wheel: -40, delay: 100)
        XCTAssertNil(delayed)
        let stopped = try await source.next(wheel: -40, delay: 100)
        XCTAssertNil(stopped)
        XCTAssertEqual(posts, 1)
    }

    @MainActor
    func testFinishDuringGrabDiscardsFrame() async throws {
        let frame = try viewport(0)
        var done = false
        let source = Scrolling.Source(
            original: target(), current: { self.target() }, done: { done },
            canPost: { false }, post: { _ in XCTFail() },
            grab: {
                await Task.yield()
                done = true
                return frame
            })
        let result = try await source.next(wheel: nil, delay: 0)
        XCTAssertNil(result)
    }

    @MainActor
    func testCancellationDuringNonThrowingWaitPreventsCapture() async throws {
        let frame = try viewport(0)
        let source = Scrolling.Source(
            original: target(), current: { self.target() }, done: { false },
            canPost: { false }, post: { _ in XCTFail() },
            grab: {
                XCTFail("Captured after cancellation")
                return frame
            },
            wait: { _ in withUnsafeCurrentTask { $0?.cancel() } })
        let task = Task { @MainActor in try await source.next(wheel: nil, delay: 65) }
        do {
            _ = try await task.value
            XCTFail("Cancellation should propagate even if the wait returns normally")
        } catch is CancellationError {}
    }

    func testUnrelatedOrOppositeFrameDoesNotReplaceReference() async throws {
        let stitcher = VerticalStitcher(direction: 1, limit: 1_000)
        _ = try await stitcher.append(viewport(70))
        for offset in [42, 7_000] {
            let step = try await stitcher.append(viewport(offset))
            XCTAssertEqual(step.motion, .unaligned)
            XCTAssertEqual(step.height, 127)
        }
        _ = try await stitcher.append(viewport(90))
        let result = try await stitcher.finish()
        try assertIdentical(result, viewport(70, height: 147))
    }

    func testUniformFramesAndResize() async throws {
        let stitcher = VerticalStitcher(direction: 0, limit: 500)
        let blank = try image(87, 80) { _, _ in 0xffffffff }
        _ = try await stitcher.append(blank)
        let duplicate = try await stitcher.append(blank)
        XCTAssertEqual(duplicate.motion, .unchanged)
        do {
            _ = try await stitcher.append(viewport(0))
            XCTFail("A capture must keep its original geometry")
        } catch {
            XCTAssertNotNil(error as? LocalizedError)
        }
        let result = try await stitcher.finish()
        try assertIdentical(result, blank)
    }

    func testRepeatedTextLinesWithDistinctLengthsAndLargeMargins() async throws {
        func page(_ offset: Int, _ height: Int) throws -> CGImage {
            try image(420, height) { x, localY in
                let y = localY + offset
                let end = 160 + ((y / 24) * 53) % 118
                return y % 24 < 7 && x > 132 && x < end ? 0xff101010 : 0xfffafafa
            }
        }
        let stitcher = VerticalStitcher(direction: 0, limit: 2_000)
        for offset in [0, 55, 136, 219, 257] {
            _ = try await stitcher.append(page(offset, 204))
        }
        let result = try await stitcher.finish()
        try assertIdentical(result, page(0, 461))
    }

    func testRetinaGridWithShortFinalStep() async throws {
        func grid(_ offset: Int, _ height: Int) throws -> CGImage {
            try image(768, height) { x, y in color(x / 96, (offset + y) / 32) }
        }
        let stitcher = VerticalStitcher(direction: 1, limit: 4_096)
        for offset in [0, 256, 512, 768, 1_024, 1_280, 1_472, 1_472] {
            _ = try await stitcher.append(grid(offset, 672), expected: 240)
        }
        let result = try await stitcher.finish()
        try assertIdentical(result, grid(0, 2_144))
    }

    func testSmallMovingIndicatorIsNotAScroll() async throws {
        func frame(_ offset: Int) throws -> CGImage {
            try image(300, 180) { x, y in
                if (136..<142).contains(x) {
                    return (offset..<(offset + 26)).contains(y) ? 0xff101010 : 0xffffffff
                }
                return color(x, y)
            }
        }
        let stitcher = VerticalStitcher(direction: 0, limit: 500)
        _ = try await stitcher.append(frame(100))
        let indicator = try await stitcher.append(frame(80))
        XCTAssertEqual(indicator.motion, .unchanged)
        let result = try await stitcher.finish()
        try assertIdentical(result, frame(100))
    }

    func testAnimatedPatchAndColorNoise() async throws {
        let stitcher = VerticalStitcher(direction: 0, limit: 500)
        for offset in [0, 29, 90, 163] {
            let frame = try image(231, 184) { x, y in
                if x < 77 && y > 60 && y < 125 { return color(offset + x, y * 7) }
                let noise = UInt32((offset + x * 3 + y) % 4)
                return color(x, y + offset) ^ (noise * 0x010101)
            }
            let step = try await stitcher.append(frame)
            XCTAssertEqual(step.motion, .added)
            XCTAssertEqual(step.height, offset + 184)
        }
    }

    func testLowContrastAndOnePixelSteps() async throws {
        func gradient(_ start: Int, _ height: Int) throws -> CGImage {
            try image(43, height) { _, y in 0xff000000 | (UInt32(y + start) * 0x010101) }
        }
        let stitcher = VerticalStitcher(direction: 0, limit: 300)
        for offset in [0, 1, 2, 11, 90] {
            _ = try await stitcher.append(gradient(offset, 120))
        }
        let result = try await stitcher.finish()
        try assertIdentical(result, gradient(0, 210))
    }

    func testInvalidLimitAndEmptyFinishThrow() async throws {
        let stitcher = VerticalStitcher(direction: 1, limit: 0)
        do {
            _ = try await stitcher.append(viewport(0))
            XCTFail("A zero pixel budget cannot hold a frame")
        } catch { XCTAssertNotNil(error as? LocalizedError) }
        do {
            _ = try await stitcher.finish()
            XCTFail("An empty stitcher cannot produce an image")
        } catch { XCTAssertNotNil(error as? LocalizedError) }
    }
}
