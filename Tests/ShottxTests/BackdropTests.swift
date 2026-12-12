import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import Shottx

final class BackdropTests: XCTestCase {
    private typealias Settings = Backdrop.Settings
    private typealias Renderer = Backdrop.Renderer

    private func source(_ width: Int, _ height: Int, opaque: Bool = true) throws -> CGImage {
        let context = try XCTUnwrap(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.clear(bounds)
        if opaque {
            context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            context.fill(bounds)
            context.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
        }
        return try XCTUnwrap(context.makeImage())
    }

    // Read output rows top to bottom without applying an AppKit coordinate transform.
    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> [Int] {
        let data = try XCTUnwrap(image.dataProvider?.data)
        let bytes = try XCTUnwrap(CFDataGetBytePtr(data))
        let offset = y * image.bytesPerRow + x * 4
        let valid =
            (0..<image.width).contains(x) && (0..<image.height).contains(y)
            && offset + 4 <= CFDataGetLength(data)
        let address = try XCTUnwrap(valid ? bytes.advanced(by: offset) : nil)
        return (0..<4).map { Int(address[$0]) }
    }

    private var flat: Settings {
        Settings(
            fill: .solid, palette: .init(0xFFFFFF, 0x000000, 0x0000FF, 0xFFFF00),
            inset: 0, innerRadius: 0, shadow: false)
    }

    func testAspectPresetsPreserveSourcePixelsAndClampOffsets() {
        let size = CGSize(width: 137, height: 72)
        var settings = flat
        settings.inset = 11
        for aspect in Backdrop.Aspect.allCases {
            settings.aspect = aspect
            settings.offset = .zero
            let centered = Backdrop.Layout(source: size, settings: settings)
            XCTAssertEqual(centered.frame.size, size)
            XCTAssertGreaterThanOrEqual(centered.frame.minX, 11)
            XCTAssertGreaterThanOrEqual(centered.frame.minY, 11)
            XCTAssertEqual(centered.frame.midX, centered.canvas.width / 2, accuracy: 0.5)
            XCTAssertEqual(centered.frame.midY, centered.canvas.height / 2, accuracy: 0.5)
            if let (p, q) = aspect.ratio {
                XCTAssertEqual(centered.canvas.width * CGFloat(q), centered.canvas.height * CGFloat(p))
            } else {
                XCTAssertEqual(centered.canvas, CGSize(width: 159, height: 94))
            }
            settings.offset = CGSize(width: 1000, height: -1000)
            let moved = Backdrop.Layout(source: size, settings: settings)
            XCTAssertEqual(moved.frame.maxX, moved.canvas.width)
            XCTAssertEqual(moved.frame.minY, 0)
        }
    }

    func testDragSnapsInScreenPointsAndAllowsPreciseOrAxisLockedMotion() {
        var settings = flat
        settings.inset = 40
        let layout = Backdrop.Layout(source: CGSize(width: 800, height: 420), settings: settings)
        let start = CGSize(width: -20, height: 1)
        let drag = CGSize(width: 8, height: -4)
        XCTAssertEqual(
            layout.moved(from: start, by: drag, scale: 0.5, snapping: true),
            CGSize(width: 0, height: -7))
        XCTAssertEqual(
            layout.moved(from: start, by: drag, scale: 0.5),
            CGSize(width: -4, height: -7))
        XCTAssertEqual(
            layout.moved(from: start, by: drag, scale: 0.5, snapping: true, lockAxis: true),
            CGSize(width: 0, height: 1))
        XCTAssertEqual(
            layout.moved(from: start, by: CGSize(width: 4, height: 35), scale: 0.5, lockAxis: true),
            CGSize(width: -20, height: 40))
        XCTAssertEqual(
            layout.moved(from: .zero, by: CGSize(width: 3, height: -2), scale: 2, snapping: true),
            CGSize(width: 2, height: 0))
    }

    func testKeyboardNudgesReachBothEdgesWithOddPaddingAndOneFixedAxis() {
        var settings = flat
        settings.aspect = .square
        let layout = Backdrop.Layout(source: CGSize(width: 65, height: 40), settings: settings)
        let single = layout.moved(from: .zero, by: CGSize(width: 0, height: 1))
        XCTAssertEqual(single, CGSize(width: 0, height: 1))
        let shifted = layout.moved(from: single, by: CGSize(width: 0, height: 10))
        XCTAssertEqual(shifted.height, 11)
        XCTAssertEqual(
            layout.moved(from: shifted, by: CGSize(width: 10, height: 10)),
            CGSize(width: 0, height: 13))
        XCTAssertEqual(
            layout.moved(from: shifted, by: CGSize(width: -10, height: -100)),
            CGSize(width: 0, height: -12))
    }

    func testPaletteFlipAndClockwiseRotationPreserveTheFourCorners() {
        let palette = Backdrop.Palette(1, 2, 3, 4)
        XCTAssertEqual(palette.flipped, Backdrop.Palette(2, 1, 4, 3))
        XCTAssertEqual(palette.clockwise, Backdrop.Palette(3, 1, 4, 2))
        XCTAssertEqual(palette.flipped.flipped, palette)
        XCTAssertEqual(palette.clockwise.clockwise.clockwise.clockwise, palette)
    }

    func testFrameAndShadowDragsReusePreviewLayersUntilTheFillChanges() async throws {
        let renderer = Renderer(source: try source(2400, 900))
        let sourceSize = CGSize(width: 2400, height: 900)
        var settings = Settings.standard(for: sourceSize)
        func request() -> Backdrop.Background {
            let layout = Backdrop.Layout(source: sourceSize, settings: settings)
            return Backdrop.Background(settings, canvas: layout.canvas)
        }
        let foreground = try await renderer.previewSource()
        XCTAssertEqual(foreground.width, 1600)
        XCTAssertEqual(foreground.height, 600)
        let initial = request()
        let mesh = try await renderer.previewBackground(initial)
        for inset in stride(from: 5, through: 250, by: 5) {
            settings.inset = CGFloat(inset)
            settings.offset = CGSize(width: inset, height: -inset)
            settings.opacity = CGFloat(inset % 100)
            settings.distance = -CGFloat(inset) / 2
            settings.softness = CGFloat(inset)
            settings.outerRadius = CGFloat(inset) / 2
            settings.innerRadius = CGFloat(inset) / 4
            XCTAssertEqual(request(), initial)
        }
        let reused = try await renderer.previewBackground(request())
        let sameForeground = try await renderer.previewSource()
        XCTAssertTrue(mesh === reused)
        XCTAssertTrue(foreground === sameForeground)
        settings.palette = settings.palette.flipped
        XCTAssertNotEqual(request(), initial)
        let changed = try await renderer.previewBackground(request())
        XCTAssertEqual(try pixel(changed, 0, 0), try pixel(mesh, mesh.width - 1, 0))
    }

    func testBackgroundPreviewUsesBoundedAspectCorrectGradientsAndTracksPhotoBlur() async throws {
        let renderer = Renderer(source: try source(10, 10))
        var settings = flat
        settings.fill = .diagonal
        let canvas = CGSize(width: 4800, height: 2400)
        let wide = Backdrop.Background(settings, canvas: canvas)
        let preview = try await renderer.previewBackground(wide)
        XCTAssertEqual(preview.width, 384)
        XCTAssertEqual(preview.height, 192)
        XCTAssertGreaterThan(try pixel(preview, 0, 0)[0], 250)
        XCTAssertLessThan(try pixel(preview, 383, 191)[0], 5)
        XCTAssertNotEqual(wide, Backdrop.Background(settings, canvas: CGSize(width: 800, height: 800)))

        settings.fill = .image
        let photo = Backdrop.Background(settings, canvas: canvas)
        settings.imageBlur += 1
        XCTAssertNotEqual(photo, Backdrop.Background(settings, canvas: canvas))
        settings.imageBlur -= 1
        settings.imageURL = URL(fileURLWithPath: "/tmp/other-photo.png")
        XCTAssertNotEqual(photo, Backdrop.Background(settings, canvas: canvas))
    }

    func testSolidBackgroundAndPositiveOffsetsMoveRightAndDown() async throws {
        let renderer = Renderer(source: try source(5, 4))
        var settings = flat
        settings.inset = 3
        settings.offset = CGSize(width: 2, height: 1)
        let image = try await renderer.render(settings)
        XCTAssertEqual(image.width, 11)
        XCTAssertEqual(image.height, 10)
        XCTAssertEqual(try pixel(image, 4, 4), [255, 255, 255, 255])
        XCTAssertEqual(try pixel(image, 5, 4), [255, 0, 0, 255])
        XCTAssertEqual(try pixel(image, 9, 7), [0, 255, 0, 255])
        XCTAssertEqual(try pixel(image, 9, 8), [255, 255, 255, 255])
    }

    func testGradientDirectionsAndMeshCornerOrder() async throws {
        let renderer = Renderer(source: try source(100, 100, opaque: false))
        var settings = flat
        settings.fill = .vertical
        let vertical = try await renderer.render(settings)
        XCTAssertGreaterThan(try pixel(vertical, 90, 1)[0], 245)
        XCTAssertLessThan(try pixel(vertical, 10, 98)[0], 10)

        settings.fill = .diagonal
        let diagonal = try await renderer.render(settings)
        XCTAssertGreaterThan(try pixel(diagonal, 1, 1)[0], 245)
        XCTAssertEqual(try pixel(diagonal, 99, 0)[0], 128, accuracy: 3)
        XCTAssertLessThan(try pixel(diagonal, 98, 98)[0], 10)

        settings.fill = .radial
        let radial = try await renderer.render(settings)
        XCTAssertGreaterThan(try pixel(radial, 50, 50)[0], 245)
        XCTAssertLessThan(try pixel(radial, 1, 1)[0], 10)

        settings.fill = .mesh
        let mesh = try await renderer.render(settings)
        for (x, y, expected) in [
            (0, 0, [255, 255, 255]), (99, 0, [0, 0, 0]),
            (0, 99, [0, 0, 255]), (99, 99, [255, 255, 0]),
        ] {
            let actual = try pixel(mesh, x, y)
            for channel in 0..<3 { XCTAssertEqual(actual[channel], expected[channel], accuracy: 3) }
        }
        settings.palette.start = 0x000000
        let changed = try await renderer.render(settings)
        XCTAssertLessThan(try pixel(changed, 0, 0)[0], 4)
    }

    func testInnerAndOuterRadiiAndShadowUseSeparateClips() async throws {
        let renderer = Renderer(source: try source(40, 40))
        var settings = flat
        settings.inset = 20
        settings.outerRadius = 15
        settings.innerRadius = 12
        settings.shadow = true
        settings.opacity = 60
        settings.softness = 0
        settings.distance = 10
        let image = try await renderer.render(settings)
        XCTAssertEqual(try pixel(image, 0, 0)[3], 0)
        XCTAssertEqual(try pixel(image, 20, 20), [255, 255, 255, 255])
        XCTAssertEqual(try pixel(image, 40, 20), [255, 0, 0, 255])
        XCTAssertEqual(try pixel(image, 40, 15), [255, 255, 255, 255])
        XCTAssertEqual(try pixel(image, 40, 65)[0], 102, accuracy: 3)
        XCTAssertEqual(try pixel(image, 40, 72), [255, 255, 255, 255])
    }

    func testImageBackgroundBlurKeepsEdgesOpaqueAndMissingFilesFail() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        let target = try XCTUnwrap(
            CGImageDestinationCreateWithURL(
                url as CFURL, UTType.png.identifier as CFString, 1, nil
            ))
        CGImageDestinationAddImage(target, try source(60, 30), nil)
        XCTAssertTrue(CGImageDestinationFinalize(target))

        let renderer = Renderer(source: try source(80, 80, opaque: false))
        var settings = flat
        settings.fill = .image
        settings.imageURL = url
        settings.imageBlur = 0
        let sharp = try await renderer.render(settings, preview: true)
        XCTAssertGreaterThan(try pixel(sharp, 0, 10)[0], 245)
        XCTAssertGreaterThan(try pixel(sharp, 79, 70)[1], 245)
        settings.imageBlur = 8
        let blurred = try await renderer.render(settings)
        XCTAssertGreaterThan(try pixel(blurred, 40, 39)[0], 60)
        XCTAssertGreaterThan(try pixel(blurred, 40, 39)[1], 60)
        XCTAssertEqual(try pixel(blurred, 0, 0)[3], 255)
        try FileManager.default.removeItem(at: url)
        do {
            _ = try await renderer.render(settings)
            XCTFail("An unavailable image should prevent applying the preset")
        } catch Backdrop.RenderError.image {}
    }

