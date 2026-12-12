import AppKit

@MainActor
enum Benchmark {
    private struct Timing: Encodable {
        let workload: String
        let medianMs: Double
        let p95Ms: Double
    }

    private struct Report: Encodable {
        let fixture = "Synthetic build dashboard v1, 2880x1800 px, opaque 8-bit sRGB, 2x backing scale"
        let scope = "In-memory, warmed process, main thread. Excludes capture, window presentation and disk I/O."
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        #if arch(arm64)
            let architecture = "arm64"
        #elseif arch(x86_64)
            let architecture = "x86_64"
        #endif
        #if DEBUG
            let debugBuild = true
        #else
            let debugBuild = false
        #endif
        let warmupIterations = 2
        let iterations = 40
        let percentileMethod = "nearest rank"
        var pngBytes = 0
        var results: [String: Timing] = [:]
    }

    private struct InvalidOutput: Error {}

    static func run() -> String {
        var report = Report()
        var stage = "fixture"

        func measure<T>(
            _ name: String, _ workload: String, run: () throws -> T?,
            validate: (T) -> Bool
        ) throws {
            stage = name
            var samples = [UInt64]()
            for i in -report.warmupIterations..<report.iterations {
                try autoreleasepool {
                    let start = DispatchTime.now().uptimeNanoseconds
                    let output = try run()
                    let elapsed = DispatchTime.now().uptimeNanoseconds - start
                    guard let output, validate(output) else { throw InvalidOutput() }
                    if i >= 0 { samples.append(elapsed) }
                }
            }
            samples.sort()
            let n = samples.count
            let middle = Double(samples[(n - 1) / 2] + samples[n / 2]) / 2
            let p95 = samples[(95 * n + 99) / 100 - 1]
            report.results[name] = Timing(workload: workload, medianMs: middle / 1e6, p95Ms: Double(p95) / 1e6)
        }

        do {
            guard let image = autoreleasepool(invoking: fixture) else { throw InvalidOutput() }
            let viewport = CGSize(width: 1920, height: 1200)

            try measure(
                "editor_first_draw",
                "New Document and first offscreen draw, full image to 1920x1200 px, no marks"
            ) {
                draw(Document(image, scale: 2), into: viewport)
            } validate: {
                $0.pixels.size == viewport && checkPixel($0, x: 260, y: 860, red: 0.12, blue: 0.23)
            }

            let edited = Document(image, scale: 2)
            edited.page.crop = CGRect(x: 1080, y: 720, width: 480, height: 300)
            edited.page.marks = [
                Mark(tool: .highlight, a: CGPoint(x: 1150, y: 822), b: CGPoint(x: 1300, y: 862), color: 0xffda25),
                Mark(tool: .rect, a: CGPoint(x: 1132, y: 810), b: CGPoint(x: 1320, y: 874), style: 1),
                Mark(tool: .arrow, a: CGPoint(x: 1470, y: 954), b: CGPoint(x: 1323, y: 852), weight: 6),
                Mark(tool: .counter, a: CGPoint(x: 1460, y: 940), b: CGPoint(x: 1516, y: 996), text: "1"),
            ]
            try measure(
                "zoomed_crop",
                "Redraw (1080,720) 480x300 px at 4x to 1920x1200 px with highlight, rectangle, arrow and counter"
            ) {
                draw(edited, into: viewport)
            } validate: {
                $0.pixels.size == viewport && checkPixel($0, x: 480, y: 368, red: 1, blue: 0.24)
            }

            try measure("picker_setup", "Construct PixelMap from all 2880x1800 base pixels") {
                PixelMap(image)
            } validate: {
                $0.color(at: .zero).alphaComponent == 1
            }

            let map = PixelMap(image)
            let points = (0..<4096).map { i in
                CGPoint(
                    x: (2 * (i % 64) + 1) * image.width / 128,
                    y: (2 * (i / 64) + 1) * image.height / 128)
            }
            try measure(
                "sample_colors",
                "Batch of 4096 PixelMap.color lookups on a prebuilt map, 64x64 cell centers, sum red components"
            ) {
                points.reduce(CGFloat.zero) { $0 + map.color(at: $1).redComponent }
            } validate: {
                $0 > 0 && $0 < CGFloat(points.count)
            }

            try measure("png_encode", "Export.png of the unmarked 2880x1800 base image to Data") {
                try Export.png(image)
            } validate: {
                report.pngBytes = $0.count
                return $0.starts(with: [137, 80, 78, 71, 13, 10, 26, 10])
            }

            let half = CGSize(width: 1440, height: 900)
            try measure(
                "resize",
                "Raster.resize of the unmarked 2880x1800 base image to 1440x900 px, high interpolation quality"
            ) {
                Raster.resize(image, size: half)
            } validate: {
                $0.pixels.size == half && checkPixel($0, x: 195, y: 645, red: 0.12, blue: 0.23)
            }

            stage = "report"
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return String(decoding: try encoder.encode(report), as: UTF8.self)
        } catch {
            // Stage names are fixed literals. Never include system error details or paths.
            return #"{"error":"\#(stage) failed"}"#
        }
    }

