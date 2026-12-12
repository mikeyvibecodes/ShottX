import AppKit
import SwiftUI

@MainActor
final class Palette {
    private let panel = CapturePanel(
        contentRect: .zero, styleMask: [.borderless],
        backing: .buffered, defer: true)

    init() {
        panel.title = "Shottx"
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    }

    func show(
        labels: [String: String], hasRecent: Bool, action: @escaping (String) -> Void,
        drop: @escaping (URL) -> Void
    ) {
        let controls = PaletteControls(hasRecent: hasRecent) { [weak self] id in
            self?.hide()
            action(id)
        }
        panel.controls = controls
        let content = CapturePalette(
            labels: labels, controls: controls,
            drop: { [weak self] url in
                self?.hide()
                drop(url)
            }, dismiss: { [weak self] in self?.hide() })
        let host = NSHostingView(rootView: content)
        let firstShow = panel.contentView == nil || panel.frame.isEmpty
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        DisplayPlacement.center(panel, force: firstShow)
        DisplayPlacement.present(panel)
        NSApp.activate(ignoringOtherApps: true)
        // A launch from a global shortcut can finish activation on the next run-loop turn.
        DispatchQueue.main.async { [weak panel] in
            guard let panel, panel.isVisible, !panel.isKeyWindow else { return }
            panel.makeKeyAndOrderFront(nil)
        }
    }

    func hide() {
        panel.orderOut(nil)
    }
}

private final class CapturePanel: NSWindow {
    weak var controls: PaletteControls?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func cancelOperation(_ sender: Any?) { orderOut(sender) }
    override func performClose(_ sender: Any?) { orderOut(sender) }

    // A borderless hosting view may have no focused button when opened by a global hotkey.
    override func sendEvent(_ event: NSEvent) {
        guard event.type == .keyDown, attachedSheet == nil, let controls,
            event.modifierFlags.isDisjoint(with: [.command, .option, .control]),
            !event.modifierFlags.contains(.shift) || event.keyCode == 48
        else {
            super.sendEvent(event)
            return
        }
        if event.keyCode == 53 {
            cancelOperation(nil)
        } else if !controls.handleKey(
            event.keyCode, text: event.charactersIgnoringModifiers, repeatKey: event.isARepeat)
        {
            super.sendEvent(event)
        }
    }
}

private struct CaptureMode: Identifiable {
    let id: String
    let title: String
    let symbol: String
    let key: Character

    static let all = [
        CaptureMode(id: "full", title: "Capture Screen", symbol: "display", key: "f"),
        CaptureMode(id: "window", title: "Select Window", symbol: "macwindow", key: "w"),
        CaptureMode(id: "scroll", title: "Scrolling Capture", symbol: "chevron.down.2", key: "s"),
        CaptureMode(id: "ocr", title: "Recognize Text or QR", symbol: "text.viewfinder", key: "t"),
    ]
}

@MainActor
private final class PaletteControls: ObservableObject {
    @Published private(set) var selection: String?
    @Published var targeting = false
    let hasRecent: Bool
    let action: (String) -> Void
    private let order: [String]

    init(hasRecent: Bool, action: @escaping (String) -> Void) {
        self.hasRecent = hasRecent
        self.action = action
        order =
            ["area"] + CaptureMode.all.map(\.id) + ["file", "clipboard", "library"] + (hasRecent ? ["show"] : [])
    }

    func handleKey(_ code: UInt16, text: String?, repeatKey: Bool) -> Bool {
        if targeting { return true }
        let id: String?
        switch code {
        case 123...126:
            let step = code == 123 || code == 126 ? -1 : 1
            let index = selection.flatMap { order.firstIndex(of: $0) } ?? 0
            selection = order[(index + step + order.count) % order.count]
            return true
        case 36, 76: id = selection ?? "area"
        case 49: id = selection
        case 48:  // Let AppKit handle Tab and Shift-Tab without leaving a second selection.
            selection = nil
            return false
        default:
            id = CaptureMode.all.first { String($0.key) == text?.lowercased() }?.id
        }
        guard let id else { return false }
        if !repeatKey { action(id) }
        return true
    }
}

