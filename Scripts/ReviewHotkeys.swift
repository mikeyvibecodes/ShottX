import AppKit
import Carbon

@testable import Shottx

/// Two processes compete for one temporary shortcut. No system key events or captures.
@main @MainActor
struct ReviewHotkeys {
    private static let code = UInt32(kVK_F19)
    private static let modifiers = UInt32(cmdKey | shiftKey | controlKey | optionKey)

    static func main() throws {
        _ = NSApplication.shared
        guard Bundle.main.bundleIdentifier == nil, CommandLine.arguments.contains("--ui-test") else { exit(2) }
        if CommandLine.arguments.contains("--owner") {
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                code, modifiers, EventHotKeyID(signature: 0x52657677, id: 1),
                GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
            guard status == noErr, let ref else { exit(2) }
            defer { UnregisterEventHotKey(ref) }
            print("ready")
            fflush(stdout)
            _ = readLine()
            return
        }

        // This executable has its own domain. Supply a profile for this process only.
        let disabled = ["disabled": [String: Int]()]
        let data = try PropertyListSerialization.data(
            fromPropertyList: [
                "area": ["custom": ["_0": ["code": code, "modifiers": modifiers]]],
                "full": disabled, "ocr": disabled,
            ] as [String: Any], format: .binary, options: 0)
        let defaults = UserDefaults.standard
        defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain)
        defaults.setVolatileDomain(["Shottx.globalHotkeys.v1": data], forName: UserDefaults.argumentDomain)
        let keys = Hotkeys.shared
        let label = keys.label("area")
        guard label.hasSuffix("F19"), keys.label("full").isEmpty, keys.label("ocr").isEmpty else {
            print("FAIL isolated profile")
            exit(1)
        }

        let owner = Process()
        owner.executableURL = Bundle.main.executableURL
        owner.arguments = ["--owner", "--ui-test"]
        let signal = Pipe(), input = Pipe()
        owner.standardOutput = signal
        owner.standardInput = input
        try owner.run()
        defer { if owner.isRunning { owner.terminate() } }
        guard signal.fileHandleForReading.availableData == Data("ready\n".utf8) else {
            print("FAIL temporary chord unavailable")
            exit(1)
        }
        var calls = [String]()
        keys.start(reviewFirst: true) { calls.append($0) }
        guard !keys.hasRegistrationIssue, keys.label("area").isEmpty else { exit(1) }
        print("PASS first launch waits for review")
        keys.finishReview()
        guard keys.hasRegistrationIssue, keys.label("area").isEmpty else { exit(1) }
        print("PASS occupied shortcut reported and hidden from menus")
        try input.fileHandleForWriting.close()
        owner.waitUntilExit()
        guard owner.terminationStatus == 0 else { exit(1) }
        keys.retry()
        guard !keys.hasRegistrationIssue, keys.label("area") == label, calls.isEmpty else { exit(1) }
        print("PASS retry acquired the released shortcut without invoking capture")
    }
}
