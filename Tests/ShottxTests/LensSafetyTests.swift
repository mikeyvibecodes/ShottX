import AppKit
import XCTest

@testable import Shottx

final class LensSafetyTests: XCTestCase {
    private let frame = CGRect(x: 0, y: 0, width: 160, height: 120)
    private let secret = CGRect(x: 88, y: 54, width: 8, height: 12)
    private let lens = Mark(tool: .magnify, a: CGPoint(x: 24, y: 4), b: CGPoint(x: 136, y: 116), style: 1)
    // At 3×, the center of the secret moves from (92, 60) to (116, 60).
    private let sample = CGPoint(x: 116, y: 60)

    private func fixture() throws -> Document {
        let image = try XCTUnwrap(
            Raster.render(size: frame.size) { context in
                context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
                context.fill(frame)
                context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
                context.fill(secret)
            })
        return Document(image)
    }

    private func magnified(_ image: CGImage?) throws -> String {
        PixelMap.format(PixelMap(try XCTUnwrap(image)).color(at: sample), as: "HEX")
    }

    func testLensHonorsOverlayExclusionAndCopiesLaterInkWithoutSamplingOtherLenses() throws {
        let doc = try fixture()
        let blue = try XCTUnwrap(
            Raster.render(size: secret.size) { context in
                context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
                context.fill(frame)
            })
        let index = doc.insert(Mark(tool: .overlay, a: secret.origin, b: secret.endPoint, asset: doc.add(blue)))
        _ = doc.insert(lens)
        XCTAssertEqual(try magnified(doc.rendered()), "#0000FF")
        XCTAssertEqual(try magnified(doc.rendered(excluding: index)), "#FF0000")

        _ = doc.insert(lens)
        _ = doc.insert(Mark(tool: .oval, a: secret.origin, b: secret.endPoint, color: 0, style: 1))
        XCTAssertEqual(try magnified(doc.rendered()), "#000000")
        let copy = Raster.render(size: frame.size) { doc.draw(lens, in: $0, bounds: frame) }
        XCTAssertEqual(try magnified(copy), "#000000")
        let source = try XCTUnwrap(doc.redactionSource(secret))
        XCTAssertEqual(PixelMap.format(PixelMap(source).color(at: source.pixels.middle), as: "HEX"), "#FF0000")
    }

    func testLensKeepsTransparentReplacementAndIsolatedTextHolesDistinct() throws {
        let doc = try fixture()
        let transparent = try XCTUnwrap(Raster.render(size: secret.size) { _ in })
        let patch = Mark(tool: .blur, a: secret.origin, b: secret.endPoint, opacity: 0, asset: doc.add(transparent))
        let index = doc.insert(patch)
        _ = doc.insert(lens)
        XCTAssertEqual(try magnified(doc.rendered()), "#00000000")
        doc.page.marks[index].isolatedText = true
        XCTAssertEqual(try magnified(doc.rendered()), "#FF0000")
    }

    func testShortRulerNearAnExistingCropKeepsOnlyTheSelectedPartOfItsBadge() throws {
        let doc = try fixture()
        doc.crop(to: CGRect(x: 10, y: 32, width: 140, height: 88))
        // With no room above the line, the badge is placed below it.
        _ = doc.insert(Mark(tool: .ruler, a: CGPoint(x: 60, y: 38), b: CGPoint(x: 80, y: 38), text: "20 px"))
        let strip = CGRect(x: 50, y: 58, width: 40, height: 32)
        let expected = try Export.png(XCTUnwrap(doc.rendered(strip)))
        XCTAssertNotEqual(expected, try Export.png(XCTUnwrap(doc.rendered(strip, excluding: 0))))
        doc.crop(to: strip)
        XCTAssertEqual(try Export.png(XCTUnwrap(doc.rendered())), expected)
    }

    func testHiddenBadgeStaysOutsideRepeatedCropsAndQuarterTurns() throws {
        let doc = try fixture()
        _ = doc.insert(Mark(tool: .ruler, a: CGPoint(x: 20, y: 16), b: CGPoint(x: 140, y: 16), text: "120 px"))
        doc.crop(to: CGRect(x: 0, y: 36, width: 160, height: 84))
        doc.crop(to: CGRect(x: 16, y: 38, width: 128, height: 66))
        let page = try JSONDecoder().decode(Page.self, from: JSONEncoder().encode(doc.page))
        let reopened = Document(page: page, assets: doc.assets)
        for _ in 0..<4 {
            let rendered = try XCTUnwrap(reopened.rendered())
            let withoutRuler = try XCTUnwrap(reopened.rendered(excluding: 0))
            XCTAssertEqual(try Export.png(rendered), try Export.png(withoutRuler))
            reopened.rotate(clockwise: true)
        }
        reopened.uncrop()
        XCTAssertNotEqual(try Export.png(XCTUnwrap(reopened.rendered())), try Export.png(reopened.base))
    }
}