private enum PaletteColor {
    static let surface = Color(nsColor: .controlBackgroundColor)
    static let chrome = Color(nsColor: .windowBackgroundColor)
    static let secondary = Color.primary.opacity(0.72)
    static let mint = Color(red: 79 / 255, green: 226 / 255, blue: 187 / 255)
    static let ink = Color(red: 8 / 255, green: 40 / 255, blue: 36 / 255)
    static let accent = Color(
        nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor(red: 0.31, green: 0.89, blue: 0.73, alpha: 1)
                : NSColor(red: 0, green: 0.40, blue: 0.33, alpha: 1)
        })
}

private struct CapturePalette: View {
    let labels: [String: String]
    @ObservedObject var controls: PaletteControls
    let drop: (URL) -> Void
    let dismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            VStack(spacing: 0) {
                captureArea.padding(.bottom, 8)
                ForEach(CaptureMode.all) { mode($0) }
                imports.padding(.top, 10)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 16)
            footer
        }
        .frame(width: 364)
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(.primary)
        .buttonStyle(PaletteButton())
        .tint(PaletteColor.accent)
        .background(PaletteColor.surface)
        .overlay {
            if controls.targeting {
                VStack(spacing: 12) {
                    Image(systemName: "square.and.arrow.down").font(.system(size: 34))
                    Text("Drop Image to Open").font(.headline)
                }
                .foregroundStyle(PaletteColor.accent)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(PaletteColor.surface.opacity(0.96))
                .overlay {
                    RoundedRectangle(cornerRadius: 11)
                        .strokeBorder(PaletteColor.accent, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                        .padding(10)
                }
                .allowsHitTesting(false)
            }
        }
        .clipShape(.rect(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    controls.targeting ? PaletteColor.accent : .primary.opacity(0.18),
                    lineWidth: controls.targeting ? 2 : 1
                )
                .allowsHitTesting(false)
        }
        .dropDestination(for: URL.self) { urls, _ in
            controls.targeting = false
            guard let url = urls.first(where: \.isFileURL) else { return false }
            drop(url)
            return true
        } isTargeted: {
            controls.targeting = $0
        }
    }

    private var header: some View {
        HStack(spacing: 4) {
            Image(nsImage: ShottxMark.palette)
                .renderingMode(.template)
                .foregroundStyle(.primary)
                .padding(.trailing, 4)
                .help("Shottx menu bar icon")
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Shottx").font(.system(size: 16, weight: .semibold))
                Text("↑↓ Choose    ↩ Run    Esc Close")
                    .font(.system(size: 11))
                    .foregroundStyle(PaletteColor.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
                    .accessibilityLabel("Use arrow keys to choose, Return to run, and Escape to close.")
            }
            Spacer(minLength: 0)
            Menu {
                menuItem("repeat", "Repeat Last Area", "repeat")
                menuItem("active", "Capture Active Window", "macwindow")
                menuItem("delay", "Delayed Capture", "timer")
                Divider()
                menuItem("up", "Scroll Up", "arrow.up")
                menuItem("manual", "Manual Scrolling", "hand.draw")
                Divider()
                Button("Quit Shottx") { controls.action("quit") }.keyboardShortcut("q")
            } label: {
                Text("More").font(.system(size: 12, weight: .medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Repeat, active window, timer and scrolling options")
            Button {
                controls.action("settings")
            } label: {
                Image(systemName: "gearshape").font(.system(size: 15)).frame(width: 30, height: 30)
            }
            .accessibilityLabel("Settings")
            .help("Settings (⌘,) · Customize shortcuts in Hotkeys")
            .keyboardShortcut(",")
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
                    .frame(width: 30, height: 30)
            }
            .accessibilityLabel("Close Capture Palette")
            .help("Close (Esc or ⌘W)")
            .keyboardShortcut("w")
        }
        .padding(.leading, 18)
        .padding(.trailing, 12)
        .frame(height: 54)
    }

    private func menuItem(_ id: String, _ title: String, _ symbol: String) -> some View {
        Button {
            controls.action(id)
        } label: {
            Label(withShortcut(title, id), systemImage: symbol)
        }
    }

    private func withShortcut(_ title: String, _ id: String) -> String {
        guard let label = labels[id], !label.isEmpty else { return title }
        return title + "    " + label
    }

    private var captureArea: some View {
        Button {
            controls.action("area")
        } label: {
            HStack(spacing: 0) {
                SelectionDetail().frame(width: 76).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Capture Area").font(.system(size: 16, weight: .semibold))
                    Text(controls.hasRecent ? "Drag to select a region" : "Click, then drag to select")
                        .font(.system(size: 12))
                }
                .fixedSize()
                Spacer(minLength: 8)
                shortcut(
                    "area", primary: true,
                    fallback: controls.selection == nil || controls.selection == "area" ? "↩" : "")
            }
            .padding(.trailing, 12)
            .frame(height: 66)
            .foregroundStyle(PaletteColor.ink)
        }
        .buttonStyle(PaletteButton(primary: true, selected: controls.selection == "area"))
        .accessibilityLabel("Capture Area")
        .accessibilityHint("Drag to select a region on screen.")
        .help(withShortcut("Capture Area · Drag to select a region", "area"))
    }

    private func mode(_ mode: CaptureMode) -> some View {
        let local = String(mode.key).uppercased()
        return Button {
            controls.action(mode.id)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: mode.symbol).font(.system(size: 16))
                    .foregroundStyle(PaletteColor.secondary).frame(width: 22)
                    .accessibilityHidden(true)
                Text(mode.title).fixedSize()
                Spacer(minLength: 8)
                shortcut(mode.id, fallback: local)
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
        }
        .buttonStyle(PaletteButton(selected: controls.selection == mode.id))
        .help(withShortcut(mode.title + " (" + local + " in this palette)", mode.id))
    }

    @ViewBuilder
    private func shortcut(_ id: String, primary: Bool = false, fallback: String = "") -> some View {
        let label = labels[id].flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        if !label.isEmpty {
            let modifiers = label.prefix { "⌃⌥⇧⌘".contains($0) }
            let keys = modifiers.map(String.init) + [String(label.dropFirst(modifiers.count))]
            let color = primary ? PaletteColor.ink : PaletteColor.secondary
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 3) {
                    ForEach(keys.indices, id: \.self) { index in
                        Text(keys[index])
                            .padding(.horizontal, 4)
                            .frame(minWidth: 21, minHeight: 21)
                            .background(
                                primary ? .white.opacity(0.30) : Color.primary.opacity(0.065),
                                in: .rect(cornerRadius: 5)
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: 5)
                                    .strokeBorder(color.opacity(0.16))
                            }
                    }
                }
                .fixedSize()
                Text(label).minimumScaleFactor(0.8)
            }
            .font(.system(size: 12, weight: .medium))
            .lineLimit(1)
            .foregroundStyle(color)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
        }
    }

    private var imports: some View {
        HStack(spacing: 8) {
            Button {
                controls.action("file")
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "folder")
                    Text("Open Image…")
                    Text("or drop here").foregroundStyle(PaletteColor.secondary).fontWeight(.regular)
                    compactShortcut("⌘O")
                }
                .frame(maxWidth: .infinity, minHeight: 40)
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.primary.opacity(0.32), style: StrokeStyle(dash: [4, 3]))
                        .allowsHitTesting(false)
                }
            }
            .buttonStyle(PaletteButton(selected: controls.selection == "file"))
            .accessibilityLabel("Open Image")
            .help("Open an image (⌘O) or drop it anywhere on the palette")
            .keyboardShortcut("o")
            Button {
                controls.action("clipboard")
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "doc.on.clipboard")
                    Text("Paste")
                    compactShortcut("⌘V")
                }
                .frame(width: 108, height: 40)
                .background(Color.primary.opacity(0.065), in: .rect(cornerRadius: 8))
            }
            .buttonStyle(PaletteButton(selected: controls.selection == "clipboard"))
            .accessibilityLabel("Paste Image")
            .help(withShortcut("Open image from clipboard (⌘V)", "clipboard"))
            .keyboardShortcut("v")
        }
        .font(.system(size: 12, weight: .medium))
        .lineLimit(1)
    }

    private func compactShortcut(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(PaletteColor.secondary)
            .padding(.leading, 3)
            .accessibilityHidden(true)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            historyButton("library", "Library", "photo.stack")
                .help(withShortcut("Open Library", "library"))
            Spacer(minLength: 0)
            historyButton("show", "Open Last", "clock.arrow.circlepath")
                .disabled(!controls.hasRecent)
                .help(
                    controls.hasRecent ? withShortcut("Open the most recent capture", "show") : "No recent captures"
                )
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
        .background(PaletteColor.chrome)
        .overlay(alignment: .top) { Divider() }
    }

    private func historyButton(_ id: String, _ title: String, _ symbol: String) -> some View {
        Button {
            controls.action(id)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                Text(title).fixedSize()
                if let label = labels[id], !label.isEmpty {
                    compactShortcut(label).lineLimit(1).minimumScaleFactor(0.8)
                }
            }
            .padding(.horizontal, 10).frame(height: 32)
        }
        .buttonStyle(PaletteButton(selected: controls.selection == id))
    }
}

