import Foundation
import XCTest

@testable import Shottx

final class DeepLinkTests: XCTestCase {
    private func assertRejected(_ strings: [String], file: StaticString = #filePath, line: UInt = #line) throws {
        for string in strings {
            let url = try XCTUnwrap(URL(string: string), string, file: file, line: line)
            XCTAssertNil(DeepLink.parse(url), string, file: file, line: line)
        }
    }

    func testEveryCaptureAcceptsOptionalFollowUps() throws {
        let captures: [(String, String, Int?)] = [
            ("fullscreen", "full", nil), ("area", "area", nil), ("window", "window", nil),
            ("active", "active", nil), ("repeat", "repeat", nil), ("delayed", "delay", 3),
            ("delayed=10", "delay", 10), ("scrolling", "scroll", nil),
            ("scrolling/reverse", "up", nil), ("scrolling/manual", "manual", nil),
            ("append", "append", nil),
        ]
        for (path, action, delay) in captures {
            let base = "shottx://grab/" + path
            let plainURL = try XCTUnwrap(URL(string: base))
            let plain = try XCTUnwrap(DeepLink.parse(plainURL), base)
            XCTAssertEqual(plain.action, action, base)
            XCTAssertEqual(plain.delay, delay, base)
            XCTAssertNil(plain.then, base)

            let url = try XCTUnwrap(URL(string: base + "?then=save,pin"))
            let result = try XCTUnwrap(DeepLink.parse(url), base)
            XCTAssertEqual(result.action, action, base)
            XCTAssertEqual(result.delay, delay, base)
            XCTAssertEqual(result.then, ["save", "pin"], base)
        }
    }

    func testCommandsOutsideGrabNeverAcceptFollowUps() throws {
        for (route, action) in [
            ("show", "show"), ("ocr", "ocr"), ("load/clipboard", "clipboard"),
            ("load/file", "file"), ("library", "library"), ("settings", "settings"),
        ] {
            let base = "shottx://" + route
            let url = try XCTUnwrap(URL(string: base))
            let result = try XCTUnwrap(DeepLink.parse(url), base)
            XCTAssertEqual(result.action, action, base)
            XCTAssertNil(result.delay, base)
            XCTAssertNil(result.then, base)
            try assertRejected([base + "?then=copy", base + "?"])
        }
    }

    func testOrderedFollowUpsAndEncodedCommas() throws {
        let url = try XCTUnwrap(URL(string: "SHOTTX://GRAB/area?then=pin%2Csave,copy,edit,thumbnail"))
        XCTAssertEqual(DeepLink.parse(url)?.then, ["pin", "save", "copy", "edit", "thumbnail"])
        let single = try XCTUnwrap(URL(string: "shottx://grab/area?then=thumbnail"))
        XCTAssertEqual(DeepLink.parse(single)?.then, ["thumbnail"])
    }

    func testDelayBoundsAndMalformedValues() throws {
        let base = "shottx://grab/delayed="
        for seconds in [1, 60] {
            let url = try XCTUnwrap(URL(string: base + String(seconds)))
            XCTAssertEqual(DeepLink.parse(url)?.delay, seconds)
        }
        try assertRejected(
            [
                "", "0", "-1", "+5", "61", "2.5", "1e1", "10/area", "%31", "3%00",
                "999999999999999999999999999",
            ].map { base + $0 })
    }

    func testInvalidQueryRejectsWholeCommand() throws {
        let queries = [
            "", "then", "then=", "then=,save", "then=save,", "then=copy,,edit",
            "then=copy,copy", "then=copy,upload", "then=SAVE", "then=copy,%20save",
            "then=save&then=copy", "then=pin&", "then=save&path=/tmp/a", "delay=2",
            "then=copy%26then%3Dedit", "then=copy%252Csave", "then=copy%00", "then=edit#",
        ]
        try assertRejected(queries.map { "shottx://grab/area?" + $0 })
    }

    func testRejectsUnknownRoutesAndFileArguments() throws {
        try assertRejected([
            "https://grab/area", "shottr://grab/area", "file:///tmp/example.png",
            "shottx://", "shottx:grab/area", "shottx:///grab/area", "shottx://grab",
            "shottx://grab/unknown", "shottx://grab/area/extra", "shottx://settings/extra",
            "shottx://uploads", "shottx://quit", "shottx://load/file/tmp/example.png",
            "shottx://load/file?url=file:///tmp/example.png", "shottx://load/file#example.png",
        ])
    }

    func testRejectsAmbiguousAuthoritiesPathsAndRelativeURLs() throws {
        try assertRejected([
            "shottx://user:pass@grab/area", "shottx://@grab/area", "shottx://grab:80/area",
            "shottx://grab:/area", "shottx://grab:9999999999999999999999999/area",
            "shottx://%67rab/area", "shottx://grab//area", "shottx://grab/../area",
            "shottx://grab/scrolling%2Freverse", "shottx://grab/area#fragment",
            "shottx://grab/delayed=" + String(repeating: "0", count: 256) + "1",
        ])
        let base = try XCTUnwrap(URL(string: "shottx://grab/"))
        let relative = try XCTUnwrap(URL(string: "area", relativeTo: base))
        XCTAssertNil(DeepLink.parse(relative))
    }
}
