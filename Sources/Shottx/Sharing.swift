import CryptoKit
import Foundation
import Security
import SwiftUI

enum UploadService {
    static func send(_ png: Data, filename: String, approved profile: Profile) async throws -> String {
        try await send(
            png, filename: filename, approved: profile, active: { try Profile.active() },
            credentials: { try await UploadStore.shared.read($0) }, transport: perform)
    }

    static func send(
        _ png: Data, filename: String, approved profile: Profile,
        active: () throws -> Profile, credentials: (Profile) async throws -> Credentials,
        transport: (URLRequest) async throws -> (Data, HTTPURLResponse)
    ) async throws -> String {
        func checkApproval() throws {
            try Task.checkCancellation()
            guard try active() == profile else {
                throw Failure("Upload settings changed. Check the destination and try again.")
            }
        }

        // Settings can change during PNG encoding or while Keychain waits for authorization.
        try checkApproval()
        let keys = profile.needsCredentials ? try await credentials(profile) : Credentials()
        try Task.checkCancellation()
        let client = try Client(profile, credentials: keys)
        let request = try client.upload(png, filename: filename)
        try checkApproval()
        let (body, response) = try await transport(request)
        try Task.checkCancellation()
        return try client.result(for: request, body: body, response: response)
    }

    enum Provider: String, Codable, Sendable { case s3, https }
    enum Link: String, Codable, Sendable { case presigned, publicURL, none }

    // Only non-secret, validated fields go to defaults. Each destination keeps its own settings.
    struct Profile: Codable, Equatable, Sendable {
        var provider: Provider = .s3
        var endpoint = ""
        var bucket = ""
        var region = "us-east-1"
        var prefix = ""
        var link: Link = .presigned
        var expiration = 3600
        var useBearer = false

        static var enabled: Bool { UserDefaults.standard.bool(forKey: "uploads.enabled") }
        static func disable() { UserDefaults.standard.set(false, forKey: "uploads.enabled") }

        static var current: Profile {
            load(Provider(rawValue: UserDefaults.standard.string(forKey: "uploads.provider") ?? "") ?? .s3)
        }

        static func active(in defaults: UserDefaults = .standard) throws -> Profile {
            guard defaults.bool(forKey: "uploads.enabled"),
                let provider = Provider(rawValue: defaults.string(forKey: "uploads.provider") ?? "")
            else {
                throw Failure("Enable uploads in Settings and save a destination first.")
            }
            return load(provider, from: defaults)
        }

        static func load(_ provider: Provider, from defaults: UserDefaults = .standard) -> Profile {
            if let data = defaults.data(forKey: "uploads.\(provider.rawValue)"),
                let profile = try? JSONDecoder().decode(Profile.self, from: data), profile.provider == provider
            {
                return profile
            }
            return Profile(provider: provider)
        }

        fileprivate func save() throws {
            UserDefaults.standard.set(try JSONEncoder().encode(self), forKey: "uploads.\(provider.rawValue)")
            UserDefaults.standard.set(provider.rawValue, forKey: "uploads.provider")
            UserDefaults.standard.set(true, forKey: "uploads.enabled")
        }

        var needsCredentials: Bool { provider == .s3 || useBearer }

        func confirmationMessage() throws -> String {
            let url = try destination()
            guard let host = url.host(), !host.isEmpty else { throw Failure("Check the destination host.") }
            let server = host + (url.port.map { ":\($0)" } ?? "")
            // Endpoint paths and object prefixes can contain sensitive information.
            if provider == .https {
                return "Shottx will send a PNG to \(server). If the server returns an HTTPS link, "
                    + "Shottx will copy it to the clipboard."
            }

            let detail: String
            switch link {
            case .presigned:
                let lifetime = Duration.seconds(expiration).formatted(
                    .units(allowed: [.days, .hours, .minutes, .seconds], width: .wide))
                detail = "Anyone with the copied link can view the image for up to \(lifetime)."
            case .publicURL:
                detail = "Shottx will copy a public URL. Existing bucket permissions still apply."
            case .none:
                detail = "No link will be copied. Existing bucket permissions still apply."
            }
            return "Shottx will send a PNG to the S3 bucket “\(bucket)” on \(server).\n\n\(detail)"
        }

