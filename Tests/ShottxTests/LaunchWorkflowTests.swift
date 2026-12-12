import AppKit
import ImageIO
import XCTest

@testable import Shottx

final class LaunchWorkflowTests: XCTestCase {
    private let frame = CGRect(x: 0, y: 0, width: 320, height: 224)
    private let kept = CGRect(x: 64, y: 48, width: 192, height: 128)

    // Green is safe to share. Red belongs outside the crop or underneath an erase.
    private func proof(secret: CGRect? = nil) throws -> Document {
        let image = try XCTUnwrap(
            Raster.render(size: frame.size) { context in
                context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
                context.fill(frame)
                context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
                context.fill(kept)
                if let secret {
                    context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
                    context.fill(secret)
                }
            })
        return Document(image, scale: 2, source: "Proof")
    }

    private func png(_ doc: Document, in area: CGRect? = nil) throws -> CGImage {
        let data = try Export.png(XCTUnwrap(doc.rendered(area)))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private func thumbnail(_ doc: Document) throws -> CGImage {
        let icon = try XCTUnwrap(doc.menuThumbnail())
        return try XCTUnwrap(icon.cgImage(forProposedRect: nil, context: nil, hints: nil))
    }

    private func count(_ image: CGImage, matching predicate: (NSColor) -> Bool) -> Int {
        let map = PixelMap(image)
        var total = 0
        for y in 0..<image.height {
            for x in 0..<image.width where predicate(map.color(at: CGPoint(x: x, y: y))) {
                total += 1
            }
        }
        return total
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder
    }

    func testMagnifyingNextToASolidOpaqueCoverKeepsTheSecretOutOfThePNG() throws {
        let secret = CGRect(x: 168, y: 106, width: 8, height: 12)
        let doc = try proof(secret: secret)
        doc.crop(to: kept)
        func redPixels() throws -> Int {
            count(try png(doc)) { $0.redComponent > 0.95 && $0.greenComponent < 0.05 }
        }
        XCTAssertEqual(try redPixels(), 96)
        let cover = secret.insetBy(dx: -3, dy: -3)
        _ = doc.insert(Mark(tool: .rect, a: cover.origin, b: cover.endPoint, color: 0, opacity: 1, style: 2))
        XCTAssertEqual(try redPixels(), 0)

        // The 3× lens is centered on safe green pixels just left of the covered detail.
        let lens = CGRect(x: 104, y: 56, width: 112, height: 112)
        let covered = doc.page
        _ = doc.insert(Mark(tool: .magnify, a: lens.origin, b: lens.endPoint, color: 0, style: 1))
        doc.commit(covered)
        XCTAssertEqual(try redPixels(), 0, "The magnifier must not reproduce the covered source in the PNG")
        doc.undo()
        XCTAssertEqual(try redPixels(), 0)
    }

    func testCroppingAwayARulerExportsTheSameAreaAsTheMarquee() throws {
        let doc = try proof()
        let ruler = Mark(
            tool: .ruler, a: CGPoint(x: 88, y: 24), b: CGPoint(x: 208, y: 24),
            color: 0x0000ff, text: "120 px")
        _ = doc.insert(ruler)
        let selection = try png(doc, in: kept)
        XCTAssertEqual(count(selection) { $0.greenComponent < 0.95 }, 0)

        doc.crop(to: kept)
        let cropped = try png(doc)
        XCTAssertEqual(cropped.pixels.size, selection.pixels.size)
        XCTAssertEqual(
            count(cropped) { $0.greenComponent < 0.95 }, 0,
            "The measurement and its label were entirely above the crop")
        doc.undo()
        XCTAssertGreaterThan(count(try png(doc)) { $0.blueComponent > 0.9 }, 0)
    }

    func testRecentCapturesDoesNotBlendDiscardedMarginsIntoTheCroppedThumbnail() throws {
        let doc = try proof()
        XCTAssertGreaterThan(count(try thumbnail(doc)) { $0.redComponent > 0.9 }, 0)
        doc.crop(to: kept)
        XCTAssertEqual(count(try png(doc)) { $0.redComponent > 0.01 }, 0)
        let preview = try thumbnail(doc)
        XCTAssertGreaterThan(PixelMap(preview).color(at: preview.pixels.middle).greenComponent, 0.99)
        XCTAssertEqual(
            count(preview) { $0.redComponent > 0.01 }, 0,
            "The Recent Captures preview should sample only the green crop")
    }

    func testRecentCapturesShowsBothEndsOfANarrowScrollingImage() throws {
        let image = try XCTUnwrap(
            Raster.render(size: CGSize(width: 32, height: 8192)) { context in
                context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: 32, height: 4096))
                context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
                context.fill(CGRect(x: 0, y: 4096, width: 32, height: 4096))
            })
        let preview = try thumbnail(Document(image))
        let pixels = PixelMap(preview)
        let top = pixels.color(at: CGPoint(x: preview.width / 2, y: preview.height / 4))
        let bottom = pixels.color(at: CGPoint(x: preview.width / 2, y: 3 * preview.height / 4))
        XCTAssertGreaterThan(top.greenComponent * top.alphaComponent, 0.5)
        XCTAssertGreaterThan(bottom.blueComponent * bottom.alphaComponent, 0.5)
    }

    func testReopenedCroppedAppendSavesAtRetinaScaleWithTransparentPadding() async throws {
        let folder = try temporaryFolder()
        let history = folder.appendingPathComponent("History")
        let doc = try proof()
        doc.crop(to: kept)
        let tile = CGRect(x: 0, y: 0, width: 64, height: 64)
        let image = try XCTUnwrap(
            Raster.render(size: tile.size) { context in
                context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
                context.fill(tile)
            })
        XCTAssertTrue(doc.appendCapture(image))
        doc.rotate(clockwise: true)
        HistoryStore(directory: history).record(doc.page, assets: doc.assets, limit: 1)
        let store = HistoryStore(directory: history)
        let (page, assets) = try XCTUnwrap(store.load().first)
        let reopened = Document(page: page, assets: assets)

        let suite = "ShottxTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(folder.path, forKey: Export.Key.folder)
        defaults.set("auto", forKey: Export.Key.format)
        defaults.set(true, forKey: Export.Key.downscale)
        defaults.set("{app}", forKey: Export.Key.template)
        let url = try await Export.Settings(defaults: defaults).save(
            XCTUnwrap(reopened.rendered()), scale: page.scale, app: page.source)
        XCTAssertEqual(url.lastPathComponent, "Proof.png")
        store.clear()
        let saved = try XCTUnwrap(Raster.read(url))
        XCTAssertEqual(saved.pixels.size, CGSize(width: 64, height: 128))
        let map = PixelMap(saved)
        XCTAssertGreaterThan(map.color(at: CGPoint(x: 32, y: 48)).greenComponent, 0.99)
        XCTAssertGreaterThan(map.color(at: CGPoint(x: 48, y: 112)).blueComponent, 0.99)
        XCTAssertEqual(map.color(at: CGPoint(x: 16, y: 112)).alphaComponent, 0)
        XCTAssertEqual(count(saved) { $0.redComponent > 0.01 }, 0)
    }

    func testRasterizingPendingEraseReplacesEditableHistoryAndRejectsLateCompletion() throws {
        let folder = try temporaryFolder()
        let store = HistoryStore(directory: folder)
        let secret = CGRect(x: 112, y: 80, width: 64, height: 48)
        let doc = try proof(secret: secret)
        let original = doc.page.base
        doc.crop(to: kept)
        let cover = try XCTUnwrap(
            Raster.render(size: CGSize(width: 1, height: 1)) { context in
                context.setFillColor(gray: 0, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
            })
        let token = doc.add(cover)
        let before = doc.page
        _ = doc.insert(Mark(tool: .blur, a: secret.origin, b: secret.endPoint, style: 1, asset: token))
        doc.commit(before)
        store.record(doc.page, assets: doc.assets, limit: 1)
        let editable = try XCTUnwrap(store.load().first)
        XCTAssertEqual(Set(editable.1.keys), [original, token])

        XCTAssertTrue(doc.rasterize())
        let result = try XCTUnwrap(doc.base.cropping(to: CGRect(x: 120, y: 0, width: 64, height: 48)))
        doc.finishRedaction(token, with: result)
        XCTAssertFalse(doc.canUndo)
        XCTAssertFalse(doc.canRedo)
        store.record(doc.page, assets: doc.assets, limit: 1)
        let (page, assets) = try XCTUnwrap(HistoryStore(directory: folder).load().first)
        XCTAssertEqual(page.id, editable.0.id)
        XCTAssertTrue(page.marks.isEmpty)
        XCTAssertEqual(Set(assets.keys), [page.base])
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertFalse(files.contains(original.uuidString + ".png"))
        XCTAssertFalse(files.contains(token.uuidString + ".png"))

        let reopened = Document(page: page, assets: assets)
        reopened.uncrop()
        let exported = try png(reopened)
        XCTAssertEqual(exported.pixels.size, kept.size)
        XCTAssertEqual(count(exported) { $0.redComponent > 0.01 }, 0)
        let center = secret.middle.shifted(-kept.minX, -kept.minY)
        XCTAssertEqual(PixelMap.format(PixelMap(exported).color(at: center), as: "HEX"), "#000000")
    }
}
