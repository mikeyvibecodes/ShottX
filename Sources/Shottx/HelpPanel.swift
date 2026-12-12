import AppKit
import SwiftUI

@MainActor
enum HelpPanel {
    private static let window: NSWindow = {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = "Shottx Shortcuts & Help"
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 580, height: 356)
        window.center()
        return window
    }()

    static func show() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        if !window.isVisible {
            let host = NSHostingView(rootView: HelpBrowser { window.performClose(nil) })
            host.sizingOptions = []
            window.contentView = host
        }
        NSApp.activate()
        DisplayPlacement.present(window)
    }
}

private enum HelpTopic: String, CaseIterable {
    case global = "Global", capture = "Capture", editor = "Editor", tools = "Tools"
    case selection = "Selection", pins = "Pins", library = "Library", privacy = "Privacy"
}

private struct HelpEntry: Identifiable {
    let title: String
    let keys: [String]
    let detail: String?
    var id: String { title }

    init(_ title: String, _ keys: String...) {
        self.title = title
        self.keys = keys
        detail = nil
    }

    init(_ title: String, detail: String) {
        self.title = title
        self.detail = detail
        keys = []
    }

    static func spoken(_ text: String) -> String {
        text.replacingOccurrences(of: "⌘", with: "Command ")
            .replacingOccurrences(of: "⌥", with: "Option ")
            .replacingOccurrences(of: "⇧", with: "Shift ")
            .replacingOccurrences(of: "⌃", with: "Control ")
            .replacingOccurrences(of: "↩", with: "Return")
            .replacingOccurrences(of: "⌤", with: "Return")
            .replacingOccurrences(of: "⇥", with: "Tab")
            .replacingOccurrences(of: "⎋", with: "Esc")
    }
}

private struct HelpGroup: Identifiable {
    let topic: HelpTopic
    let title: String
    let symbol: String
    let settingsTab: String?
    var entries: [HelpEntry]
    var id: String { title }

    init(
        _ topic: HelpTopic, _ title: String, _ symbol: String, _ entries: [HelpEntry],
        settingsTab: String? = nil
    ) {
        self.topic = topic
        self.title = title
        self.symbol = symbol
        self.settingsTab = settingsTab
        self.entries = entries
    }