private struct PaletteButton: ButtonStyle {
    var primary = false
    var selected = false
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let pressed = enabled && configuration.isPressed
        let highlight = enabled && (hovered || selected)
        let shape = RoundedRectangle(cornerRadius: primary ? 11 : 8, style: .continuous)
        let accent = primary ? PaletteColor.ink : PaletteColor.accent
        return configuration.label
            .contentShape(Rectangle())
            .background {
                if primary { PaletteColor.mint }
                accent.opacity(pressed ? 0.24 : highlight ? 0.10 : 0)
            }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(
                    accent.opacity(selected ? 1 : highlight ? 0.35 : 0),
                    lineWidth: selected ? 2 : 1
                )
                .allowsHitTesting(false)
            }
            .opacity(enabled ? 1 : 0.46)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .onHover { hovered = $0 }
    }
}

private struct FocusBrackets: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let length = rect.height * 0.30
        for x in [rect.minX, rect.maxX] {
            for y in [rect.minY, rect.maxY] {
                let dx = x == rect.minX ? length : -length
                let dy = y == rect.minY ? length : -length
                path.move(to: CGPoint(x: x + dx, y: y))
                path.addLine(to: CGPoint(x: x + dx / 2, y: y))
                path.addQuadCurve(to: CGPoint(x: x, y: y + dy / 2), control: CGPoint(x: x, y: y))
                path.addLine(to: CGPoint(x: x, y: y + dy))
            }
        }
        return path
    }
}

