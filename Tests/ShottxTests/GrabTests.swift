import AppKit
import XCTest

@testable import Shottx

final class GrabTests: XCTestCase {
    // Each opaque pixel has its own red value. A negative value represents transparency.
    private func fixture(_ rows: [[Int]]) throws -> CGImage {
        try XCTUnwrap(
            Raster.render(size: CGSize(width: rows[0].count, height: rows.count)) { context in
                for (y, row) in rows.enumerated() {
                    for (x, red) in row.enumerated() where red >= 0 {
                        context.setFillColor(CGColor(srgbRed: CGFloat(red) / 255, green: 0, blue: 0, alpha: 1))
                        context.fill(CGRect(x: x, y: y, width: 1, height: 1))
                    }
                }
            })
    }

    private func rows(_ image: CGImage) throws -> [[Int]] {
        let width = image.width, height = image.height
        let context = try XCTUnwrap(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return try withExtendedLifetime(context) {
            let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            return (0..<height).map { y in
                (0..<width).map { x in
                    let i = (y * width + x) * 4
                    return pixels[i + 3] == 0 ? -1 : Int(pixels[i])
                }
            }
        }
    }

    func testStaggeredDisplaysPreserveGapsAndRetinaPixels() throws {
        let left = CGRect(x: -2, y: 0, width: 2, height: 2)
        let right = CGRect(x: 0, y: 1, width: 2, height: 2)
        let low = try fixture([[10, 20], [30, 40]])
        let high = try fixture([[1, 2, 3, 4], [5, 6, 7, 8], [9, 10, 11, 12], [13, 14, 15, 16]])
        let rect = CGRect(x: -1, y: 0.5, width: 2.5, height: 2)
        let result = try Grab.composite(rect, frames: [(left, low), (right, high)])
        XCTAssertEqual(result.scale, 2)
        let expected = [
            [-1, -1, 5, 6, 7], [20, 20, 9, 10, 11],
            [20, 20, 13, 14, 15], [40, 40, -1, -1, -1],
        ]
        XCTAssertEqual(try rows(result.image), expected)

        // Repeat and legacy supply just the pixel-aligned portions of each display.
        let live = try Grab.composite(
            rect,
            frames: [
                (CGRect(x: -1, y: 0, width: 1, height: 2), try fixture([[20], [40]])),
                (
                    CGRect(x: 0, y: 1, width: 1.5, height: 1.5),
                    try fixture([[5, 6, 7], [9, 10, 11], [13, 14, 15]])
                ),
            ])
        XCTAssertEqual(try rows(live.image), expected)

        let single = try Grab.composite(left, frames: [(left, low), (right, high)])
        XCTAssertEqual(single.scale, 1)
        XCTAssertEqual(try rows(single.image), [[10, 20], [30, 40]])
    }

    func testRetinaCropBelowPrimaryDisplay() throws {
        let source = try fixture([[1, 2, 3, 4], [5, 6, 7, 8], [9, 10, 11, 12], [13, 14, 15, 16]])
        let frame = CGRect(x: 10, y: -2, width: 2, height: 2)
        let selection = CGRect(x: 10.5, y: -2, width: 1, height: 0.5)
        let result = try Grab.composite(selection, frames: [(frame, source)])
        XCTAssertEqual(result.scale, 2)
        XCTAssertEqual(try rows(result.image), [[14, 15]])
    }

    func testRejectsMissingDisplaysEmptyAndOversizedAreas() throws {
        let frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        let frames = [(frame, try fixture([[10]]))]
        XCTAssertThrowsError(try Grab.composite(frame, frames: []))
        XCTAssertThrowsError(try Grab.composite(.zero, frames: frames))
        XCTAssertThrowsError(try Grab.composite(frame.offsetBy(dx: 1, dy: 0), frames: frames))
        XCTAssertThrowsError(try Grab.composite(CGRect(x: 0, y: 0, width: 400_001, height: 1), frames: frames))
    }

    private typealias Window = CaptureEngine.Window

    func testQuartzWindowMetadataRetainsIdentityAndConvertsAbovePrimaryDisplay() {
        let quartz = CGRect(x: -320, y: -200, width: 300, height: 120)
        func info(_ number: UInt32, pid: Int32 = 42, visible: Bool = true, alpha: Double = 1) -> [String: Any] {
            [
                kCGWindowNumber as String: NSNumber(value: number),
                kCGWindowOwnerPID as String: NSNumber(value: pid),
                kCGWindowBounds as String: quartz.dictionaryRepresentation,
                kCGWindowLayer as String: NSNumber(value: 0),
                kCGWindowIsOnscreen as String: NSNumber(value: visible),
                kCGWindowAlpha as String: NSNumber(value: alpha),
            ]
        }
        let ordered = [info(1, pid: 88), info(2, visible: false), info(3), info(4, alpha: 0), info(5)]
        let windows = CaptureEngine.visibleWindows(in: ordered, primaryTop: 900, excluding: 88)
        let rect = CGRect(x: -320, y: 980, width: 300, height: 120)
        XCTAssertEqual(
            windows,
            [
                Window(id: 3, pid: 42, rect: rect, layer: 0),
                Window(id: 5, pid: 42, rect: rect, layer: 0),
            ])
    }

    func testWindowSelectionKeepsExposedEdgeAndFirstIdenticalWindowAfterFocusChange() throws {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 80)
        let covering = Window(id: 1, pid: 10, rect: rect.offsetBy(dx: 1, dy: 0), layer: 0)
        let front = Window(id: 2, pid: 20, rect: rect, layer: 0)
        let back = Window(id: 3, pid: 20, rect: rect, layer: 0)
        let snapshot = [covering, front, back]
        let edge = CGPoint(x: 0.5, y: 40)
        var geometry = SelectorGeometry(displays: [.init(frame: rect, scaleX: 2, scaleY: 2)], position: edge)
        var picker = Selector.Picker(mode: .area, canCycle: true, windows: snapshot.map(\.rect))
        XCTAssertNil(picker.space(pressed: true, isRepeat: false, geometry: &geometry))
        guard case .window(let index) = picker.selection(in: geometry) else { return XCTFail("Expected a window") }
        let picked = snapshot[index]
        let selected = try XCTUnwrap(Grab.selectedWindow(picked.rect, in: snapshot, afterFreeze: snapshot))
        XCTAssertEqual(selected, picked)
        XCTAssertEqual(selected.id, front.id)
        XCTAssertEqual(try selected.resolved(in: [back, front, covering]), front)

        let moved = Window(id: front.id, pid: front.pid, rect: rect.offsetBy(dx: -300, dy: 70), layer: 0)
        XCTAssertEqual(try selected.resolved(in: [back, moved]), moved)
        XCTAssertThrowsError(try selected.resolved(in: [back, covering]))
        XCTAssertThrowsError(try selected.resolved(in: []))
        let wrongOwner = Window(id: front.id, pid: 90, rect: rect, layer: 0)
        XCTAssertThrowsError(try selected.resolved(in: [wrongOwner, back]))
        XCTAssertFalse(selected.matches(id: front.id, owner: nil))
    }

