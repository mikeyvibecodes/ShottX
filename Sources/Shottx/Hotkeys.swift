import AppKit
import Carbon
import SwiftUI

private struct HotkeyAction: Identifiable {
    let id: String
    let title: String
    let shortcut: HotkeyChord

    // Only install the reference bindings on a new profile. Unassigned
    // commands remain accessible from the menu and can be recorded individually.
    var enabledByDefault: Bool { ["full", "area", "ocr"].contains(id) }

    private init(_ id: String, _ title: String, _ key: Int, modifiers: Int = controlKey | optionKey | cmdKey) {
        self.id = id
        self.title = title
        shortcut = HotkeyChord(code: UInt32(key), modifiers: UInt32(modifiers))
    }

    static let all = [
        HotkeyAction("full", "Fullscreen screenshot", kVK_ANSI_1, modifiers: shiftKey | cmdKey),
        HotkeyAction("area", "Area screenshot", kVK_ANSI_2, modifiers: shiftKey | cmdKey),
        HotkeyAction("repeat", "Repeat area screenshot", kVK_ANSI_R),
        HotkeyAction("window", "Any window screenshot", kVK_ANSI_5),
        HotkeyAction("active", "Active window screenshot", kVK_ANSI_6),
        HotkeyAction("delay", "Delayed capture", kVK_ANSI_D),
        HotkeyAction("ocr", "Recognize text", kVK_ANSI_O),
        HotkeyAction("scroll", "Scroll down", kVK_ANSI_S),
        HotkeyAction("up", "Scroll up", kVK_ANSI_U),
        HotkeyAction("manual", "Manual scroll", kVK_ANSI_M),
        HotkeyAction("show", "Open last", kVK_ANSI_E),
        HotkeyAction("clipboard", "Open clipboard", kVK_ANSI_V),
        HotkeyAction("append", "Append", kVK_ANSI_A),
        HotkeyAction("library", "Library", kVK_ANSI_L),
    ]
}

// Store physical keys and Carbon modifiers, never localized display strings.
private struct HotkeyChord: Hashable, Codable {
    let code: UInt32
    let modifiers: UInt32

    static func modifiers(for flags: NSEvent.ModifierFlags) -> UInt32 {
        var result: UInt32 = 0
        if flags.contains(.control) { result |= UInt32(controlKey) }
        if flags.contains(.option) { result |= UInt32(optionKey) }
        if flags.contains(.shift) { result |= UInt32(shiftKey) }
        if flags.contains(.command) { result |= UInt32(cmdKey) }
        return result
    }

    static func symbols(_ modifiers: UInt32) -> String {
        var result = ""
        if modifiers & UInt32(controlKey) != 0 { result += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { result += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { result += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { result += "⌘" }
        return result
    }

    private static let functionKeys = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
    ]
    private static let specialKeys = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Escape: "⎋",
        kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_Home: "↖", kVK_End: "↘",
        kVK_PageUp: "⇞", kVK_PageDown: "⇟", kVK_LeftArrow: "←", kVK_RightArrow: "→",
        kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_ANSI_KeypadClear: "Clear", kVK_ANSI_KeypadEnter: "⌤",
    ]

    var isValid: Bool {
        let required = UInt32(controlKey | optionKey | cmdKey)
        return code < 128 && modifiers & ~(required | UInt32(shiftKey)) == 0
            && (modifiers & required != 0 || Self.functionKeys.contains(Int(code)))
    }

    var label: String { Self.symbols(modifiers) + keyName }

    private var keyName: String {
        if let name = Self.specialKeys[Int(code)] { return name }
        if let index = Self.functionKeys.firstIndex(of: Int(code)) { return "F\(index + 1)" }
        // Translate without Shift or Option, even for dead keys and non-US layouts.
        let fallback = "Key \(code)"
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
            let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return fallback }
        defer { withExtendedLifetime(source) {} }
        let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return fallback }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        var deadKey: UInt32 = 0
        var length = 0
        var buffer = [UniChar](repeating: 0, count: 8)
        let status = UCKeyTranslate(
            layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0,
            UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask),
            &deadKey, buffer.count, &length, &buffer)
        guard status == noErr, length > 0 else { return fallback }
        let name = String(utf16CodeUnits: buffer, count: length).uppercased()
        return (kVK_ANSI_KeypadDecimal...kVK_ANSI_Keypad9).contains(Int(code)) ? "Num " + name : name
    }

    // Read once per registration pass, never during normal shortcut dispatch.
    static func systemShortcuts() -> Set<Self> {
        var array: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&array) == noErr,
            let items = array?.takeRetainedValue() as? [[String: NSNumber]]
        else { return [] }
        return Set(
            items.compactMap { item in
                guard item[kHISymbolicHotKeyEnabled as String]?.boolValue == true,
                    let code = item[kHISymbolicHotKeyCode as String]?.uint32Value,
                    let modifiers = item[kHISymbolicHotKeyModifiers as String]?.uint32Value
                else { return nil }
                return Self(code: code, modifiers: modifiers)
            })
    }
}

