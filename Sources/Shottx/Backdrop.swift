import AppKit
import CoreImage
import SwiftUI
import UniformTypeIdentifiers

@MainActor
enum Backdrop {
    static func present(for window: NSWindow, image: CGImage, completion: @escaping (CGImage) -> Void) {
        guard window.attachedSheet == nil else { return }

        let sheet = NSWindow(
            contentRect: .zero, styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        sheet.title = "Backdrop"
        sheet.isReleasedWhenClosed = false
        let studio = Studio(image: image, window: sheet)
        let host = NSHostingController(rootView: studio)
        host.sizingOptions = []
        sheet.contentViewController = host
        let screen = window.screen?.visibleFrame.size ?? window.frame.size
        sheet.contentMinSize = CGSize(width: 640, height: 440)
        sheet.setContentSize(
            CGSize(
                width: min(960, max(640, screen.width - 96)),
                height: min(700, max(440, screen.height - 150))))
        window.beginSheet(sheet) { response in
            if response == .OK, let result = studio.session.result {
                completion(result)
            }
        }
    }

    enum Fill: String, CaseIterable, Codable {
        case solid = "Solid", mesh = "Mesh", radial = "Radial", vertical = "Vertical"
        case diagonal = "Diagonal", image = "Image"

        var colorCount: Int {
            switch self {
            case .solid: return 1
            case .mesh: return 4
            case .image: return 0
            default: return 2
            }
        }
    }

    enum Aspect: String, CaseIterable, Codable {
        case fit = "Fit image", square = "1:1 · Square", portrait = "4:5 · Post"
        case story = "9:16 · Story", video = "16:9 · Video", slide = "4:3 · Slide"
        case photo = "3:2 · Photo", link = "1.91:1 · Link", banner = "3:1 · Banner"

        var ratio: (Int, Int)? {
            switch self {
            case .fit: return nil
            case .square: return (1, 1)
            case .portrait: return (4, 5)
            case .story: return (9, 16)
            case .video: return (16, 9)
            case .slide: return (4, 3)
            case .photo: return (3, 2)
            case .link: return (40, 21)
            case .banner: return (3, 1)
            }
        }
    }

    struct Palette: Codable, Equatable {
        var start, end, lowerLeft, lowerRight: UInt32

        init(_ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32) {
            (start, end, lowerLeft, lowerRight) = (a, b, c, d)
        }

        static let samples: [(name: String, palette: Palette)] = [
            ("Tide", Palette(0x80F2CC, 0x6995FF, 0x207D99, 0x493685)),
            ("Apricot", Palette(0xFF966A, 0xFFE6A0, 0xE64B74, 0xFFA487)),
            ("Iris", Palette(0xAA97FF, 0xFCA6DD, 0x4048AA, 0x7D49CE)),
            ("Sky", Palette(0x4F80FF, 0x95E8FF, 0x294CAA, 0x56B2EA)),
            ("Fern", Palette(0x355C53, 0xB7D79F, 0x193B43, 0x589D7F)),
            ("Slate", Palette(0x252935, 0x596375, 0x11131A, 0x393D4F)),
            ("Paper", Palette(0xFFFFFF, 0xD8DFE7, 0xCCD2DD, 0xF4F6F8)),
            ("Lagoon", Palette(0x004B70, 0x1DB5AE, 0x052949, 0x6FE4D1)),
            ("Dusk", Palette(0x29365C, 0xF09887, 0x392550, 0xDC4664)),
            ("Peony", Palette(0xFF79B3, 0xFFD3B7, 0xC32C76, 0xFA6874)),
            ("Citrus", Palette(0xED6419, 0xFFCA32, 0xA32119, 0xFF9222)),
            ("Honey", Palette(0xFFE580, 0xFFF7C3, 0xF48B42, 0xFDC651)),
            ("Glacier", Palette(0xBCE2FF, 0xE5F6FF, 0x7185CD, 0x81DBE6)),
            ("Mint", Palette(0x88DEC8, 0xD2FFE3, 0x268579, 0x56C895)),
            ("Lilac", Palette(0xD3B9FF, 0xFFE4FB, 0x9078D3, 0xD795CD)),
            ("Sand", Palette(0xF5DEBE, 0xFFF6DF, 0xC5AB8D, 0xEFE5D2)),
            ("Ink", Palette(0x000000, 0x333A47, 0x08090B, 0x18181A)),
            ("Mist", Palette(0xE8EDF2, 0xFCFCFC, 0xEFF0F2, 0xE4E6E8)),
        ]

        var flipped: Palette { Palette(end, start, lowerRight, lowerLeft) }
        var clockwise: Palette { Palette(lowerLeft, start, lowerRight, end) }

        static func color(_ rgb: UInt32) -> CGColor {
            CGColor(
                srgbRed: CGFloat(rgb >> 16 & 255) / 255,
                green: CGFloat(rgb >> 8 & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }

        // A small, smooth four-corner color field. Bend the interpolation coordinates
        // in the interior while keeping the edges fixed. Also works on macOS 14.
        func mesh(side: Int) -> CGImage? {
            guard side > 1, let context = Renderer.bitmap(width: side, height: side),
                let data = context.data?.assumingMemoryBound(to: UInt8.self)
            else { return nil }
            func vector(_ color: UInt32) -> SIMD4<Double> {
                SIMD4(Double(color >> 16 & 255), Double(color >> 8 & 255), Double(color & 255), 255)
            }
            let a = vector(start), b = vector(end), c = vector(lowerLeft), d = vector(lowerRight)
            func smooth(_ t: Double) -> Double { t * t * (3 - 2 * t) }
            for row in 0..<side {
                let y = Double(row) / Double(side - 1)
                let bend = sin(y * 2 * .pi)
                for column in 0..<side {
                    let x = Double(column) / Double(side - 1)
                    let u = smooth(x + 0.82 * x * (1 - x) * bend)
                    let v = smooth(y - 0.82 * y * (1 - y) * sin(x * 2 * .pi))
                    let top = a + u * (b - a)
                    let color = SIMD4<UInt8>(clamping: SIMD4<Int32>(top + v * (c + u * (d - c) - top)))
                    let pixel = data.advanced(by: row * context.bytesPerRow + column * 4)
                    pixel[0] = color.x
                    pixel[1] = color.y
                    pixel[2] = color.z
                    pixel[3] = 255
                }
            }
            return context.makeImage()
        }
    }

    struct Settings: Equatable, Codable {
        var fill = Fill.mesh
        var palette = Palette.samples[0].palette
        var imageURL: URL?
        var imageBlur: CGFloat = 32
        var aspect = Aspect.fit
        var inset: CGFloat = 96
        var innerRadius: CGFloat = 18
        var outerRadius: CGFloat = 0
        var offset: CGSize = .zero
        var shadow = true
        var opacity: CGFloat = 36
        var softness: CGFloat = 40
        var distance: CGFloat = 16

        static func standard(for source: CGSize) -> Settings {
            let unit = min(512, max(12, (min(source.width, source.height) * 0.1).rounded()))
            return Settings(
                inset: unit, innerRadius: (unit * 0.18).rounded(),
                softness: (unit * 0.45).rounded(), distance: (unit * 0.16).rounded())
        }
    }

    struct Preset: Equatable, Codable, Identifiable {
        let id: UUID
        let name: String
        let settings: Settings
        private static let key = "Shottx.Backdrop.presets.v1"

        init(name: String, settings: Settings) {
            id = UUID()
            self.name = name
            var saved = settings
            if saved.fill != .image { saved.imageURL = nil }
            self.settings = saved
        }

        static func load(from defaults: UserDefaults = .standard) -> [Preset] {
            guard let data = defaults.data(forKey: key) else { return [] }
            return (try? JSONDecoder().decode([Preset].self, from: data)) ?? []
        }

        static func save(_ presets: [Preset], to defaults: UserDefaults = .standard) throws {
            defaults.set(try JSONEncoder().encode(presets), forKey: key)
        }
    }

    /// Coordinates are output pixels with a top-left origin, including during a preview drag.
    struct Layout: Equatable {
        let canvas: CGSize
        let frame: CGRect
        let xRange, yRange: ClosedRange<CGFloat>
        let offset: CGSize

        init(source: CGSize, settings: Settings) {
            let inset = min(8192, max(0, settings.inset.rounded()))
            var width = source.width + 2 * inset
            var height = source.height + 2 * inset
            if let (p, q) = settings.aspect.ratio {
                let multiplier = ceil(max(width / CGFloat(p), height / CGFloat(q)))
                width = multiplier * CGFloat(p)
                height = multiplier * CGFloat(q)
            }
            canvas = CGSize(width: width, height: height)
            let dx = width - source.width, dy = height - source.height
            xRange = -floor(dx / 2)...ceil(dx / 2)
            yRange = -floor(dy / 2)...ceil(dy / 2)
            let x = min(xRange.upperBound, max(xRange.lowerBound, settings.offset.width.rounded()))
            let y = min(yRange.upperBound, max(yRange.lowerBound, settings.offset.height.rounded()))
            offset = CGSize(width: x, height: y)
            frame = CGRect(
                x: x - xRange.lowerBound, y: y - yRange.lowerBound,
                width: source.width, height: source.height)
        }

        var canExport: Bool {
            // Keep the same limits as the editor, including long scrolling captures.
            max(canvas.width, canvas.height) <= CGFloat(Raster.maximumDimension)
                && canvas.width * canvas.height <= CGFloat(Raster.maximumPixels)
        }

        // Snap in screen points so the target feels the same at any zoom. Keyboard
        // nudges and Option-drags bypass snapping for single-pixel adjustments.
        func moved(
            from origin: CGSize, by delta: CGSize, scale: CGFloat = 1, snapping: Bool = false,
            lockAxis: Bool = false
        ) -> CGSize {
            guard scale > 0 else { return offset }
            var delta = delta
            if lockAxis {
                if abs(delta.width) >= abs(delta.height) { delta.height = 0 } else { delta.width = 0 }
            }
            func move(_ start: CGFloat, _ change: CGFloat, _ range: ClosedRange<CGFloat>) -> CGFloat {
                let position = start + change / scale
                if snapping && change != 0 && abs(position * scale) < 3 { return 0 }
                return min(range.upperBound, max(range.lowerBound, position.rounded()))
            }
            return CGSize(
                width: move(origin.width, delta.width, xRange),
                height: move(origin.height, delta.height, yRange))
        }
    }

    /// Only changes to the actual fill need a new bitmap. Frame, shadow, and
    /// position are composited directly at the current view scale.
    struct Background: Equatable {
        let fill: Fill
        let palette: Palette
        let imageURL: URL?
        let imageBlur: CGFloat
        let size: CGSize

        init(_ settings: Settings, canvas: CGSize) {
            fill = settings.fill
            palette = settings.palette
            imageURL = fill == .image ? settings.imageURL : nil
            imageBlur = fill == .image ? settings.imageBlur : 0
            switch fill {
            case .solid: size = CGSize(width: 1, height: 1)
            case .mesh: size = CGSize(width: 96, height: 96)
            case .vertical: size = CGSize(width: 1, height: 256)
            case .image, .diagonal, .radial: size = canvas
            }
        }
    }

    enum RenderError: LocalizedError {
        case size, image, memory
        var errorDescription: String? {
            switch self {
            case .size: return "Canvas too large. Reduce the inset or choose a different aspect ratio."
            case .image: return "Can’t read the background image. Choose another image."
            case .memory: return "Couldn’t create the backdrop. Try a smaller canvas."
            }
        }
    }

    /// Serializes expensive drawing off the main thread. Cache only the last preview assets.
    actor Renderer {
        private let source: CGImage
        private var thumbnail: CGImage?
        private var mesh: (palette: Palette, image: CGImage)?
        private var photo: (url: URL, original: CIImage, size: CGSize, blur: CGFloat, image: CGImage)?
        private lazy var ciContext = CIContext(options: [.cacheIntermediates: false])
        static let previewLimit: CGFloat = 1600

        init(source: CGImage) { self.source = source }

        static func bitmap(width: Int, height: Int) -> CGContext? {
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
        }

        func render(_ settings: Settings, preview: Bool = false) throws -> CGImage {
            try Task.checkCancellation()
            let size = CGSize(width: source.width, height: source.height)
            let layout = Layout(source: size, settings: settings)
            guard preview || layout.canExport else { throw RenderError.size }
            let longest = max(layout.canvas.width, layout.canvas.height)
            let scale = preview ? min(1, Self.previewLimit / longest) : 1
            let width = max(1, Int((layout.canvas.width * scale).rounded()))
            let height = max(1, Int((layout.canvas.height * scale).rounded()))
            guard let context = Self.bitmap(width: width, height: height) else { throw RenderError.memory }
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            let sx = bounds.width / layout.canvas.width, sy = bounds.height / layout.canvas.height
            let frame = CGRect(
                x: layout.frame.minX * sx, y: (layout.canvas.height - layout.frame.maxY) * sy,
                width: size.width * sx, height: size.height * sy)

            func clip(_ rect: CGRect, radius: CGFloat) {
                let radius = min(max(0, radius * scale), min(rect.width, rect.height) / 2)
                if radius > 0 {
                    context.addPath(
                        CGPath(
                            roundedRect: rect, cornerWidth: radius, cornerHeight: radius,
                            transform: nil))
                    context.clip()
                }
            }
            context.interpolationQuality = .high
            clip(bounds, radius: settings.outerRadius)
            try background(
                Background(settings, canvas: layout.canvas), in: context, bounds: bounds,
                scale: scale, preview: preview)
            try Task.checkCancellation()
            let foreground = preview ? try previewSource() : source
            let shadow = settings.shadow && settings.opacity > 0
            if shadow {
                context.setShadow(
                    offset: CGSize(width: 0, height: -settings.distance * scale),
                    blur: max(0, settings.softness * scale),
                    color: CGColor(gray: 0, alpha: min(1, settings.opacity / 100)))
                // Clip only the contents of the layer. The shadow follows the composited alpha.
                context.beginTransparencyLayer(in: frame, auxiliaryInfo: nil)
            }
            context.saveGState()
            clip(frame, radius: settings.innerRadius)
            context.draw(foreground, in: frame)
            context.restoreGState()
            if shadow { context.endTransparencyLayer() }
            guard let result = context.makeImage() else { throw RenderError.memory }
            return result
        }

        func previewSource() throws -> CGImage {
            let factor = Self.previewLimit / CGFloat(max(source.width, source.height))
            if factor >= 1 { return source }
            if let thumbnail { return thumbnail }
            let w = max(1, Int((CGFloat(source.width) * factor).rounded()))
            let h = max(1, Int((CGFloat(source.height) * factor).rounded()))
            guard let context = Self.bitmap(width: w, height: h) else { throw RenderError.memory }
            context.interpolationQuality = .high
            context.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let image = context.makeImage() else { throw RenderError.memory }
            thumbnail = image
            return image
        }

        func previewBackground(_ request: Background) throws -> CGImage {
            try Task.checkCancellation()
            if request.fill == .mesh { return try meshTexture(request.palette, side: Int(request.size.width)) }
            let limit: CGFloat = request.fill == .image ? 1024 : 384
            let scale = min(1, limit / max(request.size.width, request.size.height))
            let w = max(1, Int((request.size.width * scale).rounded()))
            let h = max(1, Int((request.size.height * scale).rounded()))
            guard let context = Self.bitmap(width: w, height: h) else { throw RenderError.memory }
            try background(
                request, in: context, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                scale: scale, preview: true)
            guard let image = context.makeImage() else { throw RenderError.memory }
            return image
        }

        private func meshTexture(_ palette: Palette, side: Int) throws -> CGImage {
            if let mesh, mesh.palette == palette, mesh.image.width == side { return mesh.image }
            guard let texture = palette.mesh(side: side) else { throw RenderError.memory }
            mesh = (palette, texture)
            return texture
        }

        private func background(
            _ settings: Background, in context: CGContext, bounds: CGRect,
            scale: CGFloat, preview: Bool
        ) throws {
            let palette = settings.palette
            let start = Palette.color(palette.start)
            switch settings.fill {
            case .solid:
                context.setFillColor(start)
                context.fill(bounds)
            case .mesh:
                context.draw(try meshTexture(palette, side: 256), in: bounds)
            case .radial, .vertical, .diagonal:
                let colors = [start, Palette.color(palette.end)] as CFArray
                guard let gradient = CGGradient(colorsSpace: context.colorSpace, colors: colors, locations: nil)
                else { throw RenderError.memory }
                if settings.fill == .radial {
                    let center = CGPoint(x: bounds.midX, y: bounds.midY)
                    context.drawRadialGradient(
                        gradient, startCenter: center, startRadius: 0,
                        endCenter: center, endRadius: hypot(center.x, center.y), options: [])
                } else {
                    context.drawLinearGradient(
                        gradient, start: CGPoint(x: 0, y: bounds.height),
                        end: CGPoint(x: settings.fill == .vertical ? 0 : bounds.width, y: 0),
                        options: [])
                }
            case .image:
                guard let url = settings.imageURL, url.isFileURL else { throw RenderError.image }
                let blur = max(0, settings.imageBlur * scale)
                if preview, let photo, photo.url == url, photo.size == bounds.size, photo.blur == blur {
                    context.draw(photo.image, in: bounds)
                    return
                }
                let cached = preview && photo?.url == url ? photo?.original : nil
                guard let original = cached ?? CIImage(contentsOf: url, options: [.applyOrientationProperty: true]),
                    !original.extent.isEmpty, !original.extent.isInfinite
                else { throw RenderError.image }
                let factor = max(bounds.width / original.extent.width, bounds.height / original.extent.height)
                let transform = CGAffineTransform(
                    translationX: bounds.midX - factor * original.extent.midX,
                    y: bounds.midY - factor * original.extent.midY
                )
                .scaledBy(x: factor, y: factor)
                let fitted = original.clampedToExtent().transformed(by: transform)
                let blurred = blur > 0 ? fitted.applyingGaussianBlur(sigma: blur) : fitted
                guard let image = ciContext.createCGImage(blurred, from: bounds) else { throw RenderError.image }
                if preview { photo = (url, original, bounds.size, blur, image) }
                context.draw(image, in: bounds)
            }
        }
    }
}

private extension Backdrop {
    struct Metric: View {
        let title: String
        @Binding var value: CGFloat
        let range: ClosedRange<CGFloat>
        let unit: String
        let enabled: Binding<Bool>?
        @State private var hovered = false

        init(
            _ title: String, _ value: Binding<CGFloat>, _ range: ClosedRange<CGFloat>,
            unit: String = " px", enabled: Binding<Bool>? = nil
        ) {
            self.title = title
            _value = value
            self.range = range
            self.unit = unit
            self.enabled = enabled
        }

        var body: some View {
            let fixed = range.lowerBound == range.upperBound
            let off = enabled?.wrappedValue == false
            let readout = "\(Int(value))\(unit)"
            VStack(spacing: 4) {
                HStack(spacing: 4) {
                    if let enabled {
                        Toggle(title, isOn: enabled).toggleStyle(.checkbox).controlSize(.small)
                    } else {
                        Text(title).font(.callout)
                    }
                    Spacer(minLength: 0)
                    Text(readout)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(hovered && !off && !fixed ? Color.accentColor : .secondary)
                }
                .lineLimit(1)
                .frame(height: 18)
                LiveSlider(value: $value, range: range, title: title, readout: readout)
                    .frame(maxWidth: .infinity)
                    .frame(height: 22)
                    .disabled(fixed || off)
            }
            .onHover { hovered = $0 }
        }
    }

    // Native continuous tracking sends every change directly to the binding.
    // Avoid allocating a tick for each pixel on long captures.
    struct LiveSlider: NSViewRepresentable {
        @Binding var value: CGFloat
        let range: ClosedRange<CGFloat>
        let title, readout: String

        final class Control: NSSlider {
            var changed: ((CGFloat) -> Void)?

            @objc func updateValue() { changed?(doubleValue.rounded()) }

            override func keyDown(with event: NSEvent) {
                let step: Double = event.modifierFlags.contains(.shift) ? 10 : 1
                switch event.keyCode {
                case 123, 125: doubleValue = max(minValue, doubleValue - step)
                case 124, 126: doubleValue = min(maxValue, doubleValue + step)
                default: return super.keyDown(with: event)
                }
                updateValue()
            }
        }

        func makeNSView(context: Context) -> Control {
            let slider = Control()
            slider.isVertical = false
            slider.isContinuous = true
            slider.target = slider
            slider.action = #selector(Control.updateValue)
            slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
            slider.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return slider
        }

        func updateNSView(_ slider: Control, context: Context) {
            slider.isEnabled = context.environment.isEnabled
            slider.changed = { newValue in
                if value != newValue { value = newValue }
            }
            slider.setAccessibilityLabel(title)
            slider.setAccessibilityValueDescription(readout)
            // Keep the thumb under the pointer, including when reducing an
            // oversized preset imported from a different screenshot.
            guard slider.cell?.isHighlighted != true else { return }
            slider.minValue = range.lowerBound
            slider.maxValue = max(range.upperBound, value, range.lowerBound + 1)
            slider.doubleValue = value
        }
    }

    @MainActor
    final class Session {
        weak var window: NSWindow?
        let renderer: Renderer
        let source: CGSize
        // During a color or blur drag, finish one texture and skip superseded requests.
        let updates = AsyncStream<Background>.makeStream(bufferingPolicy: .bufferingNewest(1))
        var result: CGImage?

        init(image: CGImage, window: NSWindow) {
            self.window = window
            source = CGSize(width: image.width, height: image.height)
            renderer = Renderer(source: image)
        }

        func finish(_ image: CGImage? = nil) {
            guard let window, let parent = window.sheetParent else { return }
            result = image
            parent.endSheet(window, returnCode: image == nil ? .cancel : .OK)
        }
    }

    @MainActor
    struct Studio: View {
        enum Mode: String, CaseIterable {
            case solid = "Solid", gradient = "Gradient", image = "Image"

            init(_ fill: Fill) {
                self = fill == .image ? .image : (fill == .solid ? .solid : .gradient)
            }
        }

        let session: Session
        @State private var settings: Settings
        @State private var gradient = Fill.mesh
        @State private var foreground: CGImage?
        @State private var texture: CGImage?
        @State private var renderedBackground: Background?
        @State private var hovering = false
        @State private var hoveredSample: Int?
        @FocusState private var positioning: Bool
        @State private var previewError: String?
        @State private var export: Task<Void, Never>?
        @State private var error: String?
        @GestureState private var dragOrigin: CGSize?
        @State private var presets = Preset.load()
        @State private var saving = false
        @State private var presetName = ""
        @State private var deleting: Preset?
        @FocusState private var naming: Bool

        init(image: CGImage, window: NSWindow) {
            let session = Session(image: image, window: window)
            self.session = session
            _settings = State(initialValue: .standard(for: session.source))
        }

        private var layout: Layout { Layout(source: session.source, settings: settings) }
        private var background: Background { Background(settings, canvas: layout.canvas) }
        private var defaults: Settings { .standard(for: session.source) }
        private var applying: Bool { export != nil }
        private var mint: Color { Color(cgColor: Palette.color(0x4FE2BB)) }

        var body: some View {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    canvas
                    status
                }
                .disabled(applying)
                Divider()
                VStack(spacing: 0) {
                    inspector.disabled(applying)
                    Divider()
                    footer
                }
                .frame(width: 316)
                .background(.regularMaterial)
            }
            .onChange(of: settings) {
                if settings.offset != layout.offset { settings.offset = layout.offset }
                if Mode(settings.fill) == .gradient && gradient != settings.fill { gradient = settings.fill }
            }
            .onChange(of: background, initial: true) {
                if foreground != nil { previewError = nil }
                session.updates.continuation.yield(background)
            }
            .task {
                do {
                    foreground = try await session.renderer.previewSource()
                } catch {
                    previewError = error.localizedDescription
                    return
                }
                for await request in session.updates.stream {
                    do {
                        let image = try await session.renderer.previewBackground(request)
                        try Task.checkCancellation()
                        // Show intermediate blur and color changes during a drag, but
                        // never flash a previous photo or style after switching fills.
                        guard request.fill == settings.fill, request.imageURL == background.imageURL else {
                            continue
                        }
                        texture = image
                        renderedBackground = request
                        previewError = nil
                    } catch is CancellationError {
                        return
                    } catch {
                        if !Task.isCancelled && request == background {
                            texture = nil
                            renderedBackground = nil
                            previewError = error.localizedDescription
                        }
                    }
                }
            }
            .onDisappear { export?.cancel() }
            .alert("Backdrop", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") { error = nil }
            } message: {
                Text(error ?? "")
            }
            .confirmationDialog(
                "Delete “\(deleting?.name ?? "")”?",
                isPresented: Binding(
                    get: { deleting != nil }, set: { if !$0 { deleting = nil } }
                ), titleVisibility: .visible, presenting: deleting
            ) { preset in
                Button("Delete Preset", role: .destructive) {
                    store(presets.filter { $0.id != preset.id })
                }
            }
        }

        private var inspector: some View {
            GeometryReader { proxy in
                // Keep the frame controls and palette together on short displays.
                let compact = proxy.size.height < 600
                ScrollView {
                    VStack(spacing: compact ? 7 : 18) {
                        toolbar
                        Divider()
                        Grid(horizontalSpacing: 18, verticalSpacing: 14) {
                            GridRow {
                                Metric("Inset", $settings.inset, 0...max(256, defaults.inset * 5))
                                Metric("Shadow", $settings.opacity, 0...100, unit: "%", enabled: $settings.shadow)
                            }
                            GridRow {
                                Metric(
                                    "Outer radius", $settings.outerRadius, 0...max(160, defaults.innerRadius * 5))
                                Metric(
                                    "Inner radius", $settings.innerRadius, 0...max(120, defaults.innerRadius * 4))
                            }
                            if !compact { fineAdjustments }
                        }
                        Divider()
                        fillControls
                        if compact {
                            Divider()
                            Grid(horizontalSpacing: 18, verticalSpacing: 14) { fineAdjustments }
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, compact ? 7 : 18)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }

        private var toolbar: some View {
            HStack(spacing: 8) {
                Menu {
                    Button("Save Preset…") {
                        presetName = ""
                        saving = true
                    }
                    .disabled(previewError != nil)
                    Section("Built-in") {
                        Button("Tide") { settings = defaults }
                        Button("Sunrise") {
                            var value = defaults
                            value.fill = .diagonal
                            value.palette = Palette.samples[1].palette
                            value.outerRadius = value.innerRadius * 2
                            settings = value
                        }
                        Button("Studio Gray") {
                            var value = defaults
                            value.fill = .radial
                            value.palette = Palette(0x798396, 0x222732, 0x161920, 0x3C414D)
                            settings = value
                        }
                    }
                    if !presets.isEmpty {
                        Section("My Presets") {
                            ForEach(presets) { preset in
                                Button(preset.name) { settings = preset.settings }
                            }
                        }
                        Menu("Delete Preset") {
                            ForEach(presets) { preset in
                                Button(preset.name) { deleting = preset }
                            }
                        }
                    }
                } label: {
                    Label("Presets", systemImage: "square.stack")
                }
                .fixedSize()
                .popover(isPresented: $saving, arrowEdge: .bottom) { savePopover }
                Spacer(minLength: 0)
                Picker("Aspect ratio", selection: $settings.aspect) {
                    ForEach(Aspect.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .frame(width: 150)
                .help("Choose an aspect ratio. The screenshot stays at its original resolution.")
            }
        }

        private var canvas: some View {
            GeometryReader { proxy in
                let scale = min(
                    max(1, proxy.size.width - 40) / layout.canvas.width,
                    max(1, proxy.size.height - 40) / layout.canvas.height)
                ZStack {
                    Color(cgColor: Palette.color(0x1D2026))
                    if let foreground, let texture, renderedBackground?.fill == settings.fill,
                        renderedBackground?.imageURL == background.imageURL
                    {
                        composition(foreground, texture: texture, scale: scale)
                    } else if let previewError {
                        VStack(spacing: 12) {
                            Image(systemName: "photo.badge.exclamationmark").font(.title)
                            Text(previewError).multilineTextAlignment(.center)
                            if settings.fill == .image {
                                Button("Choose Image…", action: chooseImage)
                            }
                        }
                        .padding()
                        .colorScheme(.dark)
                    } else {
                        ProgressView().controlSize(.small).colorScheme(.dark)
                    }
                }
                .overlay(alignment: .top) {
                    if !layout.canExport {
                        Text(RenderError.size.localizedDescription)
                            .font(.callout).padding(10)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                            .padding(12)
                    }
                }
            }
        }

        private func composition(_ image: CGImage, texture: CGImage, scale: CGFloat) -> some View {
            let layout = layout
            let inner = min(settings.innerRadius, min(layout.frame.width, layout.frame.height) / 2)
            let outer = min(settings.outerRadius, min(layout.canvas.width, layout.canvas.height) / 2)
            let shape = RoundedRectangle(cornerRadius: inner * scale, style: .circular)
            let opacity = settings.shadow ? settings.opacity / 100 : 0
            let dragging = dragOrigin != nil
            return Image(decorative: texture, scale: 1)
                .resizable()
                .interpolation(.high)
                .frame(width: layout.canvas.width * scale, height: layout.canvas.height * scale)
                .overlay(alignment: .topLeading) {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: layout.frame.width * scale, height: layout.frame.height * scale)
                        .clipShape(shape)
                        .shadow(
                            color: .black.opacity(opacity), radius: min(256, settings.softness * scale / 2),
                            y: settings.distance * scale
                        )
                        .overlay {
                            if hovering || dragging {
                                shape.strokeBorder(mint.opacity(dragging ? 1 : 0.8), lineWidth: 1.5)
                            }
                        }
                        .offset(x: layout.frame.minX * scale, y: layout.frame.minY * scale)
                }
                .overlay {
                    if dragging {
                        if layout.offset.width == 0 { mint.frame(width: 1) }
                        if layout.offset.height == 0 { mint.frame(height: 1) }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: outer * scale, style: .circular))
                .compositingGroup()
                .shadow(color: .black.opacity(0.32), radius: 10, y: 4)
                .overlay {
                    if positioning && !hovering {
                        RoundedRectangle(cornerRadius: outer * scale + 4, style: .circular)
                            .inset(by: -4)
                            .stroke(mint.opacity(0.8), lineWidth: 1.5)
                    }
                }
                .contentShape(Rectangle())
                .gesture(drag(scale: scale))
                .onTapGesture(count: 2) { settings.offset = .zero }
                .onTapGesture { positioning = true }
                .onHover { inside in
                    hovering = inside
                    if !dragging { (inside ? NSCursor.openHand : .arrow).set() }
                }
                .onChange(of: dragging) {
                    (dragging ? NSCursor.closedHand : (hovering ? .openHand : .arrow)).set()
                }
                .onDisappear {
                    if hovering || dragging { NSCursor.arrow.set() }
                    hovering = false
                }
                .focusable()
                .focusEffectDisabled()
                .focused($positioning)
                .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { key in
                    let step: CGFloat = key.modifiers.contains(.shift) ? 10 : 1
                    let delta = CGSize(
                        width: key.key == .leftArrow ? -step : (key.key == .rightArrow ? step : 0),
                        height: key.key == .upArrow ? -step : (key.key == .downArrow ? step : 0))
                    settings.offset = layout.moved(from: layout.offset, by: delta)
                    return .handled
                }
                .accessibilityLabel("Backdrop preview")
                .accessibilityValue("X \(Int(layout.offset.width)), Y \(Int(layout.offset.height))")
                .help(
                    "Drag to move. Shift locks an axis. Option ignores snapping. Double-click to recenter."
                )
        }

        private func drag(scale: CGFloat) -> some Gesture {
            DragGesture(minimumDistance: 1)
                .updating($dragOrigin) { _, origin, _ in
                    if origin == nil { origin = layout.offset }
                }
                .onChanged { value in
                    positioning = true
                    let flags = NSEvent.modifierFlags
                    settings.offset = layout.moved(
                        from: dragOrigin ?? layout.offset, by: value.translation, scale: scale,
                        snapping: !flags.contains(.option), lockAxis: flags.contains(.shift))
                }
        }

        private var status: some View {
            HStack(spacing: 12) {
                let size = layout.canvas
                Text("\(Int(size.width)) × \(Int(size.height)) px")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(layout.canExport ? Color(cgColor: Palette.color(0xF4F6F8)) : .orange)
                Spacer(minLength: 0)
                ViewThatFits(in: .horizontal) {
                    Group {
                        if layout.offset != .zero || dragOrigin != nil {
                            Text("X \(Int(layout.offset.width))   Y \(Int(layout.offset.height))")
                                .font(.system(.caption, design: .monospaced))
                        } else if positioning {
                            Text("Arrows to move  ·  ⇧ for 10 px")
                        } else {
                            Label("Drag to position", systemImage: "hand.draw")
                        }
                    }
                    .fixedSize()
                    Color.clear.frame(width: 0)
                }
                Button {
                    settings.offset = .zero
                } label: {
                    Label("Recenter", systemImage: "scope")
                }
                .buttonStyle(.plain)
                .foregroundStyle(mint)
                .keyboardShortcut("0", modifiers: [.command, .option])
                .help("Recenter the screenshot (⌥⌘0)")
                .disabled(layout.offset == .zero)
            }
            .font(.caption)
            .foregroundStyle(Color(cgColor: Palette.color(0xF4F6F8)).opacity(0.8))
            .padding(.horizontal, 16)
            .frame(height: 36)
            .background(Color(cgColor: Palette.color(0x14171C)))
        }

        @ViewBuilder private var fineAdjustments: some View {
            GridRow {
                Metric("Shadow blur", $settings.softness, 0...max(160, defaults.softness * 2))
                Metric("Distance", $settings.distance, -128...128)
            }
            .disabled(!settings.shadow)
            GridRow {
                Metric("X offset", $settings.offset.width, layout.xRange)
                Metric("Y offset", $settings.offset.height, layout.yRange)
            }
        }

        private var mode: Binding<Mode> {
            Binding(
                get: { Mode(settings.fill) },
                set: { mode in
                    switch mode {
                    case .solid: settings.fill = .solid
                    case .gradient: settings.fill = gradient
                    case .image:
                        if settings.imageURL == nil { chooseImage() } else { settings.fill = .image }
                    }
                })
        }

        private var fillControls: some View {
            VStack(spacing: 14) {
                Picker("Background", selection: mode) {
                    ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                if settings.fill == .image {
                    HStack {
                        Button("Choose Image…", action: chooseImage)
                        Text(settings.imageURL?.lastPathComponent ?? "No image")
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                    }
                    Metric("Image blur", $settings.imageBlur, 0...160)
                } else {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 6), spacing: 10)
                    {
                        ForEach(Palette.samples.indices, id: \.self) { swatch($0) }
                    }
                    if settings.fill != .solid {
                        HStack(spacing: 8) {
                            Picker("Gradient style", selection: $settings.fill) {
                                ForEach([Fill.mesh, .radial, .vertical, .diagonal], id: \.self) {
                                    Text($0.rawValue + " gradient").tag($0)
                                }
                            }
                            .labelsHidden()
                            Button {
                                settings.palette = settings.palette.flipped
                            } label: {
                                Label("Reverse colors", systemImage: "arrow.left.arrow.right").labelStyle(.iconOnly)
                            }
                            .help("Reverse colors")
                            if settings.fill == .mesh {
                                Button {
                                    settings.palette = settings.palette.clockwise
                                } label: {
                                    Label("Rotate colors clockwise", systemImage: "rotate.right").labelStyle(
                                        .iconOnly)
                                }
                                .help("Rotate colors clockwise")
                            }
                        }
                    }
                    colorWells
                }
            }
        }

        private var colorWells: some View {
            HStack(spacing: 4) {
                let mesh = settings.fill == .mesh
                Text(settings.fill == .solid ? "Color" : "Colors").font(.callout)
                Spacer(minLength: 4)
                colorWell(mesh ? "Top left" : "Start", $settings.palette.start)
                if settings.fill.colorCount > 1 {
                    colorWell(mesh ? "Top right" : "End", $settings.palette.end)
                }
                if mesh {
                    colorWell("Bottom left", $settings.palette.lowerLeft)
                    colorWell("Bottom right", $settings.palette.lowerRight)
                }
            }
        }

        private static let textures = Palette.samples.map { $0.palette.mesh(side: 24) }

        private func swatch(_ index: Int) -> some View {
            let sample = Palette.samples[index]
            let palette = sample.palette
            let start = Color(cgColor: Palette.color(palette.start))
            let end = Color(cgColor: Palette.color(palette.end))
            let selected = settings.palette == palette
            let hovered = hoveredSample == index
            let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
            return Button {
                settings.palette = palette
            } label: {
                Group {
                    if settings.fill == .mesh, let texture = Self.textures[index] {
                        Image(decorative: texture, scale: 1).resizable()
                    } else if settings.fill == .radial {
                        RadialGradient(colors: [start, end], center: .center, startRadius: 0, endRadius: 27)
                    } else if settings.fill == .solid {
                        start
                    } else {
                        LinearGradient(
                            colors: [start, end],
                            startPoint: settings.fill == .vertical ? .top : .topLeading,
                            endPoint: settings.fill == .vertical ? .bottom : .bottomTrailing)
                    }
                }
                .aspectRatio(1, contentMode: .fit)
                .clipShape(shape)
                .overlay(shape.strokeBorder(.primary.opacity(0.18), lineWidth: 1))
                .overlay {
                    if selected || hovered {
                        shape.inset(by: -2.5)
                            .stroke(
                                selected ? Color.accentColor : .secondary.opacity(0.6), lineWidth: selected ? 2 : 1)
                    }
                }
                .scaleEffect(hovered ? 1.04 : 1)
                .animation(.easeOut(duration: 0.1), value: hovered)
            }
            .buttonStyle(.plain)
            .onHover { inside in
                if inside { hoveredSample = index } else if hovered { hoveredSample = nil }
            }
            .help(sample.name)
            .accessibilityLabel(sample.name)
            .accessibilityAddTraits(selected ? .isSelected : [])
        }

        private func colorWell(_ title: String, _ rgb: Binding<UInt32>) -> some View {
            let color = Binding<Color>(
                get: { Color(cgColor: Palette.color(rgb.wrappedValue)) },
                set: { value in
                    guard let color = NSColor(value).usingColorSpace(.sRGB) else { return }
                    func byte(_ channel: CGFloat) -> UInt32 { UInt32((min(1, max(0, channel)) * 255).rounded()) }
                    rgb.wrappedValue =
                        byte(color.redComponent) << 16 | byte(color.greenComponent) << 8
                        | byte(color.blueComponent)
                })
            return ColorPicker(title, selection: color, supportsOpacity: false)
                .labelsHidden()
                .help(title)
        }

        private func chooseImage() {
            guard let window = session.window else { return }
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.image]
            panel.prompt = "Choose"
            panel.beginSheetModal(for: window) { response in
                guard response == .OK, let url = panel.url else { return }
                if settings.fill == .image, settings.imageURL == url, previewError != nil {
                    session.updates.continuation.yield(background)
                }
                settings.imageURL = url
                settings.fill = .image
            }
        }

        private var footer: some View {
            HStack(spacing: 10) {
                if applying {
                    ProgressView().controlSize(.small)
                    Text("Rendering…").font(.callout).foregroundStyle(.secondary)
                } else {
                    Button("Reset") { settings = defaults }
                        .disabled(settings == defaults)
                }
                Spacer(minLength: 0)
                Button("Cancel") {
                    export?.cancel()
                    session.finish()
                }
                .keyboardShortcut(.cancelAction)
                Button("Apply", action: apply)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canApply)
            }
            .padding(.horizontal, 16)
            .frame(height: 52)
        }

        private var savePopover: some View {
            let name = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
            let index = presets.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            return VStack(alignment: .leading, spacing: 12) {
                Text("Save Preset").font(.headline)
                TextField("Preset name", text: $presetName).focused($naming)
                if settings.fill == .image {
                    Text("Keep the background image at its current location.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { saving = false }.keyboardShortcut(.cancelAction)
                    Button(index == nil ? "Save" : "Replace") {
                        var updated = presets
                        let preset = Preset(name: name, settings: settings)
                        if let index { updated[index] = preset } else { updated.append(preset) }
                        saving = false
                        store(updated)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.isEmpty)
                }
            }
            .padding(16)
            .frame(width: 290)
            .onAppear { naming = true }
        }

        private func store(_ updated: [Preset]) {
            do {
                try Preset.save(updated)
                presets = updated
            } catch { self.error = error.localizedDescription }
        }

        private var canApply: Bool {
            !applying && layout.canExport && foreground != nil && renderedBackground == background
                && previewError == nil
        }

        private func apply() {
            guard canApply else { return }
            export = Task { [settings] in
                defer { export = nil }
                do {
                    let image = try await session.renderer.render(settings)
                    try Task.checkCancellation()
                    session.finish(image)
                } catch is CancellationError {
                    return
                } catch { self.error = error.localizedDescription }
            }
        }
    }
}
