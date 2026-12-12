import AppKit
import XCTest

@testable import Shottx

final class PixelMapTests: XCTestCase {
    // Explicit top-to-bottom, straight-alpha rows with padding. Using a second
    // drawing context here could mask a flip or alpha mistake in the decoder.
    private func makeMap(_ rows: [String]) throws -> PixelMap {
        let colors: [Character: [UInt8]] = [
            ".": [255, 255, 255, 255], "#": [0, 0, 0, 255], "g": [119, 119, 119, 255],
            "R": [255, 0, 0, 255], "G": [0, 255, 0, 255], "B": [0, 0, 255, 255],
            "r": [255, 0, 0, 128], "_": [0, 255, 0, 0],
            "1": [5, 5, 5, 255], "2": [10, 10, 10, 255],
        ]
        let width = try XCTUnwrap(rows.first).count
        var bytes: [UInt8] = []
        for row in rows {
            XCTAssertEqual(row.count, width)
            for key in row { bytes.append(contentsOf: try XCTUnwrap(colors[key])) }
            bytes.append(contentsOf: [0, 0, 0, 255])
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        let image = try XCTUnwrap(
            CGImage(
                width: width, height: rows.count, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: (width + 1) * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            ))
        return PixelMap(image)
    }

    func testTopLeftCoordinatesPaddingAndClampedSampling() throws {
        let map = try makeMap(["RG", "B."])
        XCTAssertEqual(PixelMap.format(map.color(at: .zero), as: "HEX"), "#FF0000")
        XCTAssertEqual(PixelMap.format(map.color(at: CGPoint(x: 1.9, y: 0.9)), as: "HEX"), "#00FF00")
        XCTAssertEqual(PixelMap.format(map.color(at: CGPoint(x: -2, y: 2)), as: "HEX"), "#0000FF")
        XCTAssertEqual(PixelMap.format(map.color(at: CGPoint(x: 99, y: 99)), as: "HEX"), "#FFFFFF")
    }

    func testDarkestUsesExactlyTwentyPixelsPerAxis() throws {
        let white = String(repeating: ".", count: 22)
        var rows = Array(repeating: white, count: 22)
        rows[0] = String(repeating: "#", count: 22)
        rows[21] = rows[0]
        rows[1] = "#R" + String(repeating: ".", count: 19) + "#"
        rows[20] = "#" + String(repeating: ".", count: 19) + "B#"
        let map = try makeMap(rows)
        let darkest = map.color(at: CGPoint(x: 11, y: 11), darkest: true)
        XCTAssertEqual(PixelMap.format(darkest, as: "HEX"), "#0000FF")
        XCTAssertEqual(PixelMap.format(map.color(at: .zero, darkest: true), as: "HEX"), "#000000")
        rows[1] = "##" + String(repeating: ".", count: 19) + "#"
        let lowerCorner = try makeMap(rows).color(at: CGPoint(x: 11, y: 11), darkest: true)
        XCTAssertEqual(PixelMap.format(lowerCorner, as: "HEX"), "#000000")
    }

    func testAverageIncludesTouchedPixelsAndClipsToBounds() throws {
        let map = try makeMap(["RG", "B."])
        let top = map.average(CGRect(x: -3, y: 0.1, width: 4.2, height: 0.4))
        XCTAssertEqual(top.redComponent, 0.5, accuracy: 0.0001)
        XCTAssertEqual(top.greenComponent, 0.5, accuracy: 0.0001)
        XCTAssertEqual(top.blueComponent, 0, accuracy: 0.0001)
        let bottom = map.average(CGRect(x: 2, y: 2, width: -2, height: -1))
        XCTAssertEqual(bottom.blueComponent, 1, accuracy: 0.0001)
        XCTAssertEqual(bottom.redComponent, 0.5, accuracy: 0.0001)
        XCTAssertEqual(map.average(.zero).alphaComponent, 0)
        XCTAssertEqual(map.average(CGRect(x: 3, y: 3, width: 2, height: 2)).alphaComponent, 0)
    }

    func testPremultipliedAlphaAndTransparentBackground() throws {
        let map = try makeMap(["_r"])
        let red = map.color(at: CGPoint(x: 1, y: 0))
        XCTAssertEqual(red.redComponent, 1, accuracy: 0.0001)
        XCTAssertEqual(red.alphaComponent, 128.0 / 255, accuracy: 0.0001)
        let average = map.average(CGRect(x: 0, y: 0, width: 2, height: 1))
        XCTAssertEqual(average.redComponent, 1, accuracy: 0.0001)
        XCTAssertEqual(average.greenComponent, 0, accuracy: 0.0001)
        XCTAssertEqual(average.alphaComponent, 64.0 / 255, accuracy: 0.0001)
        XCTAssertEqual(PixelMap.format(map.color(at: .zero, darkest: true), as: "HEX"), "#FF000080")
    }

    func testWCAGAndSignedAPCA() throws {
        let map = try makeMap([".#.", "#.#", ".g.", "...", "._."])
        func contrast(_ y: Int, apca: Bool) -> String {
            map.contrast(CGRect(x: 0, y: y, width: 3, height: 1), apca: apca)
        }
        XCTAssertEqual(contrast(0, apca: false), "21.00:1")
        XCTAssertEqual(contrast(1, apca: false), "21.00:1")
        XCTAssertEqual(contrast(2, apca: false), "4.48:1")
        XCTAssertEqual(contrast(3, apca: false), "1.00:1")
        XCTAssertEqual(contrast(4, apca: false), "1.00:1")
        XCTAssertEqual(contrast(0, apca: true), "Lc 106")
        XCTAssertEqual(contrast(1, apca: true), "Lc -108")
        XCTAssertEqual(contrast(2, apca: true), "Lc 71")
        XCTAssertEqual(contrast(3, apca: true), "Lc 0")
        XCTAssertEqual(map.contrast(.zero, apca: false), "—")
    }

    func testRulerMeasuresOnlyContiguousRunAndStopsAtEdges() throws {
        let map = try makeMap(["..#..", ".###.", "..#..", "....#", "..#.."])
        let center = CGPoint(x: 2.5, y: 1.5)
        XCTAssertEqual(map.span(at: center, vertical: false), CGRect(x: 1, y: 1, width: 3, height: 1))
        XCTAssertEqual(map.span(at: center, vertical: true), CGRect(x: 2, y: 0, width: 1, height: 3))
        XCTAssertEqual(map.span(at: .zero, vertical: false), CGRect(x: 0, y: 0, width: 2, height: 1))
        let ramp = try makeMap(["#12"])
        XCTAssertEqual(ramp.span(at: .zero, vertical: false).width, 2)
        XCTAssertEqual(ramp.select(at: .zero).width, 2)
    }

    func testSpanUsesInclusiveToleranceRelativeToTheSeedOnBothAxes() throws {
        let map = try makeMap(["..2..", "..1..", "21#12", "..1..", "..2.."])
        let seed = CGPoint(x: 2, y: 2)
        // The two rings differ from the seed by 5 and 10 per channel.
        XCTAssertEqual(map.span(at: seed, vertical: false, tolerance: 0), CGRect(x: 2, y: 2, width: 1, height: 1))
        XCTAssertEqual(map.span(at: seed, vertical: false, tolerance: 5), CGRect(x: 1, y: 2, width: 3, height: 1))
        XCTAssertEqual(map.span(at: seed, vertical: true, tolerance: 9), CGRect(x: 2, y: 1, width: 1, height: 3))
        XCTAssertEqual(map.span(at: seed, vertical: true, tolerance: 10), CGRect(x: 2, y: 0, width: 1, height: 5))
    }

    func testSelectionFollowsConnectedShapeButExcludesDiagonalIsland() throws {
        let map = try makeMap([
            ".#...#..",
            ".#.###..",
            ".###....",
            "....##..",
        ])
        let object = CGRect(x: 1, y: 0, width: 5, height: 3)
        XCTAssertEqual(map.select(at: CGPoint(x: 1, y: 0)), object)
        XCTAssertEqual(map.select(at: CGPoint(x: 5, y: 0)), object)
        XCTAssertEqual(map.select(at: CGPoint(x: 5, y: 3)), CGRect(x: 4, y: 3, width: 2, height: 1))
    }

    func testSelectionCrossesBitsetWordsAndHandlesHoles() throws {
        let edge = String(repeating: "#", count: 131)
        let middle = "#" + String(repeating: ".", count: 129) + "#"
        let map = try makeMap([edge, middle, edge])
        XCTAssertEqual(map.select(at: .zero), CGRect(x: 0, y: 0, width: 131, height: 3))
        XCTAssertEqual(map.select(at: CGPoint(x: 64, y: 1)), CGRect(x: 1, y: 1, width: 129, height: 1))
    }

    func testSinglePixelAndInvalidBounds() throws {
        let map = try makeMap(["G"])
        let image = CGRect(x: 0, y: 0, width: 1, height: 1)
        XCTAssertEqual(map.select(at: .zero), image)
        XCTAssertEqual(map.span(at: .zero, vertical: true), image)
        XCTAssertEqual(map.adjust(image), image)
        XCTAssertEqual(PixelMap.format(map.color(at: .zero, darkest: true), as: "HEX"), "#00FF00")
        let invalid = CGRect(x: CGFloat.nan, y: 0, width: 1, height: 1)
        XCTAssertEqual(map.adjust(invalid), .zero)
        XCTAssertEqual(map.average(invalid).alphaComponent, 0)
        XCTAssertEqual(map.contrast(.null, apca: true), "—")
    }

    func testTrimPreservesAllForegroundAndHandlesUniformOrEmptyAreas() throws {
        let map = try makeMap([".......", "..#....", "..##...", ".....#.", "......."])
        XCTAssertEqual(
            map.adjust(CGRect(x: -1, y: -2, width: 10, height: 10)),
            CGRect(x: 2, y: 1, width: 4, height: 3))
        XCTAssertEqual(
            map.adjust(CGRect(x: 1, y: 0, width: 4, height: 5)),
            CGRect(x: 2, y: 1, width: 2, height: 2))
        let uniform = CGRect(x: 0, y: 0, width: 2, height: 5)
        XCTAssertEqual(map.adjust(uniform), uniform)
        XCTAssertEqual(map.adjust(.zero), .zero)
        let transparent = try makeMap(["____", "RR__", "____"])
        XCTAssertEqual(
            transparent.adjust(CGRect(x: 0, y: 0, width: 4, height: 3)),
            CGRect(x: 0, y: 1, width: 2, height: 1))
        let split = try makeMap(["RRR", "BBB"])
        let full = CGRect(x: 0, y: 0, width: 3, height: 2)
        XCTAssertEqual(split.adjust(full), full)
    }

    func testClipboardFormats() {
        let red = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        XCTAssertEqual(PixelMap.format(red, as: "HEX"), "#FF0000")
        XCTAssertEqual(PixelMap.format(red, as: "RGB"), "rgb(255, 0, 0)")
        XCTAssertEqual(PixelMap.format(red, as: "HSL"), "hsl(0, 100%, 50%)")
        XCTAssertEqual(PixelMap.format(red, as: "OKLCH"), "oklch(62.8% 0.258 29.2)")
        XCTAssertEqual(
            PixelMap.format(red, as: "Swift"),
            "NSColor(srgbRed: 1.000, green: 0.000, blue: 0.000, alpha: 1.000)")
        XCTAssertEqual(PixelMap.format(red, as: "CSS"), "color: #FF0000;")
        let purple = NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 0.5)
        XCTAssertEqual(PixelMap.format(purple, as: "hex"), "#FF00FF80")
        XCTAssertEqual(PixelMap.format(purple, as: "rgb"), "rgba(255, 0, 255, 0.500)")
        XCTAssertEqual(PixelMap.format(purple, as: "hsl"), "hsla(300, 100%, 50%, 0.500)")
        XCTAssertEqual(PixelMap.format(.white, as: "OKLCH"), "oklch(100.0% 0.000 0.0)")
        XCTAssertEqual(PixelMap.format(.black, as: "HSL"), "hsl(0, 0%, 0%)")
    }
}