    @MainActor
    static func guide(_ hotkeys: Hotkeys) -> [Self] {
        func global(_ id: String, _ title: String) -> HelpEntry {
            HelpEntry(title, hotkeys.label(id))
        }
        let tools = Tool.allCases.compactMap { tool -> HelpEntry? in
            guard !tool.key.isEmpty else { return nil }
            return HelpEntry(tool.label, tool.key.uppercased())
        }
        return [
            Self(
                .global, "Screen capture", "viewfinder",
                [
                    .init(
                        "Three global shortcuts by default",
                        detail: "Full screen, area and text/QR are preset. Choose Edit Hotkeys to assign more."
                    ),
                    global("full", "Full screen"), global("area", "Capture area"),
                    global("ocr", "Recognize text or QR code (OCR)"),
                    global("window", "Select a window"), global("active", "Active window"),
                    global("repeat", "Repeat last area"), global("delay", "Delayed capture"),
                ]),
            Self(
                .global, "Scrolling capture", "arrow.up.and.down.square",
                [
                    global("scroll", "Scroll down"), global("up", "Scroll up"),
                    global("manual", "Scroll manually"),
                ]),
            Self(
                .global, "Workspace", "macwindow.on.rectangle",
                [
                    global("show", "Open last capture"), global("clipboard", "Open from clipboard"),
                    global("append", "Add capture beside the current image"), global("library", "Open library"),
                    .init(
                        "More in the menu bar",
                        detail: "Choose Shottx → More for window captures, delays, files, clipboard and history."
                    ),
                ]),
            Self(
                .capture, "Capture palette", "square.grid.2x2",
                [
                    .init("Start an area capture", "Return"), .init("Open image", "⌘O"),
                    .init("Open from clipboard", "⌘V"), .init("Open settings", "⌘,"),
                ]),
            Self(
                .capture, "While selecting an area", "rectangle.dashed",
                [
                    .init("Set the first corner, then confirm the second", "Return"),
                    .init("Nudge the crosshair one pixel", "Arrows", "WASD"),
                    .init("Slow the pointer", "Hold ⌘"), .init("Drag a square", "⇧Drag"),
                    .init("Switch to window or legacy before dragging", "Space", "Space twice"),
                    .init("Move the area while dragging", "Hold Space"),
                    .init("Toggle the magnifying lens", "L"), .init("Inspect at 10×", "Hold Z"),
                    .init("Cancel capture", "Esc", "Right-click"),
                ]),
            Self(
                .capture, "During scrolling capture", "scroll",
                [
                    .init("Keep the stitched portion", "Return", "Esc"), .init("Discard the capture", "Cancel"),
                ]),
            Self(
                .editor, "Inline text", "textformat",
                [
                    .init("Add text to the screenshot", "\(Tool.text.key.uppercased()) then click and type"),
                    .init("Move text while typing", "Drag the dotted grip"),
                    .init("Commit text", "Return", "⌘Return"),
                    .init("Start a new line", "⇧Return", "⌥Return"),
                    .init("Insert the color sampled where you clicked", "Tab"),
                    .init("Cancel the edit", "Esc"),
                ]),
            Self(
                .editor, "Edit annotations", "hand.point.up.left",
                [
                    .init(
                        "Move the controls",
                        detail:
                            "Use the up or down arrow at the end of the controls to uncover the image underneath."
                    ),
                    .init(
                        "Live thickness & opacity",
                        detail:
                            "Drag the tapered slider for stroke width or text size. Click the chevron for opacity. Both update the selected mark as you drag."
                    ),
                    .init("Move placed marks such as text and arrows", "Drag"),
                    .init("Edit text or a counter", "Double-click"),
                    .init("Resize a shape by its handles", "Drag"),
                    .init("Bend an arrow", "Drag the middle handle"),
                    .init("Duplicate an annotation", "⌥Drag"),
                    .init("Move without snapping", "⌃Drag"),
                    .init("Cancel a drag", "Esc"),
                    .init("Delete the selected annotation", "Delete"),
                ]),
            Self(
                .editor, "Toolbar & menus", "ellipsis.circle",
                [
                    .init(
                        "More tools (…)",
                        detail:
                            "The overflow menu lists hidden tools and tools that don’t fit. Choose Customize Toolbar… to show, hide or reorder tools and actions."
                    ),
                    .init("Open the canvas menu", "Right-click"),
                    .init("Export a PNG to Finder or another app", "Drag the document icon"),
                ]),
            Self(
                .editor, "Clipboard", "clipboard",
                [
                    .init("Copy selected annotation, area or image", "⌘C"),
                    .init("Toolbar Copy", detail: "Copy the selected area or the annotated screenshot."),
                    .init("Copy entire image even with a selection", "⇧⌘C"),
                    .init("Cut a selected mark or area", "⌘X"),
                    .init("Paste editable marks, text or an image overlay", "⌘V"),
                    .init("Open image from clipboard as a new document", "⇧⌘V"),
                    .init("Duplicate a selected mark or area", "⌘D"),
                ]),
            Self(
                .editor, "Image actions", "square.and.arrow.up",
                [
                    .init("Open image…", "⇧⌘O"), .init("Open backdrop", "K"),
                    .init("Save", "⌘S"), .init("Save as…", "⇧⌘S"),
                    .init("Pin to screen", "⌘P"), .init("Print…", "⇧⌘P"),
                    .init("Upload", "⌘E", "F2"), .init("Recognize text or QR code (OCR)", "⌘O", "X"),
                    .init("Undo", "⌘Z"), .init("Redo", "⇧⌘Z"),
                    .init("Rasterize image and clear undo history…", "⇧⌘R"),
                    .init("Merge layers and keep undo history", detail: "Choose Edit → Merge Layers."),
                ]),
            Self(
                .editor, "Zoom & pan", "plus.magnifyingglass",
                [
                    .init("Actual size", "⌘0"), .init("Zoom to fit", "⌘1"),
                    .init("Zoom to selection", "⌘2"), .init("Zoom in or out", "⌘+", "⌘−"),
                    .init("Zoom at the pointer", "⌘Scroll", "Z + click", "⌥Z + click"),
                    .init("Zoom continuously", "Z + drag"),
                    .init("Pan", "Space + drag", "Right-drag"),
                ]),
            Self(.tools, "Toolbar keys without an area selected", "pencil.and.outline", tools),
            Self(
                .tools, "Drawing & styles", "scribble",
                [
                    .init("Reposition a shape while drawing", "Hold Space"),
                    .init("Constrain a shape or angle", "⇧Drag"),
                    .init("Reverse an arrow as you finish drawing", "Hold ⌘"),
                    .init("Cycle styles on the canvas", "⌘Return"),
                    .init("Resketch a selected rectangle or oval", "⌘R"),
                    .init("Adjust selected freehand stroke smoothing", "⌥↑", "⌥↓"),
                    .init("Renumber a selected counter", "Type 0–99"),
                    .init("Set selected spotlight or overlay opacity", "1–9 for 10–90%", "0 for 100%"),
                    .init("Return to Select", "Esc"),
                ]),
            Self(
                .selection, "With the Select tool (\(Tool.select.key.uppercased()))", "cursorarrow",
                [
                    .init("Select all", "⌘A"),
                    .init("Select an area", "Drag"),
                    .init("Fit the area to content as you drag", "⌥Drag"),
                    .init("Fit one edge to content", "Click the edge"),
                    .init("Select a region of similar color", "⌘Click"),
                    .init("Move a pasted overlay or redaction", "Drag"),
                    .init("Move the selection", "Arrows"), .init("Resize the selection", "⌘Arrows"),
                    .init("Move in 10-pixel steps", "⇧Arrows"), .init("Deselect", "Esc"),
                ]),
            Self(
                .selection, "With an area selected", "crop",
                [
                    .init("Crop to area", "Return"), .init("Trim selection to content", "A"),
                    .init("Imprint dimensions", detail: "Click Size to add a label with the selection dimensions."),
                    .init("Text / QR in the selection", "X", "⌘O"),
                    .init("Shrink or expand the area", "[", "]"), .init("Blur the area", "B"),
                    .init("Erase the area", "Delete"), .init("Copy average color", "C"),
                    .init("Inspect the first or opposite corner", "Q", "W"),
                ]),
            Self(
                .selection, "Color, rulers & guides", "ruler",
                [
                    .init("Copy color under the pointer", "Tab"), .init("Copy darkest nearby color", "⇧Tab"),
                    .init("Switch between pixels and points", "P"),
                    .init("Measure width or height, then click to place", "Hold 1", "Hold 2"),
                    .init("Tune measurement tolerance", "Scroll while measuring"),
                    .init("Place a vertical or horizontal guide", "⌥S + click", "⌥D + click"),
                ]),
            Self(
                .pins, "Pins & thumbnail previews", "pin",
                [
                    .init("Edit", "Return"), .init("Copy", "⌘C"), .init("Save", "⌘S"),
                    .init("Save as…", "⇧⌘S"), .init("Recognize text (OCR)", "⌘O", "⌘T"),
                    .init("Upload", "⌘E", "⌘U"), .init("Move", "Arrows"), .init("Close", "Esc", "⌘W"),
                ]),
            Self(
                .pins, "Thumbnail only", "photo",
                [
                    .init("Pin to screen", "⌘P"), .init("Open in editor", "Space"),
                    .init("Export PNG", "Drag"),
                ]),
            Self(
                .pins, "Pinned image only", "pin.fill",
                [
                    .init("Collapse or expand", "Space", "Double-click"),
                    .init("Zoom in or out", "⌘+", "⌘−", "Scroll"), .init("Reset zoom", "⌘0"),
                    .init("Adjust opacity", "⌘[", "⌘]", "⌥Scroll"), .init("Export PNG", "⌥Drag"),
                ]),
            Self(
                .library, "Saved images", "photo.stack",
                [
                    .init("Search the library", "⌘F"), .init("Navigate images", "Arrows"),
                    .init("Open selected image", "Return", "⌘O"), .init("Reveal in Finder", "⇧⌘R"),
                    .init("Move to Trash…", "⌘Delete"),
                ]),
            Self(
                .privacy, "Permissions", "hand.raised",
                [
                    .init(
                        "Screen Recording",
                        detail:
                            "In Shottx Settings → General, request access to capture screens and windows. Allow Shottx in System Settings → Privacy & Security when prompted."
                    ),
                    .init(
                        "Accessibility",
                        detail:
                            "Request Accessibility in General for automatic scrolling. With Manual Scrolling, you scroll the page yourself."
                    ),
                ], settingsTab: "general"),
            Self(
                .privacy, "Before you share", "lock.shield",
                [
                    .init(
                        "Erase or blur?",
                        detail:
                            "Blur pixelates the area and can leave details recognizable. For sensitive content, use Erase over the whole area. It fills the region with colors sampled from its edges."
                    ),
                    .init(
                        "Check the exported image",
                        detail: "Text-only modes can miss words. Zoom in and check the result before sending it."),
                    .init(
                        "Editable history",
                        detail:
                            "History can keep the original image beneath a redaction. In Settings → Advanced, use Clear History to remove past captures and set the history limit to 0 to stop keeping new ones."
                    ),
                ], settingsTab: "advanced"),
        ]
    }
}