private struct SelectionDetail: View {
    var body: some View {
        SwiftUI.Canvas { context, size in
            let ink = PaletteColor.ink
            let box = CGRect(x: 20, y: 19, width: 36, height: 28)
            for x in stride(from: 2, to: size.width, by: 6) {
                for y in stride(from: 3, to: size.height, by: 6) {
                    let dot = CGRect(x: x, y: y, width: 1.5, height: 1.5)
                    context.fill(Path(ellipseIn: dot), with: .color(ink.opacity(0.22 * (1 - x / size.width))))
                }
            }
            context.fill(Path(box), with: .color(.white.opacity(0.25)))
            context.stroke(Path(box), with: .color(ink.opacity(0.45)), style: StrokeStyle(dash: [2, 2]))
            context.stroke(
                FocusBrackets().path(in: box), with: .color(ink),
                style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
            var cross = Path()
            cross.move(to: CGPoint(x: 33, y: 33))
            cross.addLine(to: CGPoint(x: 43, y: 33))
            cross.move(to: CGPoint(x: 38, y: 28))
            cross.addLine(to: CGPoint(x: 38, y: 38))
            context.stroke(cross, with: .color(ink), style: StrokeStyle(lineWidth: 1.7, lineCap: .round))
            var cursor = Path()
            cursor.move(to: CGPoint(x: 50, y: 38))
            cursor.addLine(to: CGPoint(x: 65, y: 46))
            cursor.addLine(to: CGPoint(x: 58, y: 48))
            cursor.addLine(to: CGPoint(x: 54, y: 55))
            cursor.closeSubpath()
            context.stroke(cursor, with: .color(.white), style: StrokeStyle(lineWidth: 3, lineJoin: .round))
            context.fill(cursor, with: .color(ink))
        }
    }
}