    func testWindowChangedDuringFreezeIsRejectedWithoutRejectingUnrelatedChanges() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 80)
        let front = Window(id: 1, pid: 10, rect: rect, layer: 0)
        let back = Window(id: 2, pid: 10, rect: rect, layer: 0)
        let other = Window(id: 3, pid: 11, rect: rect.offsetBy(dx: 200, dy: 0), layer: 0)
        let newOwner = Window(id: front.id, pid: 11, rect: rect, layer: 0)
        let moved = Window(id: front.id, pid: front.pid, rect: rect.offsetBy(dx: 1, dy: 0), layer: 0)
        XCTAssertNil(Grab.selectedWindow(rect, in: [front], afterFreeze: [newOwner]))
        XCTAssertNil(Grab.selectedWindow(rect, in: [front], afterFreeze: [moved]))
        XCTAssertNil(Grab.selectedWindow(rect, in: [front, back], afterFreeze: [back, front]))
        XCTAssertNil(Grab.selectedWindow(rect, in: [front], afterFreeze: []))
        XCTAssertNil(Grab.selectedWindow(other.rect, in: [front], afterFreeze: [front, other]))
        XCTAssertEqual(Grab.selectedWindow(rect, in: [other, front], afterFreeze: [front]), front)
    }

    func testActiveWindowIgnoresOtherOwnersAndTransientLayersAndPinsTheID() throws {
        let rect = CGRect(x: 10, y: 20, width: 100, height: 80)
        let panel = Window(id: 1, pid: 10, rect: rect, layer: 3)
        let other = Window(id: 2, pid: 11, rect: rect, layer: 0)
        let front = Window(id: 3, pid: 10, rect: rect, layer: 0)
        let back = Window(id: 4, pid: 10, rect: rect, layer: 0)
        let selected = try XCTUnwrap(Grab.activeWindow(owner: 10, in: [panel, other, front, back]))
        XCTAssertEqual(selected, front)
        XCTAssertEqual(try selected.resolved(in: [back, front]), front)
        XCTAssertThrowsError(try selected.resolved(in: [panel, other, back]))
        XCTAssertNil(Grab.activeWindow(owner: 10, in: [panel, other]))
    }

    func testWindowMattesAndCenteredWallpaperCrop() throws {
        let source = try fixture([[-1, 30], [22, -1]])
        let frame = CGRect(x: 0, y: 0, width: 2, height: 2)
        let wallpaper = Grab.Wallpaper(
            image: try fixture([[1, 2, 3, 4], [5, 6, 7, 8]]),
            screen: frame, allowClipping: true)
        XCTAssertTrue(try Grab.matte(source, background: "Transparent", frame: frame) === source)
        XCTAssertEqual(try rows(Grab.matte(source, background: "White", frame: frame)), [[255, 30], [22, 255]])
        XCTAssertEqual(try rows(Grab.matte(source, background: "Black", frame: frame)), [[0, 30], [22, 0]])
        let result = try Grab.matte(source, background: "Wallpaper", frame: frame, wallpapers: [wallpaper])
        XCTAssertEqual(try rows(result), [[2, 30], [22, 7]])
        XCTAssertThrowsError(try Grab.matte(source, background: "Wallpaper", frame: frame))
    }

    func testWindowMatteUsesCustomSRGBAndPreservesOpaquePixels() throws {
        let source = try fixture([[-1, 30], [22, -1]])
        let result = try Grab.matte(source, background: "Color", frame: source.pixels, rgb: 0x428ED1)
        let map = PixelMap(result)
        XCTAssertEqual(PixelMap.format(map.color(at: .zero), as: "HEX"), "#428ED1")
        XCTAssertEqual(PixelMap.format(map.color(at: CGPoint(x: 1, y: 0)), as: "HEX"), "#1E0000")
    }

    func testWallpaperUsesGlobalRetinaWindowPositionWithShadowPadding() throws {
        let image = try fixture([[-1, -1], [-1, 40]])
        let screen = CGRect(x: -2, y: 3, width: 2, height: 2)
        let desktop = try fixture([[1, 2, 3, 4], [5, 6, 7, 8], [9, 10, 11, 12], [13, 14, 15, 16]])
        let wallpaper = Grab.Wallpaper(image: desktop, screen: screen, screenScale: 2)
        let window = CGRect(x: -1.75, y: 3.25, width: 0.5, height: 0.5)
        let frame = Grab.captureFrame(image, window: window, scale: 2)
        XCTAssertEqual(frame, CGRect(x: -2, y: 3, width: 1, height: 1))
        let result = try Grab.matte(image, background: "Wallpaper", frame: frame, wallpapers: [wallpaper])
        XCTAssertEqual(try rows(result), [[9, 10], [13, 40]])
    }

    func testWallpaperIsClippedSeparatelyForEachDisplay() throws {
        let image = try fixture([[-1, -1], [-1, -1]])
        let frame = CGRect(x: -1, y: 0, width: 2, height: 2)
        let left = Grab.Wallpaper(
            image: try fixture([[1, 2, 3, 4], [5, 6, 7, 8]]),
            screen: CGRect(x: -2, y: 0, width: 2, height: 2), allowClipping: true)
        let right = Grab.Wallpaper(
            image: try fixture([[10, 11], [12, 13]]),
            screen: CGRect(x: 0, y: 0, width: 2, height: 2))
        let result = try Grab.matte(image, background: "Wallpaper", frame: frame, wallpapers: [right, left])
        XCTAssertEqual(try rows(result), [[3, 10], [7, 12]])
    }

    func testWallpaperFitPreservesDesktopFillColor() throws {
        let image = try fixture([[-1, -1], [-1, -1], [-1, -1], [-1, -1]])
        let frame = CGRect(x: 0, y: 0, width: 2, height: 4)
        let wallpaper = Grab.Wallpaper(
            image: try fixture([[1, 2], [3, 4]]), screen: frame,
            allowClipping: false, fill: .white)
        let result = try Grab.matte(image, background: "Wallpaper", frame: frame, wallpapers: [wallpaper])
        XCTAssertEqual(try rows(result), [[255, 255], [1, 2], [3, 4], [255, 255]])
    }

    @MainActor
    func testCountdownClearsProgressOnCompletionAndCancellation() async throws {
        var messages: [String] = []
        try await Grab.countdown(seconds: 0) { messages.append($0) }
        XCTAssertEqual(messages, ["Capturing in 1…", ""])

        messages.removeAll()
        let task = Task { @MainActor in
            try await Grab.countdown(seconds: 61) { message in
                messages.append(message)
                if !message.isEmpty { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            try await task.value
            XCTFail("A cancelled countdown should stop before capture.")
        } catch is CancellationError {}
        XCTAssertEqual(messages, ["Capturing in 60…", ""])
    }
}
