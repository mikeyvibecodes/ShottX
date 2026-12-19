import AppKit
@preconcurrency import ApplicationServices  // The AX prompt key is imported as a mutable C global.
import ServiceManagement
import SwiftUI
import Vision

enum AppVisibility {
    case automatic, menuBarOnly, dockOnly

    init(_ defaults: UserDefaults = .standard) {
        if defaults.bool(forKey: "menuBarOnly") {
            self = .menuBarOnly
        } else {
            self = defaults.bool(forKey: "hideIcon") ? .dockOnly : .automatic
        }
    }

    var showsMenuBarIcon: Bool { self != .dockOnly }

    func policy(editorOpen: Bool) -> NSApplication.ActivationPolicy {
        switch self {
        case .menuBarOnly: return .accessory
        case .dockOnly: return .regular
        case .automatic: return editorOpen ? .regular : .accessory
        }
    }

    @MainActor @discardableResult func apply(editorOpen: Bool) -> Bool {
        let target = policy(editorOpen: editorOpen)
        guard NSApp.activationPolicy() != target else { return false }
        return NSApp.setActivationPolicy(target)
    }
}

@MainActor
enum Preferences {
    private static var window: SettingsWindow?

    static func register() {
        UserDefaults.standard.register(defaults: [
            "afterEdit": true, "afterCopy": false, "afterSave": false,
            "afterPin": false, "afterThumbnail": false,
            "autoHide": true, "legacyArea": false, "lens": true, "cursor": false, "shadow": true,
            "windowBackground": "Transparent", "matteRGB": 0xFFFFFF, "delay": 3,
            "scrollLimit": 20_000, "scrollSpeed": 3, "reverseScroll": false,
            "language": "", "joinLines": false,
            "hideIcon": false, "menuBarOnly": false, "hideSplash": false, "onTop": false,
            "wheelZoom": true, "preferActual": false, "escCopy": false, "escSave": false,
            "links": false, "historyLimit": 6, "saveHistory": false, "confirmations": true, "fontName": "",
        ])
    }

    static func show(tab: String = "general", onClose: (() -> Void)? = nil) {
        let settings = window ?? SettingsWindow()
        window = settings
        if let onClose { settings.onClose = onClose }
        settings.select(SettingsTab(rawValue: tab.lowercased()) ?? .general)
        if settings.isMiniaturized { settings.deminiaturize(nil) }
        NSApp.activate()
        DisplayPlacement.present(settings)
    }

    static func hide() {
        window?.orderOut(nil)
    }
}

private enum SettingsTab: String, CaseIterable {
    case general, save, hotkeys, advanced, upload

    var identifier: NSToolbarItem.Identifier { .init(rawValue) }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .save: return "square.and.arrow.down"
        case .hotkeys: return "keyboard"
        case .advanced: return "slider.horizontal.3"
        case .upload: return "icloud.and.arrow.up"
        }
    }

    @MainActor @ViewBuilder var content: some View {
        switch self {
        case .general: GeneralSettings()
        case .save: SaveSettings()
        case .hotkeys: HotkeySettings()
        case .advanced: AdvancedSettings()
        case .upload: UploadSettings()
        }
    }
}

private final class SettingsWindow: NSWindow, NSToolbarDelegate {
    var onClose: (() -> Void)?
    private let tabs = SettingsTab.allCases.map(\.identifier)
    private var panes: [SettingsTab: NSView] = [:]

    convenience init() {
        let size = NSSize(width: 620, height: 500)
        self.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        title = "Shottx Settings"
        isReleasedWhenClosed = false
        tabbingMode = .disallowed
        toolbarStyle = .preference
        let bar = NSToolbar(identifier: "ShottxSettings")
        bar.delegate = self
        bar.displayMode = .iconAndLabel
        toolbar = bar
        setContentSize(size)
        center()
    }

