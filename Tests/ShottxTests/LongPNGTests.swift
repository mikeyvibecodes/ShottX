import AppKit
import XCTest

@testable import Shottx

final class LongPNGTests: XCTestCase {
    private func fixture() throws -> CGImage {
        let size = CGSize(width: 3, height: 400_000)
        return try XCTUnwrap(
            Raster.render(size: size) { ctx in
                ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: 3, height: 1))
                ctx.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
                ctx.fill(CGRect(x: 1, y: 123_456, width: 1, height: 1))
                ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 399_999, width: 3, height: 1))
            })
    }

    private func check(_ image: CGImage) {
        XCTAssertEqual(image.width, 3)
        XCTAssertEqual(image.height, 400_000)
        let map = PixelMap(image)
        func color(_ x: Int, _ y: Int) -> String {
            PixelMap.format(map.color(at: CGPoint(x: x, y: y)), as: "HEX")
        }
        XCTAssertEqual(color(0, 0), "#FF0000")
        XCTAssertEqual(color(1, 123_456), "#00FF00")
        XCTAssertEqual(color(2, 399_999), "#0000FF")
        XCTAssertEqual(map.color(at: CGPoint(x: 2, y: 123_456)).alphaComponent, 0)
    }

    func testScrollLimitRoundTripWithFileAndHistory() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = try fixture()
        let file = root.appending(path: "long.png")
        try Export.png(image).write(to: file)
        check(try XCTUnwrap(Raster.read(file)))
        let doc = Document(image)
        let store = HistoryStore(directory: root.appending(path: "history"))
        store.record(doc.page, assets: doc.assets, limit: 1)
        check(try XCTUnwrap(store.load().first?.1[doc.page.base]))
    }

    func testLongPNGFallbackValidatesDimensionsChecksumsAndEnd() throws {
        let data = try Export.png(fixture())
        check(try XCTUnwrap(LongPNG.decode(data)))
        var changed = data
        changed[20] = 255
        XCTAssertNil(LongPNG.decode(changed))
        changed = data
        let idat = try XCTUnwrap(data.range(of: Data("IDAT".utf8)))
        changed[idat.upperBound] ^= 1
        XCTAssertNil(LongPNG.decode(changed))
        XCTAssertNil(LongPNG.decode(data.dropLast(1)))
        XCTAssertNil(LongPNG.decode(data + Data([0])))
    }
}
