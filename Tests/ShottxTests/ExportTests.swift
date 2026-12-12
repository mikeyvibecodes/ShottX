import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import Shottx

final class FilenameEditingTests: XCTestCase {
    func testPreviewRespondsToEditsFormatAndClockRollover() throws {
        let date = try XCTUnwrap(
            Calendar(identifier: .gregorian).date(
                from: DateComponents(year: 2024, month: 2, day: 29, hour: 23, minute: 59, second: 59)))
        let now = Export.FilenameFields(app: "Finder", date: date)
        XCTAssertEqual(now.example("", format: .auto), "Screenshot.png")
        XCTAssertEqual(now.example("SCR-%Y%m%d", format: .auto), "SCR-20240229.png")
        let template = "SCR-%Y%m%d-{time}.JPEG"
        XCTAssertEqual(now.example(template, format: .png), "SCR-20240229-23.59.59.png")
        XCTAssertEqual(now.example(template, format: .jpeg), "SCR-20240229-23.59.59.jpg")
        let midnight = Export.FilenameFields(app: "Finder", date: date.addingTimeInterval(1))
        XCTAssertEqual(midnight.example(template, format: .jpeg), "SCR-20240301-00.00.00.jpg")
    }

    func testHighlightedRangesMatchExpansionWithMixedSyntax() throws {
        let date = try XCTUnwrap(
            Calendar(identifier: .gregorian).date(from: DateComponents(year: 2024, month: 2, day: 29)))
        let app = "Finder %Y"
        let fields = Export.FilenameFields(app: app, date: date)
        let template = "👩🏽‍💻e\u{301}-%Y%m%d-{app}-%%Y-%%%V%Q-{week}{quarter}{timecode}-%?{other}%"
        let ranges = fields.tokenRanges(in: template)
        XCTAssertEqual(
            ranges.map { (template as NSString).substring(with: $0) },
            ["%Y", "%m", "%d", "{app}", "%%", "%%", "%V", "%Q", "{week}", "{quarter}", "{timecode}"])
        let example = fields.example(template, format: .png)
        XCTAssertEqual(example, "👩🏽‍💻é-20240229-Finder %Y-%Y-%091-091aaaa-%?{other}%.png")
        XCTAssertEqual(example, Export.filename(template, app: app, date: date) + ".png")
        for field in fields.tokens {
            XCTAssertEqual(fields.tokenRanges(in: field.token), [NSRange(0..<field.token.utf16.count)])
        }
    }

    func testInsertAtCaretReplaceSelectionAndAppendWithoutFocus() {
        let template = "📷-{date}-尾"
        let date = (template as NSString).range(of: "{date}")
        func inserting(_ selection: NSRange?) -> String {
            let range = FilenameField.replacementRange(in: template, selection: selection)
            return (template as NSString).replacingCharacters(in: range, with: "%t")
        }
        XCTAssertEqual(inserting(NSRange(location: 0, length: 0)), "%t📷-{date}-尾")
        XCTAssertEqual(inserting(NSRange(location: NSMaxRange(date), length: 0)), "📷-{date}%t-尾")
        XCTAssertEqual(inserting(date), "📷-%t-尾")
        XCTAssertEqual(inserting(nil), "📷-{date}-尾%t")
        XCTAssertEqual(inserting(NSRange(location: NSNotFound, length: 0)), "📷-{date}-尾%t")
        XCTAssertEqual(inserting(NSRange(location: 1, length: Int.max)), "📷-{date}-尾%t")
    }

    func testInsertionNeverSplitsAComposedCharacter() {
        for character in ["e\u{301}", "👩🏽‍💻", "🇮🇳"] {
            let template = "x\(character)y"
            let range = NSRange(location: 1, length: character.utf16.count)
            for offset in 2..<NSMaxRange(range) {
                let caret = NSRange(location: offset, length: 0)
                XCTAssertEqual(
                    FilenameField.replacementRange(in: template, selection: caret),
                    NSRange(location: NSMaxRange(range), length: 0))
                let partial = NSRange(location: offset, length: 1)
                XCTAssertEqual(FilenameField.replacementRange(in: template, selection: partial), range)
            }
        }
    }