@MainActor
private struct HelpBrowser: View {
    @ObservedObject private var hotkeys = Hotkeys.shared
    let close: () -> Void

    var body: some View {
        // Resolve keyboard layouts when bindings change, independently of search keystrokes.
        HelpContents(groups: HelpGroup.guide(hotkeys), close: close)
    }
}

@MainActor
private struct HelpContents: View {
    let groups: [HelpGroup]
    let close: () -> Void
    @State private var topic = HelpTopic.editor
    @State private var query = ""
    @FocusState private var searching: Bool

    private var terms: [String] {
        let aliases = [
            "cmd": "command", "opt": "option", "alt": "option",
            "ctrl": "control", "escape": "esc", "enter": "return",
            "newline": "new line", "dragging": "drag", "colour": "color",
            "transparency": "opacity", "weight": "thickness", "pen": "freehand",
            "append": "add capture", "defaults": "default", "navbar": "toolbar",
        ]
        let text = HelpEntry.spoken(query).lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "−", with: "-")
            .replacingOccurrences(of: "text / qr", with: "text qr")
            .replacingOccurrences(of: "copy all", with: "copy entire")
            .replacingOccurrences(of: "line break", with: "new line")
            .replacingOccurrences(of: "font size", with: "text size")
        var words =
            text
            .split { $0.isWhitespace || $0 == "+" || $0 == "-" }
            .map { aliases[String($0)] ?? String($0) }
        // A trailing + or - is the zoom key, not a separator between keys.
        if let last = text.last, last == "+" || last == "-" { words.append(String(last)) }
        return words
    }

    private func results(for words: [String]) -> [HelpGroup] {
        guard !words.isEmpty else { return groups.filter { $0.topic == topic } }
        let modifiers: Set<String> = ["command", "option", "control", "shift"]
        let requested = modifiers.intersection(words)
        // Treat the “a” in “move a mark” as an article.
        let article = requested.isEmpty && words.first != "a" && words.last != "a"
        let singleKeys = words.filter { $0.count == 1 && !(article && $0 == "a") }
        let phrases = words.filter { $0.count > 1 }
        return groups.compactMap { group in
            var match = group
            match.entries = group.entries.filter { entry in
                let text = [group.topic.rawValue, group.title, entry.title, entry.detail ?? ""]
                    .joined(separator: " ").lowercased()
                let remaining = phrases.filter { !text.contains($0) }
                if remaining.isEmpty && singleKeys.isEmpty && requested.isEmpty { return true }
                // Match a chord within one alternative. ⌘P and ⇧⌘P do different things.
                return entry.keys.contains { shortcut in
                    let key =
                        shortcut.isEmpty
                        ? "inactive"
                        : HelpEntry.spoken(shortcut).lowercased().replacingOccurrences(of: "−", with: "-")
                    let parts = Set(key.split(separator: " ").map(String.init))
                    return (requested.isEmpty || modifiers.intersection(parts) == requested)
                        && singleKeys.allSatisfy { matchesKey($0, in: parts) }
                        && remaining.allSatisfy { key.contains($0) }
                }
            }
            return match.entries.isEmpty ? nil : match
        }
    }

    private func matchesKey(_ key: String, in parts: Set<String>) -> Bool {
        if parts.contains(key) { return true }
        // Counters and opacity controls show a range instead of ten individual keys.
        guard let digit = Int(key) else { return false }
        return parts.contains { part in
            let bounds = part.split(separator: "–")
            guard bounds.count == 2, let low = Int(bounds[0]), let high = Int(bounds[1]) else { return false }
            return low <= digit && digit <= high
        }
    }

    var body: some View {
        let words = terms
        let visible = results(for: words)
        VStack(spacing: 0) {
            VStack(spacing: 12) {
                searchField
                if words.isEmpty {
                    Picker("Topic", selection: $topic) {
                        ForEach(HelpTopic.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                } else {
                    let count = visible.reduce(0) { $0 + $1.entries.count }
                    Text(count == 1 ? "1 match across all topics" : "\(count) matches across all topics")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                }
            }
            .padding(16)
            Divider()
            if visible.isEmpty {
                ContentUnavailableView(
                    "No matches", systemImage: "magnifyingglass",
                    description: Text("Try a tool, a key combination or a topic."))
            } else {
                ScrollView {
                    VStack(spacing: 16) {
                        ForEach(visible) { group in
                            section(group, showTopic: !words.isEmpty)
                        }
                    }
                    .padding(.horizontal, 22)
                    .padding(.vertical, 16)
                }
                .id(topic.rawValue + query)
                .background(Color(nsColor: .textBackgroundColor))
            }
            Divider()
            HStack(spacing: 14) {
                Text("⌘ Command")
                Text("⌥ Option")
                Text("⌃ Control")
                Text("⇧ Shift")
                Spacer()
                Button("Edit Hotkeys…") { Preferences.show(tab: "hotkeys") }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
        }
        .background(.bar)
        .onAppear { searching = true }
        .onExitCommand {
            if query.isEmpty { close() } else { query = "" }
        }
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Button("Search all topics", systemImage: "magnifyingglass") { searching = true }
                .keyboardShortcut("f")
            TextField("Search shortcuts and help", text: $query)
                .textFieldStyle(.plain)
                .focused($searching)
            if query.isEmpty {
                Text("⌘F").font(.callout).foregroundStyle(.secondary)
            } else {
                Button("Clear search", systemImage: "xmark.circle.fill") {
                    query = ""
                    searching = true
                }
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .padding(.horizontal, 9)
        .frame(height: 30)
        .background(.background, in: .rect(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(
                    searching ? Color.accentColor : Color.secondary.opacity(0.3),
                    lineWidth: searching ? 2 : 1)
        }
    }

    private func section(_ group: HelpGroup, showTopic: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: group.symbol).foregroundStyle(Color.accentColor)
                    .frame(width: 18).accessibilityHidden(true)
                Text(showTopic ? "\(group.topic.rawValue)  ›  \(group.title)" : group.title)
                    .font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if let tab = group.settingsTab {
                    Button("\(tab.capitalized) Settings…") { Preferences.show(tab: tab) }
                        .buttonStyle(.link)
                }
            }
            Divider()
            ForEach(group.entries) { entry in
                if let detail = entry.detail {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.title).fontWeight(.medium)
                        Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 6)
                    .textSelection(.enabled)
                } else {
                    HStack(spacing: 6) {
                        Text(entry.title)
                        Spacer(minLength: 8)
                        ForEach(entry.keys, id: \.self) { key in
                            if key.isEmpty {
                                Text("Inactive").font(.callout).foregroundStyle(.secondary)
                            } else {
                                Text(key)
                                    .font(.system(size: 12, weight: .medium))
                                    .tracking(0.5)
                                    .padding(.horizontal, 7)
                                    .frame(minWidth: 24, minHeight: 21)
                                    .background(.quaternary, in: .rect(cornerRadius: 5))
                                    .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(.quaternary) }
                                    .fixedSize()
                                    .accessibilityLabel(HelpEntry.spoken(key))
                            }
                        }
                    }
                    .frame(minHeight: 22)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}