    func select(_ tab: SettingsTab) {
        toolbar?.selectedItemIdentifier = tab.identifier
        // Keep unsaved form fields while switching panes. AppKit owns the window size.
        if panes[tab] == nil {
            let host = NSHostingView(rootView: tab.content)
            host.sizingOptions = []
            panes[tab] = host
        }
        if contentView !== panes[tab] { contentView = panes[tab] }

        // Keep the toolbar under the pointer while making room for the shortcut list.
        let display = isVisible ? screen : DisplayPlacement.destination
        let chrome = frame.height - contentLayoutRect.height
        let available = (display?.visibleFrame.height ?? 720) - chrome - 16
        let height = tab == .hotkeys ? min(626, max(500, available)) : 500
        let delta = height - contentLayoutRect.height
        if abs(delta) > 0.5 {
            var next = frame
            next.origin.y -= delta
            next.size.height += delta
            if let display { next.origin.y = max(next.minY, display.visibleFrame.minY) }
            setFrame(constrainFrameRect(next, to: display), display: isVisible)
        }
    }

    override func close() {
        super.close()
        contentView = nil
        panes.removeAll()
        let callback = onClose
        onClose = nil
        callback?()
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { tabs }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { tabs }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { tabs }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let tab = SettingsTab(rawValue: identifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = tab.rawValue.capitalized
        item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: item.label)
        item.target = self
        item.action = #selector(switchTab(_:))
        return item
    }

    @objc private func switchTab(_ item: NSToolbarItem) {
        if let tab = SettingsTab(rawValue: item.itemIdentifier.rawValue) { select(tab) }
    }

    // Menu bar apps can lack the standard Window and Edit menus.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard attachedSheet == nil, flags == .command else { return false }
        let key = event.charactersIgnoringModifiers?.lowercased()
        if key == "w" {
            performClose(nil)
            return true
        }
        guard let editor = firstResponder as? NSTextView else { return false }
        switch key {
        case "a": editor.selectAll(nil)
        case "c": editor.copy(nil)
        case "x": editor.cut(nil)
        case "v": editor.paste(nil)
        default: return false
        }
        return true
    }

    override func cancelOperation(_ sender: Any?) { performClose(sender) }
}

private struct GeneralSettings: View {
    @AppStorage("afterEdit") private var afterEdit = true
    @AppStorage("afterCopy") private var afterCopy = false
    @AppStorage("afterSave") private var afterSave = false
    @AppStorage("afterPin") private var afterPin = false
    @AppStorage("afterThumbnail") private var afterThumbnail = false
    @AppStorage("hideIcon") private var hideIcon = false
    @AppStorage("menuBarOnly") private var menuBarOnly = false
    @AppStorage("hideSplash") private var hideSplash = false
    @AppStorage("autoHide") private var autoHide = true
    @AppStorage("legacyArea") private var legacyArea = false
    @AppStorage("matteRGB") private var matteRGB = 0xFFFFFF
    @AppStorage("lens") private var lens = true
    @AppStorage("cursor") private var cursor = false
    @AppStorage("delay") private var delay = 3
    @AppStorage("shadow") private var shadow = true
    @AppStorage("windowBackground") private var windowBackground = "Transparent"

    private var matte: Binding<Color> {
        Binding(
            get: {
                func channel(_ shift: Int) -> Double { Double((matteRGB >> shift) & 255) / 255 }
                return Color(.sRGB, red: channel(16), green: channel(8), blue: channel(0))
            },
            set: { value in
                guard let color = NSColor(value).usingColorSpace(.sRGB) else { return }
                func byte(_ x: CGFloat) -> Int { Int((min(1, max(0, x)) * 255).rounded()) }
                matteRGB =
                    byte(color.redComponent) << 16 | byte(color.greenComponent) << 8 | byte(color.blueComponent)
            })
    }