        func destination() throws -> URL {
            if provider == .https { return try Self.httpsURL(endpoint) }
            let regionChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
            guard (1...63).contains(region.utf8.count), !region.hasPrefix("-"), !region.hasSuffix("-"),
                region.unicodeScalars.allSatisfy(regionChars.contains)
            else {
                throw Failure("Enter a signing region, such as us-east-1.")
            }

            let bucketChars = regionChars.union(CharacterSet(charactersIn: "."))
            guard (3...63).contains(bucket.utf8.count), bucket.unicodeScalars.allSatisfy(bucketChars.contains),
                bucket.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                    !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasSuffix("-")
                })
            else {
                throw Failure("Enter a bucket name with 3–63 lowercase letters, digits, dots or hyphens.")
            }
            try Self.checkPath(prefix)
            if link == .presigned && !(1...604800).contains(expiration) {
                throw Failure("Choose an expiration between one second and seven days.")
            }

            // Custom services use path-style addressing. Dotted AWS buckets also need
            // path-style addressing because they do not fit the wildcard TLS certificate.
            if !endpoint.isEmpty {
                let base = try Self.httpsURL(endpoint)
                let path = base.path(percentEncoded: false).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                return try Self.replacingPath(of: base, with: path.isEmpty ? bucket : "\(path)/\(bucket)")
            }
            let domain = region.hasPrefix("cn-") ? "amazonaws.com.cn" : "amazonaws.com"
            let host = "s3.\(region).\(domain)"
            return try Self.httpsURL(
                bucket.contains(".") ? "https://\(host)/\(bucket)" : "https://\(bucket).\(host)/")
        }

        private static func httpsURL(_ text: String) throws -> URL {
            guard var parts = URLComponents(string: text, encodingInvalidCharacters: false),
                parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
                parts.percentEncodedHost == host, parts.user == nil, parts.password == nil,
                parts.query == nil, parts.fragment == nil,
                parts.rangeOfPort == nil || parts.port.map({ (1...65535).contains($0) }) == true,
                let path = parts.percentEncodedPath.removingPercentEncoding
            else {
                throw Failure("Enter an HTTPS endpoint without credentials, a query or a fragment.")
            }
            try checkPath(path)
            parts.scheme = "https"
            parts.host = host.lowercased()
            if parts.port == 443 { parts.port = nil }
            guard let url = parts.url else { throw Failure("Check the HTTPS endpoint.") }
            return url
        }

        private static func checkPath(_ path: String) throws {
            guard !path.contains("\\"), path.rangeOfCharacter(from: .controlCharacters) == nil,
                !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
            else {
                throw Failure("Remove dot segments, backslashes and control characters from the path.")
            }
        }

        private static func replacingPath(of url: URL, with path: String) throws -> URL {
            var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
            parts?.percentEncodedPath =
                "/"
                + path.split(separator: "/", omittingEmptySubsequences: false)
                .map { S3Signer.encode(String($0)) }.joined(separator: "/")
            guard let result = parts?.url else { throw Failure("Check the destination path.") }
            return result
        }

        func objectURL(in bucketURL: URL, filename: String) throws -> URL {
            let folder = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let key = folder.isEmpty ? filename : "\(folder)/\(filename)"
            guard key.utf8.count <= 1024 else { throw Failure("Shorten the S3 prefix or filename.") }
            let base = bucketURL.path(percentEncoded: false).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return try Self.replacingPath(of: bucketURL, with: base.isEmpty ? key : "\(base)/\(key)")
        }
    }

    struct Credentials: Codable, Equatable, Sendable {
        var accessKey = ""
        var secret = ""
        var sessionToken = ""
        var bearer = ""

        func validate(for profile: Profile) throws {
            func visibleASCII(_ value: String) -> Bool { value.utf8.allSatisfy { (33...126).contains($0) } }
            if profile.provider == .s3 {
                guard !accessKey.isEmpty, !secret.isEmpty, visibleASCII(accessKey),
                    !accessKey.contains("/"), !accessKey.contains(","),
                    visibleASCII(secret), visibleASCII(sessionToken)
                else {
                    throw Failure("Enter both S3 keys without spaces or line breaks.")
                }
            } else if profile.useBearer && (bearer.isEmpty || !visibleASCII(bearer)) {
                throw Failure("Enter the bearer token without spaces or line breaks.")
            }
        }
    }

    struct SavedCredentials: Codable {
        let destination: URL
        private let credentials: Credentials

        init(_ client: Client) {
            destination = client.destination
            credentials = client.credentials
        }

        func keys(for url: URL) throws -> Credentials {
            guard url == destination else {
                throw Failure("Re-enter credentials for this destination.")
            }
            return credentials
        }
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    struct Client: Sendable {
        let profile: Profile
        let credentials: Credentials
        let destination: URL

        init(_ profile: Profile, credentials: Credentials) throws {
            destination = try profile.destination()
            try credentials.validate(for: profile)
            self.profile = profile
            self.credentials = credentials
        }

        func probe(now: Date = Date()) throws -> URLRequest {
            var request = URLRequest(url: destination)
            request.httpMethod = "HEAD"
            try authorize(&request, now: now)
            return request
        }

        func upload(_ png: Data, filename: String, now: Date = Date()) throws -> URLRequest {
            guard !png.isEmpty else { throw Failure("The image is empty.") }
            guard !filename.isEmpty, filename != ".", filename != "..",
                filename.rangeOfCharacter(from: .controlCharacters) == nil,
                !filename.contains("/"), !filename.contains("\\")
            else {
                throw Failure("Choose a filename without paths or control characters.")
            }

            var request: URLRequest
            if profile.provider == .s3 {
                request = URLRequest(url: try profile.objectURL(in: destination, filename: filename))
                request.httpMethod = "PUT"
                request.setValue("image/png", forHTTPHeaderField: "Content-Type")
                request.httpBody = png
            } else {
                request = URLRequest(url: destination)
                request.httpMethod = "POST"
                let boundary = "Shottx-\(UUID().uuidString)"
                let name = filename.replacingOccurrences(of: "\"", with: "%22")
                let disposition = "Content-Disposition: form-data; name=\"file\"; filename=\"\(name)\""
                var body = Data("--\(boundary)\r\n\(disposition)\r\nContent-Type: image/png\r\n\r\n".utf8)
                body.append(png)
                body.append(Data("\r\n--\(boundary)--\r\n".utf8))
                request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
                request.httpBody = body
            }
            try authorize(&request, now: now)
            return request
        }

        private func authorize(_ request: inout URLRequest, now: Date) throws {
            if profile.provider == .s3 {
                try S3Signer(region: profile.region, keys: credentials, date: now).sign(&request)
            } else if profile.useBearer {
                request.setValue("Bearer \(credentials.bearer)", forHTTPHeaderField: "Authorization")
            }
        }

        func result(for request: URLRequest, body: Data, response: HTTPURLResponse, now: Date = Date()) throws
            -> String
        {
            let success = "Upload complete."
            if profile.provider == .s3 {
                guard let url = request.url else { throw Failure("Missing S3 object URL.") }
                switch profile.link {
                case .none: return success
                case .publicURL: return url.absoluteString
                case .presigned:
                    return try S3Signer(region: profile.region, keys: credentials, date: now)
                        .presignedGET(url, expires: profile.expiration).absoluteString
                }
            }

            struct Reply: Decodable { let url: String }
            let json = try? JSONDecoder().decode(Reply.self, from: body)
            let plain = String(data: body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            for candidate in [json?.url, plain, response.value(forHTTPHeaderField: "Location")].compactMap({ $0 }) {
                if let url = URL(string: candidate, encodingInvalidCharacters: false),
                    url.scheme?.lowercased() == "https", url.host()?.isEmpty == false,
                    url.user() == nil, url.password() == nil
                {
                    return url.absoluteString
                }
            }
            return success
        }
    }

    // Never replay a screenshot, a signed request or a bearer token at a redirect target.
    final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    static func check(_ response: HTTPURLResponse, probe: Bool) throws {
        switch response.statusCode {
        case 200...299: return
        case 300...399: throw Failure("Redirect blocked. Enter the final HTTPS endpoint and check the S3 region.")
        case 401, 403:
            throw Failure(
                probe
                    ? "Access denied. Check credentials and HEAD permissions. S3 may require ListBucket."
                    : "Access denied. Check credentials, write permissions and the signing region.")
        case 404: throw Failure("Destination not found. Check the bucket or endpoint path.")
        case 405 where probe, 501 where probe:
            throw Failure("The server does not support HEAD. Upload permission could not be tested.")
        case 413: throw Failure("The server rejected the image size.")
        default: throw Failure("The server returned HTTP \(response.statusCode).")
        }
    }

    fileprivate static func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 120
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, raw) = try await session.bytes(for: request)
        guard let response = raw as? HTTPURLResponse else { throw Failure("Invalid HTTP response.") }
        try check(response, probe: request.httpMethod == "HEAD")
        var data = Data()
        if request.httpMethod == "POST" {
            // A custom server may return an entire web page instead of a link.
            for try await byte in bytes {
                if data.count >= 65536 {
                    data.removeAll()
                    break
                }
                data.append(byte)
            }
        }
        return (data, response)
    }
}

