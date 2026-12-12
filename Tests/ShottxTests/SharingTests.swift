import AppKit
import XCTest

@testable import Shottx

final class SharingTests: XCTestCase {
    private typealias Profile = UploadService.Profile
    private typealias Client = UploadService.Client
    private typealias Credentials = UploadService.Credentials

    // Public test credentials and date from the AWS S3 Signature Version 4 examples.
    private let keys = Credentials(
        accessKey: "AKIAIOSFODNN7EXAMPLE",
        secret: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY")
    private let date = Date(timeIntervalSince1970: 1369353600)
    private let sample = Data("abc".utf8)

    func testUploadsRequireExplicitOptIn() throws {
        let name = "SharingTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertThrowsError(try Profile.active(in: defaults))
        let profile = Profile(provider: .https, endpoint: "https://example.org/upload", useBearer: true)
        defaults.set(try JSONEncoder().encode(profile), forKey: "uploads.https")
        defaults.set("https", forKey: "uploads.provider")
        XCTAssertThrowsError(try Profile.active(in: defaults))
        defaults.set(true, forKey: "uploads.enabled")
        XCTAssertEqual(try Profile.active(in: defaults), profile)
        XCTAssertThrowsError(try Client(profile, credentials: .init()))
    }

    func testConfirmationShowsValidatedDestinationAndLinkVisibilityWithoutPaths() throws {
        let endpoint = "https://Storage.example.org:9443/private-token"
        let https = Profile(provider: .https, endpoint: endpoint, useBearer: true)
        let message = try https.confirmationMessage()
        XCTAssertTrue(message.contains("storage.example.org:9443"))
        XCTAssertTrue(message.contains("HTTPS link"))
        XCTAssertFalse(message.contains("private-token"))
        XCTAssertFalse(message.contains("S3"))
        let invalid = Profile(provider: .https, endpoint: "https://user:pass@example.org")
        XCTAssertThrowsError(try invalid.confirmationMessage())

        var s3 = Profile(endpoint: endpoint, bucket: "captures", prefix: "private-folder", expiration: 900)
        let expiring = try s3.confirmationMessage()
        XCTAssertTrue(expiring.contains("storage.example.org:9443"))
        XCTAssertTrue(expiring.contains("captures"))
        XCTAssertTrue(expiring.contains("Anyone with the copied link"))
        XCTAssertFalse(expiring.contains("private-"))
        s3.expiration = 3600
        XCTAssertNotEqual(try s3.confirmationMessage(), expiring)
        s3.endpoint = ""
        s3.link = .publicURL
        let publicURL = try s3.confirmationMessage()
        XCTAssertTrue(publicURL.contains("captures.s3.us-east-1.amazonaws.com"))
        XCTAssertTrue(publicURL.contains("public URL"))
        XCTAssertTrue(publicURL.contains("Existing bucket permissions"))
        s3.link = .none
        XCTAssertTrue(try s3.confirmationMessage().contains("No link will be copied"))
    }

    func testApprovedProfileDrivesCredentialLookupAndRequest() async throws {
        let profile = Profile(bucket: "captures", prefix: "selected", link: .publicURL)
        let expected = "https://captures.s3.us-east-1.amazonaws.com/selected/test.png"
        let result = try await UploadService.send(
            sample, filename: "test.png", approved: profile, active: { profile },
            credentials: { requested in
                XCTAssertEqual(requested, profile)
                return self.keys
            },
            transport: { request in
                XCTAssertEqual(request.url?.absoluteString, expected)
                XCTAssertEqual(request.httpBody, self.sample)
                XCTAssertNotNil(request.value(forHTTPHeaderField: "Authorization"))
                return (Data(), self.response())
            })
        XCTAssertEqual(result, expected)
    }

    func testSettingsChangesBeforeAndDuringCredentialLookupBlockSending() async throws {
        let approved = Profile(bucket: "captures")
        for changeBeforeLookup in [true, false] {
            var active = approved
            if changeBeforeLookup { active.bucket = "other-bucket" }
            var lookedUp = false
            do {
                _ = try await UploadService.send(
                    sample, filename: "test.png", approved: approved, active: { active },
                    credentials: { requested in
                        lookedUp = true
                        XCTAssertEqual(requested, approved)
                        active.link = .publicURL
                        return self.keys
                    },
                    transport: { _ in
                        XCTFail("Sent after settings changed")
                        return (Data(), self.response())
                    })
                XCTFail("Expected a new confirmation")
            } catch let error as UploadService.Failure {
                XCTAssertTrue(error.localizedDescription.contains("settings changed"))
            }
            XCTAssertEqual(lookedUp, !changeBeforeLookup)
        }
    }

    func testCancellationDuringCredentialLookupBlocksSending() async throws {
        let profile = Profile(bucket: "captures")
        let task = Task {
            try await UploadService.send(
                sample, filename: "test.png", approved: profile, active: { profile },
                credentials: { _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return self.keys
                },
                transport: { _ in
                    XCTFail("Sent after cancellation")
                    return (Data(), self.response())
                })
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
    }

    @MainActor func testDeclinedConfirmationDoesNotDeliverOrReserveClipboard() async {
        let profile = Profile(provider: .https, endpoint: "https://example.org/upload")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let pending = ClipboardWrite(board)
        let delivered = await Application.performActions(
            ["upload"],
            reportError: { error in
                XCTAssertTrue(error is CancellationError)
            }
        ) { _ in
            _ = try await Output.upload(
                profile: profile,
                confirm: { text in
                    XCTAssertTrue(text.contains("example.org"))
                    return false
                }, clipboard: { ClipboardWrite(board) }
            ) { _ in
                XCTFail("Sent after declining confirmation")
                return "Upload complete."
            }
        }
        XCTAssertFalse(delivered)
        XCTAssertTrue(pending.isCurrent)
    }

    @MainActor func testReturnedLinkOnlyReplacesUnchangedClipboard() async throws {
        let profile = Profile(provider: .https, endpoint: "https://example.org/upload")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let link = "https://cdn.example.org/image.png"
        for changed in [false, true] {
            let message = try await Output.upload(
                profile: profile, confirm: { _ in true }, clipboard: { ClipboardWrite(board) }
            ) { approved in
                XCTAssertEqual(approved, profile)
                if changed {
                    board.clearContents()
                    XCTAssertTrue(board.setString("newer copy", forType: .string))
                }
                return link
            }
            XCTAssertEqual(message, changed ? "Upload complete" : "Upload link copied")
            XCTAssertEqual(board.string(forType: .string), changed ? "newer copy" : link)
        }
    }

    @MainActor func testUploadOffersRecoveryAfterFailedRecognitionSupersedesCopy() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let profile = Profile(provider: .https, endpoint: "https://example.org/upload")
        let link = "https://cdn.example.org/approved.png"
        for accept in [false, true] {
            board.clearContents()
            XCTAssertTrue(board.setString("draft", forType: .string))
            var prompted = false
            let message = try await Output.upload(
                profile: profile, confirm: { _ in true }, clipboard: { ClipboardWrite(board) },
                recoverLink: {
                    prompted = true
                    XCTAssertEqual(board.string(forType: .string), "draft")
                    return accept
                }
            ) { _ in
                // Recognition reserved the clipboard but found no text.
                _ = ClipboardWrite(board)
                return link
            }
            XCTAssertTrue(prompted)
            XCTAssertEqual(message, accept ? "Upload link copied" : "Upload complete")
            XCTAssertEqual(board.string(forType: .string), accept ? link : "draft")
        }
    }

    func testStoredSecretsStayOutOfDefaultsAndCannotFollowAnEndpointChange() throws {
        let original = Profile(provider: .https, endpoint: "https://example.org/upload", useBearer: true)
        let token = Credentials(bearer: "test-credential")
        let client = try Client(original, credentials: token)
        let defaults = try JSONEncoder().encode(client.profile)
        XCTAssertFalse(String(decoding: defaults, as: UTF8.self).contains(token.bearer))

        // Round-trip the Keychain payload in memory without opening the user's Keychain.
        let payload = try JSONEncoder().encode(UploadService.SavedCredentials(client))
        let stored = try JSONDecoder().decode(UploadService.SavedCredentials.self, from: payload)
        XCTAssertEqual(try stored.keys(for: original.destination()), token)
        var changed = original
        for url in [
            "https://other.example.org/upload", "https://example.org/other", "https://example.org:8443/upload",
        ] {
            changed.endpoint = url
            XCTAssertThrowsError(try stored.keys(for: changed.destination()))
        }
        let s3 = Profile(bucket: "screenshots")
        let item = try UploadService.SavedCredentials(Client(s3, credentials: keys))
        var other = s3
        other.prefix = "new folder"
        XCTAssertEqual(try item.keys(for: other.destination()), keys)
        other.bucket = "other-screenshots"
        XCTAssertThrowsError(try item.keys(for: other.destination()))
    }

    func testAWSPresignedGETExample() throws {
        // https://docs.aws.amazon.com/AmazonS3/latest/developerguide/sigv4-query-string-auth.html
        let signer = UploadService.S3Signer(region: "us-east-1", keys: keys, date: date)
        let url = try XCTUnwrap(URL(string: "https://examplebucket.s3.amazonaws.com/test.txt"))
        let signed = try signer.presignedGET(url, expires: 86400)
        XCTAssertEqual(
            signed.absoluteString,
            url.absoluteString
                + "?X-Amz-Algorithm=AWS4-HMAC-SHA256"
                + "&X-Amz-Credential=AKIAIOSFODNN7EXAMPLE%2F20130524%2Fus-east-1%2Fs3%2Faws4_request"
                + "&X-Amz-Date=20130524T000000Z&X-Amz-Expires=86400&X-Amz-SignedHeaders=host"
                + "&X-Amz-Signature=aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404")
        for invalid in [-1, 0, 604801] {
            XCTAssertThrowsError(try signer.presignedGET(url, expires: invalid))
        }
        XCTAssertNoThrow(try signer.presignedGET(url, expires: 1))
        XCTAssertNoThrow(try signer.presignedGET(url, expires: 604800))
    }

    func testPUTSignsEncodedObjectPathPortPayloadAndTemporaryCredentials() throws {
        let profile = Profile(
            endpoint: "https://Storage.example.org:9443/proxy/s3/", bucket: "test-bucket",
            region: "auto", prefix: "/Images/Full size/", expiration: 900)
        var temporary = keys
        temporary.sessionToken = "abc+/="
        let client = try Client(profile, credentials: temporary)
        let request = try client.upload(sample, filename: "猫+#%?!.png", now: date)
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.httpBody, sample)
        XCTAssertEqual(
            request.url?.absoluteString,
            "https://storage.example.org:9443/proxy/s3/test-bucket/Images/Full%20size/%E7%8C%AB%2B%23%25%3F%21.png")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "image/png")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-amz-security-token"), "abc+/=")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-amz-date"), "20130524T000000Z")
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "x-amz-content-sha256"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        // Independent HMAC-SHA256 fixture for the exact path and headers above.
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Authorization"),
            "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/auto/s3/aws4_request, "
                + "SignedHeaders=content-type;host;x-amz-content-sha256;x-amz-date;x-amz-security-token, "
                + "Signature=4afc4aae27a60dea683527eb7e475adec77c11d2b6da8d236f4f75948d3e63bf")
        let link = try client.result(for: request, body: Data(), response: response(), now: date)
        XCTAssertTrue(link.hasPrefix(try XCTUnwrap(request.url).absoluteString + "?"))
        XCTAssertTrue(link.contains("X-Amz-Expires=900&X-Amz-Security-Token=abc%2B%2F%3D"))
        XCTAssertFalse(link.contains(keys.secret))
    }

    func testS3ProbeIsSignedAndBodyless() throws {
        let client = try Client(Profile(bucket: "examplebucket", prefix: "ignored"), credentials: keys)
        let probe = try client.probe(now: date)
        XCTAssertEqual(probe.httpMethod, "HEAD")
        XCTAssertNil(probe.httpBody)
        XCTAssertEqual(probe.url?.absoluteString, "https://examplebucket.s3.us-east-1.amazonaws.com/")
        let auth = try XCTUnwrap(probe.value(forHTTPHeaderField: "Authorization"))
        XCTAssertTrue(auth.hasSuffix("Signature=9f1978c34131f27758b7aee56f83d818948be717c4261e28cc3d99dfd29e0051"))
    }

    func testPublicAndNoLinkModesLeaveACLAlone() throws {
        for mode in [UploadService.Link.publicURL, .none] {
            let profile = Profile(bucket: "images.example", region: "ap-south-1", prefix: "a//b", link: mode)
            let client = try Client(profile, credentials: keys)
            let request = try client.upload(sample, filename: "x.png")
            let expected = "https://s3.ap-south-1.amazonaws.com/images.example/a//b/x.png"
            XCTAssertEqual(request.url?.absoluteString, expected)
            XCTAssertNil(request.value(forHTTPHeaderField: "x-amz-acl"))
            let result = try client.result(for: request, body: Data(), response: response())
            XCTAssertEqual(result, mode == .publicURL ? expected : "Upload complete.")
        }
    }

    func testInvalidS3SettingsAndUnsafeNames() throws {
        for bucket in ["", "..", "a..b", "path/other", "UPPER", "user@host", "-example", "fake:443"] {
            XCTAssertThrowsError(try Profile(bucket: bucket).destination(), bucket)
        }
        XCTAssertThrowsError(try Profile(bucket: "bucket", region: "test/other").destination())
        XCTAssertThrowsError(try Profile(bucket: "bucket", prefix: "foo/../outside").destination())
        XCTAssertThrowsError(try Profile(bucket: "bucket", expiration: 604801).destination())
        let profile = Profile(bucket: "examplebucket")
        XCTAssertThrowsError(try Client(profile, credentials: .init()))
        let client = try Client(profile, credentials: keys)
        XCTAssertThrowsError(try client.upload(Data(), filename: "x.png"))
        for name in ["", ".", "..", "../a", "x\\abc", "x\r\nInjected: bad", String(repeating: "猫", count: 342)] {
            XCTAssertThrowsError(try client.upload(sample, filename: name))
        }
    }

    func testRejectsInsecureAndAmbiguousEndpoints() {
        for text in [
            "http://example.org", "file:///tmp/file", "https:///no-host", "https://user:pass@example.org",
            "https://example.org?secret=1", "https://example.org#fragment", "https://example.org:70000",
            "https://example.org/%2e%2e/path", "https://example.org/%0D", "https://encoded%40host",
        ] {
            XCTAssertThrowsError(try Profile(provider: .https, endpoint: text).destination(), text)
            XCTAssertThrowsError(try Profile(endpoint: text, bucket: "bucket").destination(), text)
        }
    }

    func testMultipartAndHEADWithOptionalToken() throws {
        let png = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0, 255])
        for enabled in [true, false] {
            let profile = Profile(provider: .https, endpoint: "https://example.org/upload", useBearer: enabled)
            let client = try Client(profile, credentials: Credentials(bearer: "test.token"))
            let request = try client.upload(png, filename: "a\"b.png")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.absoluteString, profile.endpoint)
            let type = try XCTUnwrap(request.value(forHTTPHeaderField: "Content-Type"))
            XCTAssertTrue(type.hasPrefix("multipart/form-data; boundary="))
            let boundary = try XCTUnwrap(type.split(separator: "=").last)
            var expected = Data(
                "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a%22b.png\"\r\nContent-Type: image/png\r\n\r\n"
                    .utf8)
            expected.append(png)
            expected.append(Data("\r\n--\(boundary)--\r\n".utf8))
            XCTAssertEqual(request.httpBody, expected)
            let probe = try client.probe()
            XCTAssertEqual(probe.httpMethod, "HEAD")
            XCTAssertNil(probe.httpBody)
            for operation in [request, probe] {
                XCTAssertEqual(
                    operation.value(forHTTPHeaderField: "Authorization"), enabled ? "Bearer test.token" : nil)
            }
            XCTAssertThrowsError(try client.upload(png, filename: "a\r\nX-Test: injected"))
        }
        let profile = Profile(provider: .https, endpoint: "https://example.org/upload", useBearer: true)
        XCTAssertThrowsError(try Client(profile, credentials: Credentials(bearer: "abc\r\nInjected: x")))
    }

    func testOnlyHTTPSLinksOrFixedSuccessReturned() throws {
        let client = try Client(
            Profile(provider: .https, endpoint: "https://example.org/upload"), credentials: .init())
        let request = try client.upload(sample, filename: "capture.png")
        let link = "https://cdn.example.org/1.png?signature=abc"
        for text in ["\(link)\n", "{\"url\":\"\(link)\"}"] {
            XCTAssertEqual(try client.result(for: request, body: Data(text.utf8), response: response()), link)
        }
        XCTAssertEqual(try client.result(for: request, body: Data(), response: response(201, location: link)), link)
        for text in [
            "", "<html>unexpected</html>", "file:///tmp/file", "http://insecure.org",
            "https://abc:secret@example.org/image", "https://example.org/x\nother",
        ] {
            XCTAssertEqual(
                try client.result(for: request, body: Data(text.utf8), response: response()), "Upload complete.")
        }
    }

    func testRedirectsAreDeclinedAndErrorsAreReported() throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let request = URLRequest(url: try XCTUnwrap(URL(string: "https://other.example.org")))
        let task = session.dataTask(with: request)  // Suspended throughout, never resumed.
        var called = false
        UploadService.NoRedirects().urlSession(
            session, task: task, willPerformHTTPRedirection: response(307),
            newRequest: request
        ) { next in
            XCTAssertNil(next)
            called = true
        }
        XCTAssertTrue(called)
        for status in [301, 302, 303, 307, 308, 400, 401, 403, 404, 405, 413, 500] {
            XCTAssertThrowsError(try UploadService.check(response(status), probe: false))
        }
        XCTAssertThrowsError(try UploadService.check(response(405), probe: true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("HEAD"))
        }
        for status in [200, 201, 204] {
            XCTAssertNoThrow(try UploadService.check(response(status), probe: false))
        }
    }

    private func response(_ status: Int = 200, location: String? = nil) -> HTTPURLResponse {
        HTTPURLResponse(
            url: URL(string: "https://example.org/upload")!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: location.map { ["Location": $0] })!
    }
}