    var body: some View {
        Form {
            Section("After capture") {
                HStack {
                    Toggle("Open editor", isOn: $afterEdit)
                    Spacer()
                    Toggle("Copy", isOn: $afterCopy)
                    Spacer()
                    Toggle("Save", isOn: $afterSave)
                    Spacer()
                    Toggle("Pin", isOn: $afterPin)
                    Spacer()
                    Toggle("Show thumbnail", isOn: $afterThumbnail)
                }
                .toggleStyle(.checkbox)
                Toggle("Dismiss the thumbnail when clicking elsewhere", isOn: $autoHide)
                    .disabled(!afterThumbnail)
            }

            Section("Permissions") {
                PermissionRow(
                    title: "Screen Recording", detail: "Capture your screen and windows.",
                    pane: "Privacy_ScreenCapture", check: CGPreflightScreenCaptureAccess,
                    request: CGRequestScreenCaptureAccess)
                PermissionRow(
                    title: "Accessibility", detail: "Scroll automatically during long captures.",
                    pane: "Privacy_Accessibility", check: AXIsProcessTrusted
                ) {
                    let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                    return AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
                }
            }

            Section("Startup and menu bar") {
                LoginItemRow()
                Toggle("Hide the capture palette at launch", isOn: $hideSplash)
                Toggle("Menu bar only (never show in Dock)", isOn: $menuBarOnly)
                    .help("Keep Shottx in the menu bar and out of the Dock and Command-Tab switcher while editing.")
                Toggle("Hide the menu bar icon", isOn: menuBarOnly ? .constant(false) : $hideIcon)
                    .disabled(menuBarOnly)
            }

            Section("Screen capture") {
                Toggle("Use live selection for Area Capture", isOn: $legacyArea)
                Toggle("Show a magnifier during frozen selection", isOn: $lens)
                Toggle("Include the pointer", isOn: $cursor)
                LabeledContent("Capture delay") {
                    Text("\(delay) s").monospacedDigit()
                    Stepper("Capture delay in seconds", value: $delay, in: 1...60).labelsHidden()
                }
            }

            Section("Window capture") {
                Toggle("Include window shadows", isOn: $shadow)
                Picker("Background", selection: $windowBackground) {
                    ForEach(["Transparent", "Wallpaper", "White", "Black", "Color"], id: \.self) { Text($0) }
                }
                if windowBackground == "Color" {
                    ColorPicker("Background color", selection: matte, supportsOpacity: false)
                }
            }
        }
        .formStyle(.grouped)
    }
}

private extension View {
    // Refresh after a trip to System Settings, without polling or prompting.
    func onSettingsActive(_ refresh: @escaping () -> Void) -> some View {
        onAppear(perform: refresh)
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) {
                if $0.object is SettingsWindow { refresh() }
            }
    }
}

private struct PermissionRow: View {
    let title: String
    let detail: String
    let pane: String
    let check: () -> Bool
    let request: () -> Bool
    @State private var allowed = false
    @State private var requested = false

    var body: some View {
        LabeledContent {
            if allowed {
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Text("Not granted").foregroundStyle(.secondary)
                Button(requested ? "Open Settings…" : "Request Access…") {
                    if requested {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")
                        {
                            NSWorkspace.shared.open(url)
                        }
                    } else {
                        requested = true
                        allowed = request()
                    }
                }
                .accessibilityLabel(requested ? "Open \(title) settings" : "Request \(title) access")
            }
        } label: {
            Text(title)
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
        .onSettingsActive { allowed = check() }
    }
}

private struct LoginItemRow: View {
    @State private var status: SMAppService.Status = .notRegistered
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if status == .requiresApproval {
                LabeledContent("Launch at login") {
                    Text("Approval required").foregroundStyle(.secondary)
                    Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                }
            } else {
                Toggle("Launch at login", isOn: Binding(get: { status == .enabled }, set: { setEnabled($0) }))
            }
            if let errorMessage {
                Text(errorMessage).font(.callout).foregroundStyle(.red)
            }
        }
        .onSettingsActive { status = SMAppService.mainApp.status }
    }

    private func setEnabled(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled { try service.register() } else { try service.unregister() }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        status = service.status
    }
}

private struct AdvancedSettings: View {
    @AppStorage("historyLimit") private var historyLimit = 6
    @AppStorage("saveHistory") private var saveHistory = false
    @AppStorage("onTop") private var onTop = false
    @AppStorage("wheelZoom") private var wheelZoom = true
    @AppStorage("preferActual") private var preferActual = false
    @AppStorage("escCopy") private var escCopy = false
    @AppStorage("escSave") private var escSave = false
    @AppStorage("confirmations") private var confirmations = true
    @AppStorage("fontName") private var fontName = ""
    @AppStorage("scrollLimit") private var scrollLimit = 20_000
    @AppStorage("scrollSpeed") private var scrollSpeed = 3
    @AppStorage("reverseScroll") private var reverseScroll = false
    @AppStorage("language") private var language = ""
    @AppStorage("joinLines") private var joinLines = false
    @AppStorage("links") private var links = false
    @State private var confirmClear = false