extension UploadService {
    struct S3Signer {
        private let keys: Credentials
        private let region: String
        private let timestamp: String
        private var day: String { String(timestamp.prefix(8)) }
        private var scope: String { "\(day)/\(region)/s3/aws4_request" }
        private let algorithm = "AWS4-HMAC-SHA256"

        init(region: String, keys: Credentials, date: Date) {
            self.region = region
            self.keys = keys
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
            timestamp = formatter.string(from: date)
        }

        static func encode(_ value: String) -> String {
            let allowed = CharacterSet(
                charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
            return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        }

        private func hex(_ value: some Sequence<UInt8>) -> String {
            value.map { String(format: "%02x", $0) }.joined()
        }

        private func signature(_ canonical: String) -> String {
            func hmac(_ key: Data, _ text: String) -> Data {
                Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: key)))
            }
            let signingKey = [day, region, "s3", "aws4_request"].reduce(Data(("AWS4" + keys.secret).utf8), hmac)
            let digest = hex(SHA256.hash(data: Data(canonical.utf8)))
            return hex(hmac(signingKey, [algorithm, timestamp, scope, digest].joined(separator: "\n")))
        }

        private func host(_ url: URL) throws -> String {
            guard let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?.host else {
                throw Failure("Missing S3 endpoint host.")
            }
            if let port = url.port, port != 443 { return "\(name):\(port)" }
            return name
        }

        func sign(_ request: inout URLRequest) throws {
            guard let url = request.url, let method = request.httpMethod else {
                throw Failure("Invalid S3 request.")
            }
            let hash = hex(SHA256.hash(data: request.httpBody ?? Data()))
            request.setValue(hash, forHTTPHeaderField: "x-amz-content-sha256")
            request.setValue(timestamp, forHTTPHeaderField: "x-amz-date")
            if !keys.sessionToken.isEmpty {
                request.setValue(keys.sessionToken, forHTTPHeaderField: "x-amz-security-token")
            }

            var headers = ["host": try host(url)]
            for (name, value) in request.allHTTPHeaderFields ?? [:] {
                headers[name.lowercased()] = value
            }
            let sorted = headers.sorted { $0.key < $1.key }
            let signedHeaders = sorted.map(\.key).joined(separator: ";")
            let lines = sorted.map { "\($0.key):\($0.value)\n" }.joined()
            let canonical = [method, url.path(percentEncoded: true), "", lines, signedHeaders, hash].joined(
                separator: "\n")
            let auth =
                "\(algorithm) Credential=\(keys.accessKey)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature(canonical))"
            request.setValue(auth, forHTTPHeaderField: "Authorization")
        }

        func presignedGET(_ url: URL, expires: Int) throws -> URL {
            guard (1...604800).contains(expires) else { throw Failure("Invalid S3 expiration.") }
            var parameters = [
                "X-Amz-Algorithm": algorithm,
                "X-Amz-Credential": "\(keys.accessKey)/\(scope)",
                "X-Amz-Date": timestamp,
                "X-Amz-Expires": String(expires),
                "X-Amz-SignedHeaders": "host",
            ]
            if !keys.sessionToken.isEmpty { parameters["X-Amz-Security-Token"] = keys.sessionToken }
            let query = parameters.map { "\($0.key)=\(Self.encode($0.value))" }.sorted().joined(separator: "&")
            let canonical = [
                "GET", url.path(percentEncoded: true), query, "host:\(try host(url))\n",
                "host", "UNSIGNED-PAYLOAD",
            ].joined(separator: "\n")
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            components?.percentEncodedQuery = "\(query)&X-Amz-Signature=\(signature(canonical))"
            guard let link = components?.url else { throw Failure("Could not create a signed S3 link.") }
            return link
        }
    }
}