private let hotkeySignature: OSType = 0x53745878  // 'StXx'

@MainActor
final class Hotkeys: ObservableObject {
    static let shared = Hotkeys()

    private enum Override: Codable {
        case disabled
        case custom(HotkeyChord)
    }
    private static let defaultsKey = "Shottx.globalHotkeys.v1"
    @Published private var overrides: [String: Override]
    @Published fileprivate private(set) var conflicts: [String: String] = [:]
    @Published fileprivate private(set) var message: String?
    @Published fileprivate private(set) var recording: String?
    @Published fileprivate private(set) var heldModifiers = ""

    var hasRegistrationIssue: Bool { !conflicts.isEmpty || message != nil }

    @Published private(set) var reviewing = false
    private var handler: ((String) -> Void)?
    private var eventHandler: EventHandlerRef?
    private var registrations: [String: (token: UInt32, ref: EventHotKeyRef)] = [:]
    private var nextToken: UInt32 = 0
    private var monitor: Any?
    private var rejectedEdit: (chord: HotkeyChord, id: String)?

    private init() {
        overrides =
            UserDefaults.standard.data(forKey: Self.defaultsKey).flatMap {
                try? PropertyListDecoder().decode([String: Override].self, from: $0)
            } ?? [:]
    }

    func start(reviewFirst: Bool = false, _ handler: @escaping (String) -> Void) {
        self.handler = handler
        reviewing = reviewFirst
        refresh()
    }

    func finishReview() {
        guard reviewing else { return }
        reviewing = false
        refresh()
    }

    /// Never advertise a failed registration as a working menu shortcut.
    func label(_ id: String) -> String {
        guard handler == nil || registrations[id] != nil else { return "" }
        guard let action = HotkeyAction.all.first(where: { $0.id == id }),
            let chord = binding(action)
        else { return "" }
        return chord.label
    }

    fileprivate func binding(_ action: HotkeyAction) -> HotkeyChord? {
        switch overrides[action.id] {
        case .disabled: return nil
        case .custom(let chord): return chord.isValid ? chord : action.shortcut
        case nil: return action.enabledByDefault ? action.shortcut : nil
        }
    }