    // Probe the sidebar or the red outline after timing, without copying the whole frame.
    private static func checkPixel(_ image: CGImage, x: Int, y: Int, red: CGFloat, blue: CGFloat) -> Bool {
        guard let patch = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return false }
        let color = PixelMap(patch).color(at: .zero)
        return color.alphaComponent == 1 && abs(color.redComponent - red) < 0.02
            && abs(color.blueComponent - blue) < 0.02
    }

    // Match Canvas.draw's transform on a 2x backing bitmap. Document.rendered()
    // can simply return the base image for an unedited page.
    private static func draw(_ document: Document, into size: CGSize) -> CGImage? {
        let crop = document.page.crop
        let scale = size.width / crop.width
        return Raster.render(size: size) { context in
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -crop.minX, y: -crop.minY)
            document.draw(in: context, zoom: scale / 2)
        }
    }

    private static func fixture() -> CGImage? {
        let size = CGSize(width: 2880, height: 1800)
        let sky = CGColor(srgbRed: 0.16, green: 0.27, blue: 0.68, alpha: 1)
        let sunset = CGColor(srgbRed: 0.98, green: 0.56, blue: 0.4, alpha: 1)
        guard
            let gradient = CGGradient(
                colorsSpace: sky.colorSpace, colors: [sky, sunset] as CFArray,
                locations: nil)
        else { return nil }
        return Raster.render(size: size) { context in
            context.drawLinearGradient(
                gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            let ink = NSColor(srgbRed: 0.12, green: 0.16, blue: 0.23, alpha: 1)
            let green = NSColor(srgbRed: 0.04, green: 0.54, blue: 0.35, alpha: 1)
            let font = NSFont.monospacedSystemFont(ofSize: 25, weight: .regular)
            func label(_ text: String, _ x: Int, _ y: Int, _ color: NSColor) {
                (text as NSString).draw(
                    at: CGPoint(x: x, y: y), withAttributes: [.font: font, .foregroundColor: color])
            }

            context.addPath(
                CGPath(
                    roundedRect: CGRect(x: 110, y: 90, width: 2660, height: 1620),
                    cornerWidth: 28, cornerHeight: 28, transform: nil))
            context.clip()
            context.setFillColor(CGColor(gray: 0.98, alpha: 1))
            context.fill(context.boundingBoxOfClipPath)
            context.setFillColor(ink.cgColor)
            context.fill(CGRect(x: 110, y: 90, width: 420, height: 1620))
            label("WORKFLOWS", 164, 136, .white)
            label("BUILD HISTORY", 600, 136, ink)
            label("STATUS", 1160, 136, ink)
            label("DURATION", 1560, 136, ink)
            let jobs = ["Compile", "Unit tests", "Integration tests", "Documentation", "Package", "Archive"]
            for (index, job) in jobs.enumerated() { label(job, 164, 236 + index * 64, .white) }
            for row in 0..<35 {
                let y = 240 + 42 * row
                let duration = 20 + (row * 137) % 680
                let passed = row % 7 != 3
                context.setFillColor(CGColor(gray: 0.87, alpha: 1))
                context.fill(CGRect(x: 600, y: y - 6, width: 2100, height: 1))
                label("#\(5000 - row)   \(jobs[row % jobs.count])", 600, y, ink)
                label(passed ? "Passed" : "Failed", 1160, y, passed ? green : .red)
                label("\(duration) ms", 1560, y, ink)
                context.setFillColor(passed ? sky : sunset)
                context.fill(CGRect(x: 1940, y: y + 8, width: duration, height: 14))
            }
        }
    }
}