    func testPreviewIsBoundedAndExportRetainsFullResolution() async throws {
        let renderer = Renderer(source: try source(3000, 1300))
        var settings = flat
        settings.inset = 100
        let preview = try await renderer.render(settings, preview: true)
        XCTAssertEqual(preview.width, 1600)
        XCTAssertEqual(preview.height, 750)
        let output = try await renderer.render(settings)
        XCTAssertEqual(output.width, 3200)
        XCTAssertEqual(output.height, 1500)
        XCTAssertEqual(try pixel(output, 100, 100), [255, 0, 0, 255])
        XCTAssertEqual(try pixel(output, 3099, 1399), [0, 255, 0, 255])
    }

    func testExcessiveCanvasIsRejectedBeforeAllocatingOutput() async throws {
        let renderer = Renderer(source: try source(10_000, 2))
        var settings = flat
        settings.aspect = .square
        do {
            _ = try await renderer.render(settings)
            XCTFail("An oversized canvas should not be allocated")
        } catch Backdrop.RenderError.size {}
        let preview = try await renderer.render(settings, preview: true)
        XCTAssertEqual(preview.width, 1600)
        XCTAssertEqual(preview.height, 1600)
    }

    func testPresetRoundTripAndRemovalDiscardUnusedFileReferences() throws {
        let suite = "BackdropTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var settings = flat
        settings.offset = CGSize(width: 32, height: -48)
        settings.aspect = .story
        settings.imageURL = URL(fileURLWithPath: "/tmp/backdrop.jpg")
        let plain = Backdrop.Preset(name: "Plain", settings: settings)
        XCTAssertNil(plain.settings.imageURL)
        settings.fill = .image
        let photo = Backdrop.Preset(name: "Photo", settings: settings)
        try Backdrop.Preset.save([plain, photo], to: defaults)
        XCTAssertEqual(Backdrop.Preset.load(from: defaults), [plain, photo])
        XCTAssertEqual(photo.settings, settings)
        try Backdrop.Preset.save([plain], to: defaults)
        XCTAssertEqual(Backdrop.Preset.load(from: defaults), [plain])
    }
}