    private func installHandler() -> OSStatus {
        if eventHandler != nil { return noErr }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        return InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ in
                var key = EventHotKeyID()
                let status = GetEventParameter(
                    event, EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID), nil,
                    MemoryLayout<EventHotKeyID>.size, nil, &key)
                guard status == noErr, key.signature == hotkeySignature else { return OSStatus(eventNotHandledErr) }
                let token = key.id
                // Carbon delivers application-target events on the main thread.
                return MainActor.assumeIsolated { Hotkeys.shared.pressed(token) }
            }, 1, &type, nil, &eventHandler)
    }

    private func pressed(_ token: UInt32) -> OSStatus {
        guard let id = registrations.first(where: { $0.value.token == token })?.key else {
            return OSStatus(eventNotHandledErr)
        }
        // Registered keys may bypass AppKit's local keyDown monitor. While
        // recording, use them as input without starting a capture.
        if let recording, let action = HotkeyAction.all.first(where: { $0.id == id }) {
            assign(binding(action), to: recording)
        } else {
            handler?(id)
        }
        return noErr
    }

    func retry() {
        if let rejectedEdit {
            assign(rejectedEdit.chord, to: rejectedEdit.id)
        } else {
            refresh()
        }
    }

    fileprivate func refresh() {
        stopRecording()
        message = nil
        rejectedEdit = nil
        guard handler != nil, !reviewing else { return }
        let status = installHandler()
        guard status == noErr else {
            message = "Couldn’t start global shortcuts (\(status))."
            return
        }
        let reserved = HotkeyChord.systemShortcuts()
        for action in HotkeyAction.all {
            guard let chord = binding(action) else { continue }
            // A system shortcut may have been re-enabled since launch.
            if reserved.contains(chord) { unregister(action.id) }
            guard registrations[action.id] == nil else { continue }
            conflicts[action.id] = register(chord, for: action, reserved: reserved)
        }
    }

    fileprivate func restoreDefaults() {
        for id in Array(registrations.keys) { unregister(id) }
        overrides.removeAll()
        conflicts.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.defaultsKey)
        refresh()
    }

    // Reserve the replacement first. A rejected edit must leave the old hotkey
    // live, and a queued Carbon event must never fire the replacement action.
    private func register(
        _ chord: HotkeyChord, for action: HotkeyAction,
        reserved: Set<HotkeyChord>
    ) -> String? {
        if let other = HotkeyAction.all.first(where: { $0.id != action.id && binding($0) == chord }) {
            return "\(chord.label) is assigned to \(other.title). Clear that shortcut first."
        }
        if reserved.contains(chord) {
            return "macOS uses \(chord.label). Disable it in System Settings → Keyboard → Keyboard Shortcuts first."
        }
        // During first-launch review, validate proposed edits without taking
        // ownership of any shortcuts from the application the user is leaving.
        guard !reviewing else { return nil }
        nextToken &+= 1
        let key = EventHotKeyID(signature: hotkeySignature, id: nextToken)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            chord.code, chord.modifiers, key, GetApplicationEventTarget(),
            OptionBits(kEventHotKeyExclusive), &ref)
        guard status == noErr, let ref else {
            if status == eventHotKeyExistsErr { return "Another app uses \(chord.label). Choose another shortcut." }
            return "Couldn’t register \(chord.label) (\(status)). Choose another shortcut."
        }
        unregister(action.id)
        registrations[action.id] = (nextToken, ref)
        return nil
    }

    private func unregister(_ id: String) {
        if let old = registrations.removeValue(forKey: id) { UnregisterEventHotKey(old.ref) }
    }

    fileprivate func assign(_ chord: HotkeyChord?, to id: String) {
        stopRecording()
        message = nil
        rejectedEdit = nil
        guard let action = HotkeyAction.all.first(where: { $0.id == id }) else { return }
        if let chord {
            if !reviewing && eventHandler == nil { refresh() }
            guard reviewing || eventHandler != nil else { return }
            if binding(action) == chord && registrations[id] != nil { return }
            if let error = register(chord, for: action, reserved: HotkeyChord.systemShortcuts()) {
                message = error
                rejectedEdit = (chord, id)
                return
            }
            overrides[id] = action.enabledByDefault && chord == action.shortcut ? nil : .custom(chord)
        } else {
            unregister(id)
            overrides[id] = .disabled
        }
        conflicts[id] = nil
        UserDefaults.standard.set(try? PropertyListEncoder().encode(overrides), forKey: Self.defaultsKey)
    }

    fileprivate func toggleRecording(_ id: String) {
        let cancel = recording == id
        stopRecording()
        message = nil
        rejectedEdit = nil
        guard !cancel, let window = NSApp.keyWindow else { return }
        recording = id
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) {
            [weak self, weak window] event in
            guard let self, let window, window.isKeyWindow, event.window === window else { return event }
            let modifiers = HotkeyChord.modifiers(for: event.modifierFlags)
            if event.type == .flagsChanged {
                self.heldModifiers = HotkeyChord.symbols(modifiers)
                return event
            }
            guard !event.isARepeat else { return nil }
            switch (Int(event.keyCode), modifiers) {
            case (kVK_Escape, 0):
                self.stopRecording()
            case (kVK_Delete, 0), (kVK_ForwardDelete, 0):
                self.assign(nil, to: id)
            default:
                let chord = HotkeyChord(code: UInt32(event.keyCode), modifiers: modifiers)
                if chord.isValid {
                    self.assign(chord, to: id)
                } else {
                    self.message = "Include ⌃ Control, ⌥ Option or ⌘ Command, or press an F-key."
                }
            }
            return nil
        }
        if monitor == nil {
            stopRecording()
            message = "Couldn’t listen for keys. Click the shortcut to record again."
        }
    }

    fileprivate func stopRecording() {
        guard recording != nil else { return }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = nil
        heldModifiers = ""
        message = nil
    }
}