// Serialize Keychain access off the main actor. Blank fields can reuse an item
// only for the destination that was explicitly saved with those credentials.
private actor UploadStore {
    static let shared = UploadStore()
    typealias Profile = UploadService.Profile
    typealias Credentials = UploadService.Credentials
    typealias Failure = UploadService.Failure

    private func query(_ provider: UploadService.Provider) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Shottx.Upload",
            kSecAttrAccount as String: provider.rawValue,
        ]
    }

    private func check(_ status: OSStatus) throws {
        guard status != errSecSuccess else { return }
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "Error \(status)"
        throw Failure("Keychain access failed. \(reason)")
    }

    func read(_ profile: Profile) throws -> Credentials {
        let destination = try profile.destination()
        var match = query(profile.provider)
        match[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(match as CFDictionary, &result)
        if status == errSecItemNotFound { throw Failure("Enter credentials for this destination.") }
        try check(status)
        guard let data = result as? Data,
            let item = try? JSONDecoder().decode(UploadService.SavedCredentials.self, from: data)
        else {
            throw Failure("Re-enter credentials for this destination.")
        }
        return try item.keys(for: destination)
    }

    private func write(_ client: UploadService.Client) throws {
        let match = query(client.profile.provider)
        let data = try JSONEncoder().encode(UploadService.SavedCredentials(client))
        let update = [kSecValueData as String: data]
        let status = SecItemUpdate(match as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var entry = match
            entry[kSecValueData as String] = data
            entry[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            try check(SecItemAdd(entry as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    func forget(_ provider: UploadService.Provider) throws {
        let status = SecItemDelete(query(provider) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
        if Profile.current.provider == provider { Profile.disable() }
    }

    func client(for profile: Profile, input: Credentials = Credentials(), save: Bool = false) throws
        -> UploadService.Client
    {
        var keys = Credentials()
        if profile.needsCredentials {
            keys = input == Credentials() ? try read(profile) : input
        }
        let client = try UploadService.Client(profile, credentials: keys)
        if save {
            if profile.needsCredentials && input != Credentials() { try write(client) }
            try profile.save()
        }
        return client
    }
}

struct UploadSettings: View {
    @State private var enabled = UploadService.Profile.enabled
    @State private var profile = UploadService.Profile.current
    @State private var keys = UploadService.Credentials()
    @State private var busy = false
    @State private var confirmForget = false
    @State private var notice = ""
    @State private var failed = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Toggle("Enable uploads", isOn: $enabled)
                        .onChange(of: enabled) { _, value in
                            if !value {
                                UploadService.Profile.disable()
                                keys = .init()
                                notice = "Uploads disabled."
                            } else {
                                notice = "Save settings to enable uploads."
                            }
                            failed = false
                        }
                    Picker("Destination", selection: $profile.provider) {
                        Text("Amazon S3 or compatible").tag(UploadService.Provider.s3)
                        Text("HTTPS").tag(UploadService.Provider.https)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: profile.provider) { _, provider in
                        keys = .init()
                        profile = .load(provider)
                    }
                } footer: {
                    Text(
                        "Upload uses the last saved destination. Test Connection sends a HEAD request without an image."
                    )
                }

                if enabled {
                    if profile.provider == .s3 { s3Fields } else { httpsFields }
                    if profile.needsCredentials {
                        Section {
                            if profile.provider == .s3 {
                                SecureField("Access key ID", text: $keys.accessKey)
                                SecureField("Secret access key", text: $keys.secret)
                                SecureField("Session token", text: $keys.sessionToken, prompt: Text("Optional"))
                            } else {
                                SecureField("Bearer token", text: $keys.bearer)
                            }
                        } header: {
                            Text("Credentials")
                        } footer: {
                            Text(
                                "Leave all fields blank to reuse credentials saved in Keychain for this destination."
                            )
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .autocorrectionDisabled()
            .onChange(of: profile) { old, new in
                notice = ""
                if old.endpoint != new.endpoint || old.region != new.region || old.bucket != new.bucket
                    || old.useBearer != new.useBearer
                {
                    keys = .init()
                }
            }
            .onChange(of: keys) { _, value in
                if value != .init() { notice = "" }
            }

            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if !notice.isEmpty {
                    Label(notice, systemImage: failed ? "exclamationmark.triangle" : "info.circle")
                        .foregroundStyle(failed ? Color.red : Color.secondary)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("Forget Credentials…") { confirmForget = true }
                        .confirmationDialog(
                            "Remove the saved credentials for this provider from Keychain?",
                            isPresented: $confirmForget
                        ) {
                            Button("Forget Credentials", role: .destructive) { run(.forget) }
                        }
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    Button("Test Connection") { run(.test) }.disabled(!enabled)
                    Button("Save Settings") { run(.save) }.disabled(!enabled).buttonStyle(.borderedProminent)
                }
            }
            .padding(14)
        }
        .disabled(busy)
    }

    private var s3Fields: some View {
        Section {
            TextField("Endpoint", text: $profile.endpoint, prompt: Text("Leave blank for AWS"))
            TextField("Bucket", text: $profile.bucket, prompt: Text("my-screenshots"))
            TextField("Region", text: $profile.region)
            TextField("Key prefix", text: $profile.prefix, prompt: Text("Optional folder"))
            Picker("After upload", selection: $profile.link) {
                Text("Expiring link").tag(UploadService.Link.presigned)
                Text("Public URL").tag(UploadService.Link.publicURL)
                Text("No link").tag(UploadService.Link.none)
            }
            if profile.link == .presigned {
                Picker("Link expires in", selection: $profile.expiration) {
                    Text("15 minutes").tag(900)
                    Text("1 hour").tag(3600)
                    Text("1 day").tag(86400)
                    Text("7 days").tag(604800)
                }
            }
        } footer: {
            Text("Custom HTTPS endpoints use path-style URLs. Enter the bucket separately.")
            if profile.link == .publicURL {
                Text("Public URLs require existing read access. Shottx leaves permissions unchanged.")
            } else if profile.link == .presigned {
                Text("Anyone with the link can view the image until the link or credentials expire.")
            }
        }
    }

    private var httpsFields: some View {
        Section {
            TextField("Upload URL", text: $profile.endpoint, prompt: Text("https://example.com/upload"))
            Toggle("Use a bearer token", isOn: $profile.useBearer)
        } footer: {
            Text("The multipart POST sends the PNG in the ‘file’ field.")
            Text("Return an HTTPS link as text, in the JSON ‘url’ field or in the Location header.")
            Text("Turning off the token keeps it in Keychain until you choose Forget Credentials.")
        }
    }

    private enum Action { case test, save, forget }

    private func run(_ action: Action) {
        busy = true
        notice = ""
        Task { @MainActor in
            defer { busy = false }
            do {
                failed = false
                if action == .forget {
                    try await UploadStore.shared.forget(profile.provider)
                    enabled = UploadService.Profile.enabled
                    keys = .init()
                    notice = "Credentials removed."
                    return
                }
                let client = try await UploadStore.shared.client(for: profile, input: keys, save: action == .save)
                if action == .save {
                    keys = .init()
                    notice = "Upload settings saved."
                } else {
                    _ = try await UploadService.perform(client.probe())
                    notice = "Connected. Write access has not been tested."
                }
            } catch {
                failed = true
                notice = error.localizedDescription
            }
        }
    }
}