    var body: some View {
        Form {
            Section {
                Toggle("Keep history after quitting", isOn: $saveHistory).disabled(historyLimit == 0)
                LabeledContent("Recent captures to keep") {
                    Text(historyLimit == 0 ? "Off" : String(historyLimit)).monospacedDigit()
                    Stepper("History limit", value: $historyLimit, in: 0...HistoryLimits.entries).labelsHidden()
                    Button("Clear History…") { confirmClear = true }
                        .padding(.leading, 12)
                        .confirmationDialog("Clear all capture history?", isPresented: $confirmClear) {
                            Button("Clear History", role: .destructive) {
                                NotificationCenter.default.post(
                                    name: Notification.Name("ClearHistory"), object: nil)
                            }
                        } message: {
                            Text("This permanently removes the original captures and edits from history.")
                        }
                }
            } header: {
                Text("History")
            } footer: {
                Text(
                    "History keeps original images even after you redact them. Set the limit to 0 to turn history off."
                )
            }

            Section("Editor") {
                Toggle("Keep the editor on top", isOn: $onTop)
                Toggle("Zoom with the scroll wheel", isOn: $wheelZoom)
                Toggle("Open images at actual size", isOn: $preferActual)
                LabeledContent("When pressing Escape") {
                    HStack(spacing: 18) {
                        Toggle("Copy", isOn: $escCopy)
                        Toggle("Save", isOn: $escSave)
                    }
                    .toggleStyle(.checkbox)
                }
                FontPicker(fontName: $fontName)
                Toggle("Show confirmations", isOn: $confirmations)
            }

            Section("Scrolling capture") {
                LabeledContent("Maximum height") {
                    Text("\(scrollLimit) px").monospacedDigit()
                    Stepper(
                        "Maximum height in pixels", value: $scrollLimit, in: 1_000...Raster.maximumDimension,
                        step: 1_000
                    )
                    .labelsHidden()
                }
                Picker("Scroll speed", selection: $scrollSpeed) {
                    Text("Very slow").tag(1)
                    Text("Slow").tag(2)
                    Text("Normal").tag(3)
                    Text("Fast").tag(4)
                    Text("Very fast").tag(5)
                }
                Toggle("Reverse scroll direction", isOn: $reverseScroll)
            }

            Section("Text recognition") {
                Picker("Language", selection: $language) {
                    Text("Detect automatically").tag("")
                    ForEach(Self.languages, id: \.code) { Text($0.name).tag($0.code) }
                }
                Toggle("Join lines with spaces", isOn: $joinLines)
            }

            Section {
                Toggle("Allow commands from shottx:// links", isOn: $links)
            } header: {
                Text("Automation")
            } footer: {
                Text("Other apps and websites can use these links to start captures and run other Shottx commands.")
            }
        }
        .formStyle(.grouped)
    }

    private static let languages: [(code: String, name: String)] = {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        let codes = (try? request.supportedRecognitionLanguages()) ?? []
        return codes.map { (code: $0, name: Locale.current.localizedString(forIdentifier: $0) ?? $0) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }()
}

private struct FontPicker: View {
    @Binding var fontName: String
    private static let families = NSFontManager.shared.availableFontFamilies.sorted {
        $0.localizedStandardCompare($1) == .orderedAscending
    }

    var body: some View {
        // Offer one choice per family, but store the face name used by the renderer.
        Picker(
            "Annotation font",
            selection: Binding(
                get: {
                    fontName.isEmpty ? "" : NSFont(name: fontName, size: 13)?.familyName ?? ""
                },
                set: { family in
                    fontName =
                        family.isEmpty
                        ? ""
                        : NSFontManager.shared.font(
                            withFamily: family, traits: [], weight: 5, size: 13
                        )?.fontName ?? family
                })
        ) {
            Text("System").tag("")
            ForEach(Self.families, id: \.self) { Text($0) }
        }
    }
}