@MainActor
struct HotkeySettings: View {
    @ObservedObject private var hotkeys = Hotkeys.shared
    @State private var confirmingReset = false

    init() {}

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("How to reassign default shortcuts").font(.headline)
                Spacer()
                Menu("Presets") {
                    Button("Use ⇧⌘1 for Full Screen") { useScreenshotKey(kVK_ANSI_1, for: "full") }
                    Button("Use ⇧⌘2 for Select Area") { useScreenshotKey(kVK_ANSI_2, for: "area") }
                    Divider()
                    Button("Use ⇧⌘3 for Full Screen") { useScreenshotKey(kVK_ANSI_3, for: "full") }
                    Button("Use ⇧⌘4 for Select Area") { useScreenshotKey(kVK_ANSI_4, for: "area") }
                    Divider()
                    Button("Restore All Defaults…") { confirmingReset = true }
                }
                .fixedSize()
                .disabled(hotkeys.recording != nil)
            }
            HStack(spacing: 16) {
                Text(
                    "To use ⇧⌘3 or ⇧⌘4, turn off the matching shortcut in Keyboard → Keyboard Shortcuts → Screenshots, then choose a preset."
                )
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                Button("Open System Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(HotkeyAction.all) { action in
                            row(action).id(action.id)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .onAppear { revealConflict(using: proxy) }
                .onChange(of: hotkeys.conflicts) { revealConflict(using: proxy) }
            }
            Divider()
            feedback
                .font(.callout)
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .topLeading)
        }
        .padding(16)
        .alert("Restore all Shottx shortcuts?", isPresented: $confirmingReset) {
            Button("Cancel", role: .cancel) {}
            Button("Restore Defaults", role: .destructive) { hotkeys.restoreDefaults() }
        } message: {
            Text("This restores ⇧⌘1, ⇧⌘2 and ⌃⌥⌘O and clears other global assignments.")
        }
        .onAppear { hotkeys.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Refresh after a visit to System Settings. A rejected edit still
            // needs an explicit retry before it can replace a working shortcut.
            if hotkeys.message == nil && hotkeys.recording == nil { hotkeys.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            hotkeys.stopRecording()
        }
        .onDisappear { hotkeys.stopRecording() }
    }

    private func useScreenshotKey(_ key: Int, for id: String) {
        hotkeys.assign(HotkeyChord(code: UInt32(key), modifiers: UInt32(shiftKey | cmdKey)), to: id)
    }

    private func revealConflict(using proxy: ScrollViewProxy) {
        if let conflict = HotkeyAction.all.first(where: { hotkeys.conflicts[$0.id] != nil }) {
            proxy.scrollTo(conflict.id, anchor: .center)
        }
    }

    private func row(_ action: HotkeyAction) -> some View {
        let recording = hotkeys.recording == action.id
        let shortcut = hotkeys.binding(action)?.label
        let conflict = hotkeys.conflicts[action.id]
        let prompt = hotkeys.heldModifiers.isEmpty ? "Press Shortcut" : hotkeys.heldModifiers + "…"
        return HStack(spacing: 16) {
            Text(action.title)
                .frame(maxWidth: .infinity, alignment: .trailing)
            HStack(spacing: 6) {
                HStack(spacing: 0) {
                    Button {
                        hotkeys.toggleRecording(action.id)
                    } label: {
                        Text(recording ? prompt : shortcut ?? "Record Shortcut")
                            .foregroundStyle(shortcut == nil || recording ? Color.secondary : .primary)
                            .lineLimit(1).minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity, minHeight: 25)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Record shortcut for \(action.title)")
                    .accessibilityValue(recording ? "Recording" : conflict ?? shortcut ?? "Unassigned")
                    if shortcut != nil && !recording {
                        Button {
                            hotkeys.assign(nil, to: action.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary).frame(width: 22, height: 24)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Clear shortcut for \(action.title)")
                        .help("Clear shortcut")
                    }
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 4)
                .frame(width: 156)
                .background(.background, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(
                        recording ? Color.accentColor : Color.secondary.opacity(0.28),
                        lineWidth: recording ? 2.5 : 1
                    )
                    .allowsHitTesting(false)
                }
                .help(conflict ?? "Suggested shortcut is \(action.shortcut.label)")
                .contextMenu {
                    Button("Use \(action.shortcut.label)") {
                        hotkeys.assign(action.shortcut, to: action.id)
                    }
                }
                if let conflict {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        .help(conflict)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 29)
    }

    @ViewBuilder private var feedback: some View {
        HStack(alignment: .top) {
            if let message = hotkeys.message {
                Label(message, systemImage: "exclamationmark.triangle")
            } else if hotkeys.recording != nil {
                Text(
                    "Use ⌃, ⌥ or ⌘, or a function key. Esc cancels and Delete clears. If another app takes the shortcut, disable it there first."
                )
            } else if hotkeys.reviewing {
                Text("Shortcuts are paused. Close Settings to activate your choices and check for conflicts.")
            } else if let action = HotkeyAction.all.first(where: { hotkeys.conflicts[$0.id] != nil }),
                let issue = hotkeys.conflicts[action.id]
            {
                Label("\(action.title) is unavailable. \(issue)", systemImage: "exclamationmark.triangle")
            } else {
                Text(
                    "Click to record a shortcut. Right-click for a suggestion. Quit Shottr or disable overlapping shortcuts before using Shottx."
                )
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if hotkeys.recording != nil {
                Button("Cancel") { hotkeys.stopRecording() }
            } else if !hotkeys.conflicts.isEmpty || hotkeys.message != nil {
                Button("Try Again") { hotkeys.retry() }
            }
        }
    }
}

extension Hotkeys {
    /// Exercise real exclusive registrations and dispatch to a recorder instead
    /// of capturing a display, opening files or changing the general pasteboard.
    func checkDefaults(live: Bool) async -> String {
        guard handler == nil else { return "FAIL shortcut test must run in a fresh process" }
        let saved = overrides
        // Exercise the optional combinations too, without persisting any edits.
        overrides = Dictionary(
            uniqueKeysWithValues: HotkeyAction.all.filter { !$0.enabledByDefault }
                .map { ($0.id, Override.custom($0.shortcut)) })
        var received = [String]()
        start(reviewFirst: true) { received.append($0) }
        defer {
            for id in Array(registrations.keys) { unregister(id) }
            handler = nil
            overrides = saved
        }
        guard registrations.isEmpty, reviewing else { return "FAIL registered before shortcut review" }
        finishReview()
        var report = [String]()
        for action in HotkeyAction.all {
            let shortcut = action.shortcut
            let name = shortcut.label + " " + action.id
            guard let registration = registrations[action.id] else {
                report.append("FAIL " + name + " " + (conflicts[action.id] ?? message ?? "registration"))
                continue
            }
            received.removeAll()
            if live {
                guard NSApp.isActive, let target = NSApp.keyWindow, DisplayPlacement.isOnRequestedScreen(target),
                    CGPreflightPostEventAccess(),
                    let down = CGEvent(
                        keyboardEventSource: nil, virtualKey: CGKeyCode(shortcut.code), keyDown: true),
                    let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(shortcut.code), keyDown: false)
                else {
                    return (report + ["FAIL lost shortcut test focus or event posting access"]).joined(
                        separator: "\n")
                }
                var flags: CGEventFlags = []
                if shortcut.modifiers & UInt32(cmdKey) != 0 { flags.insert(.maskCommand) }
                if shortcut.modifiers & UInt32(shiftKey) != 0 { flags.insert(.maskShift) }
                if shortcut.modifiers & UInt32(controlKey) != 0 { flags.insert(.maskControl) }
                if shortcut.modifiers & UInt32(optionKey) != 0 { flags.insert(.maskAlternate) }
                down.flags = flags
                up.flags = down.flags
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
                for _ in 0..<40 where received.isEmpty { try? await Task.sleep(for: .milliseconds(15)) }
            } else {
                var event: EventRef?
                var key = EventHotKeyID(signature: hotkeySignature, id: registration.token)
                guard
                    CreateEvent(
                        nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed),
                        GetCurrentEventTime(), 0, &event) == noErr, let event
                else { return "FAIL creating hotkey event" }
                defer { ReleaseEvent(event) }
                let status = SetEventParameter(
                    event, EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &key)
                guard status == noErr, SendEventToEventTarget(event, GetApplicationEventTarget()) == noErr else {
                    report.append("FAIL " + name + " Carbon event")
                    continue
                }
            }
            let result = received == [action.id] ? "PASS " : "FAIL "
            report.append(result + name + " → " + received.joined(separator: ","))
        }
        return report.joined(separator: "\n")
    }
}