    func testUnconfiguredSaveFolderIsDistinctFromAnExplicitChoice() {
        XCTAssertNil(Export.configuredFolder(""))
        XCTAssertNil(Export.configuredFolder("relative/path"))
        XCTAssertEqual(Export.configuredFolder("/Example/📷")?.path, "/Example/📷")
    }

    func testSliderAndEncoderShareTheSameQualityRange() {
        XCTAssertEqual(Export.clampedQuality(0), 0.01)
        XCTAssertEqual(Export.clampedQuality(0.875), 0.875)
        XCTAssertEqual(Export.clampedQuality(1.1), 1)
        XCTAssertEqual(Export.clampedQuality(.nan), Export.defaultQuality)
    }
}

final class ExportTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let suite = "Shottx.ExportTests." + UUID().uuidString
    private lazy var defaults = UserDefaults(suiteName: suite)!
    private var settings: Export.Settings { Export.Settings(defaults: defaults) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defaults.set(root.path, forKey: Export.Key.folder)
        defaults.set("{app}", forKey: Export.Key.template)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: root)
    }

    private func image(
        _ width: Int = 256, _ height: Int = 128, varied: Bool = false,
        transparent: Bool = false, blue: Bool = false
    ) throws -> CGImage {
        let context = try XCTUnwrap(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        if varied {
            let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: SIMD4<UInt8>.self)
            for index in 0..<(width * height) {
                let value = UInt32(truncatingIfNeeded: index) &* 2_654_435_761
                pixels[index] = SIMD4(
                    UInt8(truncatingIfNeeded: value >> 24),
                    UInt8(truncatingIfNeeded: value >> 16),
                    UInt8(truncatingIfNeeded: value >> 8), 255)
            }
        } else {
            context.setFillColor(red: blue ? 0 : 1, green: 0, blue: blue ? 1 : 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        if transparent { context.clear(CGRect(x: 0, y: 0, width: 1, height: 1)) }
        return try XCTUnwrap(context.makeImage())
    }

    private func source(_ url: URL, _ type: UTType) throws -> CGImageSource {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, type.identifier)
        return source
    }

    private func pixel(_ image: CGImage, x: Int = 0, y: Int = 0) throws -> SIMD4<UInt8> {
        let context = try XCTUnwrap(
            CGContext(
                data: nil, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: -x, y: -y, width: image.width, height: image.height))
        return try XCTUnwrap(context.data).load(as: SIMD4<UInt8>.self)
    }

    func testPNGPreservesAlphaAndPixels() throws {
        let data = try Export.png(image(12, 9, transparent: true))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.png.identifier)
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(decoded.width, 12)
        XCTAssertEqual(decoded.height, 9)
        XCTAssertEqual(try pixel(decoded).w, 0)
        XCTAssertEqual(try pixel(decoded, x: 1), SIMD4(255, 0, 0, 255))
    }

    func testAutoChoosesByContentAndProtectsEvenOneTransparentPixel() async throws {
        let art = try await settings.save(image(), scale: 2, app: "Editor")
        let photo = try await settings.save(image(varied: true), scale: 1, app: "Photos")
        let transparent = try await settings.save(image(varied: true, transparent: true), scale: 1, app: "Window")
        XCTAssertEqual(art.lastPathComponent, "Editor.png")
        XCTAssertEqual(photo.lastPathComponent, "Photos.jpg")
        XCTAssertEqual(transparent.lastPathComponent, "Window.png")
        let full = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source(art, .png), 0, nil))
        XCTAssertEqual(full.width, 256)
        _ = try source(photo, .jpeg)
        let window = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source(transparent, .png), 0, nil))
        XCTAssertEqual(try pixel(window).w, 0)
    }

    func testExplicitFormatsAndJPEGQuality() async throws {
        let input = try image(varied: true)
        defaults.set("png", forKey: Export.Key.format)
        let png = try await settings.save(input, scale: 1, app: "PNG")
        _ = try source(png, .png)
        defaults.set("jpeg", forKey: Export.Key.format)
        defaults.set(0.1, forKey: Export.Key.quality)
        let low = settings
        defaults.set(0.98, forKey: Export.Key.quality)
        let lowURL = try await low.save(input, scale: 1, app: "Low")
        let highURL = try await settings.save(input, scale: 1, app: "High")
        let solid = try await settings.save(image(), scale: 1, app: "Flat")
        _ = try source(solid, .jpeg)
        XCTAssertLessThan(try Data(contentsOf: lowURL).count, try Data(contentsOf: highURL).count)
    }

    func testDownscaleRoundsAndNeverEnlarges() async throws {
        defaults.set(true, forKey: Export.Key.downscale)
        let input = try image(101, 1)
        for (scale, expected) in [(CGFloat(2), 51), (1, 101), (0.5, 101), (0, 101), (.nan, 101)] {
            let saved = try await settings.save(input, scale: scale, app: "Test")
            let output = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source(saved, .png), 0, nil))
            XCTAssertEqual(output.width, expected)
            XCTAssertEqual(output.height, 1)
        }
    }

    func testTemplateUsesLocalTimeAndAValidSingleFilename() throws {
        let calendar = Calendar(identifier: .gregorian)
        let date = try XCTUnwrap(
            calendar.date(
                from: DateComponents(
                    year: 2026, month: 8, day: 9,
                    hour: 14, minute: 2, second: 3)))
        XCTAssertEqual(
            Export.filename("{app} {date} {time}.JPEG", app: "Preview", date: date),
            "Preview 2026-08-09 14.02.03")
        XCTAssertEqual(Export.filename(" ... ", app: ""), "Screenshot")
        let stem = Export.filename("../{app}", app: "a:b/../x\n" + String(repeating: "é👩🏽‍💻", count: 100))
        XCTAssertFalse(stem.hasPrefix("."))
        XCTAssertNil(stem.rangeOfCharacter(from: CharacterSet(charactersIn: "/:\n")))
        XCTAssertLessThanOrEqual(stem.decomposedStringWithCanonicalMapping.utf8.count, 220)
    }

    func testFilenameFieldsUseLocalCalendarAndClock() throws {
        let date = try XCTUnwrap(
            Calendar(identifier: .gregorian).date(
                from: DateComponents(year: 2024, month: 2, day: 29, hour: 14, minute: 2, second: 3)))
        XCTAssertEqual(
            Export.filename("%Y %y %m %B %b %d %j %A %a W%W Q%q %H.%M.%S %I %p", app: "", date: date),
            "2024 24 02 February Feb 29 060 Thursday Thu W09 Q1 14.02.03 02 PM")
        XCTAssertEqual(
            Export.filename("{app} {date} {time} %Y%m%d", app: "", date: date),
            "Shottx 2024-02-29 14.02.03 20240229")
    }

    func testFilenameWeekAndQuarterBoundaries() throws {
        let calendar = Calendar(identifier: .gregorian)
        for (month, day, expected) in [
            (1, 1, "53-1"), (1, 4, "01-1"), (4, 1, "13-2"), (7, 1, "26-3"), (10, 1, "39-4"),
        ] {
            let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2021, month: month, day: day)))
            for template in ["%W-%q", "%V-%Q", "{week}-{quarter}"] {
                XCTAssertEqual(Export.filename(template, app: "", date: date), expected)
            }
        }
    }

    func testFilenameTimecodeSortsWithinTheDayAndRestartsAtMidnight() throws {
        let calendar = Calendar(identifier: .gregorian)
        let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 9)))
        let times = [0.0, 0.25, 1, 60, 43_200, 86_399.9].map { start.addingTimeInterval($0) }
        let codes = times.map { Export.filename("%t", app: "", date: $0) }
        XCTAssertEqual(codes.first, "aaaa")
        XCTAssertEqual(codes, codes.sorted())
        XCTAssertEqual(Set(codes).count, times.count)
        for code in codes {
            XCTAssertEqual(code.utf8.count, 4)
            XCTAssertTrue(code.utf8.allSatisfy { (97...122).contains($0) })
        }
        XCTAssertEqual(Export.filename("%H %I %p", app: "", date: times[4]), "12 12 PM")
        let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: start))
        XCTAssertEqual(Export.filename("%H %I %p {timecode}", app: "", date: tomorrow), "00 12 AM aaaa")
    }

    func testFilenamePickerAndExampleUseTheSameValuesAsExport() throws {
        let date = try XCTUnwrap(
            Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 11, day: 9)))
        let picker = Export.FilenameFields(app: "Finder", date: date)
        for field in picker.tokens {
            XCTAssertEqual(Export.filename(field.token, app: "Finder", date: date), field.value, field.token)
        }
        let template = "SCR-%Y%m%d-%t.JPEG"
        XCTAssertEqual(picker.example(template, format: .jpeg), "SCR-20261109-aaaa.jpg")
        XCTAssertEqual(picker.example(template, format: .png), "SCR-20261109-aaaa.png")
        XCTAssertEqual(picker.example("{app} %S", format: .auto), "Finder 00.png")
        let later = Export.FilenameFields(app: "Finder", date: date.addingTimeInterval(1))
        XCTAssertEqual(later.example("{app} %S", format: .auto), "Finder 01.png")
    }

    func testFilenameEscapesUnknownFieldsAndLiteralAppText() {
        XCTAssertEqual(Export.filename("", app: ""), "Screenshot")
        XCTAssertEqual(Export.filename("  . .  ", app: ""), "Screenshot")
        XCTAssertEqual(Export.filename("%%Y %% %? {unknown} {app %", app: "Finder"), "%Y % %? {unknown} {app %")
        XCTAssertEqual(Export.filename("{app}", app: "👩🏽‍💻 %Y {date} {app} %%"), "👩🏽‍💻 %Y {date} {app} %%")
        XCTAssertEqual(Export.filename("..\\{app}/a:b\u{0}c\u{2028}d", app: "../圖"), "-..-圖-a-b-c-d")
    }

    func testLongFilenameExpansionPreservesWholeCharactersAndCollisionSuffix() async throws {
        let unit = "e\u{301}👩🏽‍💻"
        let app = String(repeating: unit, count: 1_000)
        let template = String(repeating: "{app}", count: 10_000)
        let stem = Export.filename(template, app: app)
        XCTAssertEqual(stem, String(repeating: unit, count: 12) + "é")
        XCTAssertLessThanOrEqual(stem.decomposedStringWithCanonicalMapping.utf8.count, 220)
        XCTAssertEqual(Export.filename("e" + String(repeating: "\u{301}", count: 500), app: ""), "Screenshot")

        defaults.set(template, forKey: Export.Key.template)
        let marker = Data("existing".utf8)
        let original = root.appendingPathComponent(stem + ".png")
        try marker.write(to: original)
        let saved = try await settings.save(image(8, 8), scale: 1, app: app)
        XCTAssertEqual(saved.lastPathComponent, stem + " 2.png")
        XCTAssertEqual(try Data(contentsOf: original), marker)
        _ = try source(saved, .png)
    }

    func testConcurrentSavesPreserveExistingFileAndEachOther() async throws {
        let previous = root.appendingPathComponent("Capture.png")
        let marker = Data("keep".utf8)
        try marker.write(to: previous)
        let input = try image(8, 8)
        let snapshot = settings
        let urls = try await withThrowingTaskGroup(of: URL.self) { group in
            for _ in 0..<12 {
                group.addTask { try await snapshot.save(input, scale: 1, app: "Capture") }
            }
            var urls: [URL] = []
            for try await url in group { urls.append(url) }
            return urls
        }
        XCTAssertEqual(try Data(contentsOf: previous), marker)
        XCTAssertEqual(Set(urls.map(\.lastPathComponent)), Set((2...13).map { "Capture \($0).png" }))
        for url in urls { _ = try source(url, .png) }
    }

    func testCreatesNestedFolderAndRestrictsNameToIt() async throws {
        let nested = root.appendingPathComponent("one/two", isDirectory: true)
        defaults.set(nested.path, forKey: Export.Key.folder)
        let url = try await settings.save(image(), scale: 1, app: "/../../../name:part")
        XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL, nested.standardizedFileURL)
        _ = try source(url, .png)
    }

    func testSavePanelExtensionDeterminesEncoding() async throws {
        let jpeg = root.appendingPathComponent("Selected.JPEG")
        try await Export.writeSelection(image(), to: jpeg, quality: 0.8)
        _ = try source(jpeg, .jpeg)
        let png = root.appendingPathComponent("Selected.png")
        try await Export.writeSelection(image(varied: true), to: png, quality: 0.8)
        _ = try source(png, .png)
    }

    func testUnsupportedExtensionLeavesExistingFileUntouched() async throws {
        let file = root.appendingPathComponent("Notes.txt")
        let original = Data("keep this".utf8)
        try original.write(to: file)
        let input = try image()
        do {
            try await Export.writeSelection(input, to: file, quality: 0.8)
            XCTFail("Expected an unsupported file type error")
        } catch {
            XCTAssertEqual(try Data(contentsOf: file), original)
        }
    }

    func testSavePanelNeedsConfirmationToReplaceExistingFile() async throws {
        let url = root.appendingPathComponent("Selected.png")
        let initial = Data("existing file".utf8)
        try initial.write(to: url)
        let input = try image()
        do {
            try await Export.writeSelection(input, to: url, quality: 0.9)
            XCTFail("Unexpected overwrite")
        } catch {
            XCTAssertEqual((error as NSError).code, NSFileWriteFileExistsError)
            XCTAssertEqual(try Data(contentsOf: url), initial)
        }
        try await Export.writeSelection(input, to: url, quality: 0.9, replacing: true)
        _ = try source(url, .png)
    }

    func testNewSelectionCannotReplaceAFileThatAppearsLater() async throws {
        let url = root.appendingPathComponent("Selected.png")
        let selection = try Export.Selection(validating: url)
        let other = Data("another save".utf8)
        try other.write(to: url)
        let input = try image()
        do {
            try await Export.writeSelection(input, to: selection, quality: 0.9)
            XCTFail("A new filename must stay exclusive")
        } catch {
            XCTAssertEqual((error as NSError).code, NSFileWriteFileExistsError)
        }
        XCTAssertEqual(try Data(contentsOf: url), other)
    }

    func testReplacementRejectsInPlaceEditsAndRemoval() async throws {
        let url = root.appendingPathComponent("Existing.jpg")
        let input = try image()
        try Data("before".utf8).write(to: url)
        let previousDate = Date(timeIntervalSince1970: 100)
        try FileManager.default.setAttributes([.modificationDate: previousDate], ofItemAtPath: url.path)
        let selection = try Export.Selection(validating: url)
        let edited = Data("edited".utf8)
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: edited)
        try handle.close()
        do {
            try await Export.writeSelection(input, to: selection, quality: 0.9)
            XCTFail("An edit with the same inode and length must invalidate approval")
        } catch {
            XCTAssertEqual(try Data(contentsOf: url), edited)
        }

        let next = try Export.Selection(validating: url)
        try FileManager.default.removeItem(at: url)
        do {
            try await Export.writeSelection(input, to: next, quality: 0.9)
            XCTFail("A removed target must not be recreated")
        } catch {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        }
    }

    func testReplacementRefusesSymbolicLinksAtValidationAndCommit() async throws {
        let url = root.appendingPathComponent("Selected.png")
        let other = root.appendingPathComponent("Other.png")
        let marker = Data("untouched".utf8)
        try marker.write(to: url)
        let selection = try Export.Selection(validating: url)
        try FileManager.default.moveItem(at: url, to: other)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: other)
        XCTAssertThrowsError(try Export.Selection(validating: url))
        let input = try image()
        do {
            try await Export.writeSelection(input, to: selection, quality: 0.9)
            XCTFail("A symbolic link must not be replaced or followed")
        } catch {
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: url.path), other.path)
            XCTAssertEqual(try Data(contentsOf: other), marker)
        }
    }

    func testOnlyOneConcurrentReplacementCanUseAnApproval() async throws {
        let url = root.appendingPathComponent("Same.png")
        try Data("initial".utf8).write(to: url)
        let selection = try Export.Selection(validating: url)
        let input = try image(8, 8)
        let successes = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    do {
                        try await Export.writeSelection(input, to: selection, quality: 0.9)
                        return true
                    } catch { return false }
                }
            }
            var count = 0
            for await success in group where success { count += 1 }
            return count
        }
        XCTAssertEqual(successes, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [url.lastPathComponent])
        _ = try source(url, .png)
    }

    func testGIFSelectionRejectsAChangedFileThenAcceptsFreshApproval() async throws {
        let url = root.appendingPathComponent("Comparison.GIF")
        let before = try image(16, 16)
        let after = try image(16, 16, blue: true)
        try Data("old".utf8).write(to: url)
        let selection = try Export.Selection(validating: url)
        let replacement = Data("new".utf8)
        try replacement.write(to: url, options: .atomic)
        do {
            try await Export.writeGIF(before: before, after: after, to: selection)
            XCTFail("Approval must not transfer to a different file at the same path")
        } catch {
            XCTAssertEqual(try Data(contentsOf: url), replacement)
        }

        let approved = try Export.Selection(validating: url)
        try await Export.writeGIF(before: before, after: after, to: approved)
        XCTAssertEqual(CGImageSourceGetCount(try source(url, .gif)), 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [url.lastPathComponent])
    }

    func testGIFSelectionKeepsApprovedFileOnInvalidExtensionOrCanvas() async throws {
        let original = Data("keep".utf8)
        let wide = try image(10_000, 1)
        let tall = try image(1, 10_000)
        let small = try image(16, 16)
        for (name, before, after) in [("Comparison.png", small, small), ("Oversized.gif", wide, tall)] {
            let url = root.appendingPathComponent(name)
            try original.write(to: url)
            let selection = try Export.Selection(validating: url)
            do {
                try await Export.writeGIF(before: before, after: after, to: selection)
                XCTFail("An invalid GIF export must fail")
            } catch {
                XCTAssertEqual(try Data(contentsOf: url), original)
            }
        }
    }

    func testGIFRejectsOversizedCombinedCanvasBeforeAllocatingFrames() throws {
        let url = root.appendingPathComponent("Large.gif")
        let wide = try image(10_000, 1)
        let tall = try image(1, 10_000)
        XCTAssertThrowsError(try Export.gif(before: wide, after: tall, to: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testLoopingGIFPreservesOrderAndDoesNotReplaceFiles() throws {
        let url = root.appendingPathComponent("Comparison.gif")
        let before = try image(40, 32)
        let after = try image(32, 40, blue: true)
        try Export.gif(before: before, after: after, to: url)
        let gif = try source(url, .gif)
        XCTAssertEqual(CGImageSourceGetCount(gif), 2)
        let properties = try XCTUnwrap(CGImageSourceCopyProperties(gif, nil) as? [CFString: Any])
        let info = try XCTUnwrap(properties[kCGImagePropertyGIFDictionary] as? [CFString: Any])
        XCTAssertEqual(info[kCGImagePropertyGIFLoopCount] as? Int, 0)
        for index in 0...1 {
            let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(gif, index, nil))
            XCTAssertEqual(frame.width, 40)
            XCTAssertEqual(frame.height, 40)
            let color = try pixel(frame, x: 20, y: 20)
            XCTAssertGreaterThan(index == 0 ? color.x : color.z, 240)
            let metadata = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(gif, index, nil) as? [CFString: Any])
            let frameInfo = try XCTUnwrap(metadata[kCGImagePropertyGIFDictionary] as? [CFString: Any])
            XCTAssertEqual(frameInfo[kCGImagePropertyGIFDelayTime] as? Double, 1.0)
        }
        let original = try Data(contentsOf: url)
        XCTAssertThrowsError(try Export.gif(before: after, after: before, to: url))
        XCTAssertEqual(try Data(contentsOf: url), original)
    }
}
