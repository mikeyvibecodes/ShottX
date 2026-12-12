import Foundation

enum DeepLink {
    private static let followUps: Set<String> = ["copy", "save", "edit", "pin", "thumbnail"]

    /// The caller checks the user's URL command setting before dispatching the result.
    static func parse(_ url: URL) -> (action: String, delay: Int?, then: [String]?)? {
        let raw = url.absoluteString
        let prefix = "shottx://"
        guard url.baseURL == nil, raw.utf8.count <= 256,
            raw.prefix(prefix.count).lowercased() == prefix
        else { return nil }

        // Match the entire authority and path before decoding anything. This keeps
        // credentials, empty or oversized ports and escaped separators out of routes.
        let parts = raw.dropFirst(prefix.count).split(
            separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let authority = parts[0].prefix { $0 != "/" }
        let host = authority.lowercased()
        let path = parts[0].dropFirst(authority.count)
        let action: String
        var delay: Int?
        switch (host, path) {
        case ("grab", "/fullscreen"): action = "full"
        case ("grab", "/area"): action = "area"
        case ("grab", "/window"): action = "window"
        case ("grab", "/active"): action = "active"
        case ("grab", "/repeat"): action = "repeat"
        case ("grab", "/scrolling"): action = "scroll"
        case ("grab", "/scrolling/reverse"): action = "up"
        case ("grab", "/scrolling/manual"): action = "manual"
        case ("grab", "/append"): action = "append"
        case ("grab", "/delayed"):
            action = "delay"
            delay = 3
        case ("grab", _) where path.hasPrefix("/delayed="):
            let value = path.dropFirst("/delayed=".count)
            guard value.allSatisfy({ $0.isASCII && $0.isNumber }),
                let seconds = Int(value), (1...60).contains(seconds)
            else { return nil }
            action = "delay"
            delay = seconds
        case ("ocr", ""): action = "ocr"
        case ("show", ""): action = "show"
        case ("load", "/clipboard"): action = "clipboard"
        case ("load", "/file"): action = "file"
        case ("library", ""): action = "library"
        case ("settings", ""): action = "settings"
        default: return nil
        }

        guard parts.count == 2 else { return (action, delay, nil) }
        guard host == "grab", parts[1].hasPrefix("then="),
            let value = parts[1].dropFirst("then=".count).removingPercentEncoding
        else { return nil }
        let actions = value.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard actions.allSatisfy(followUps.contains), Set(actions).count == actions.count else { return nil }
        return (action, delay, actions)
    }
}
