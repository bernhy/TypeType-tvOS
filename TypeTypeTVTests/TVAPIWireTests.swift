import Foundation
import XCTest
@testable import TypeTypeTV

private final class TVAPIWireProtocol: URLProtocol {
    static let lock = NSLock()
    static var resolvers: [String: (URLRequest) -> (Int, Data)] = [:]
    static var headers: [String: [String: String]] = [:]

    static func install(
        host: String, headers responseHeaders: [String: String] = [:],
        _ next: @escaping (URLRequest) -> (Int, Data)
    ) {
        lock.lock()
        resolvers[host] = next
        headers[host] = responseHeaders
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    /// URLSession may turn an upload's httpBody into httpBodyStream before
    /// forwarding it to a custom URLProtocol on Apple's tvOS simulator.
    /// Preserve the bytes so contract tests can check the actual JSON body.
    private func requestWithMaterializedBody() -> URLRequest {
        var copy = request
        guard copy.httpBody == nil, let stream = copy.httpBodyStream else {
            return copy
        }
        stream.open()
        defer { stream.close() }
        var payload = Data()
        var chunk = [UInt8](repeating: 0, count: 8_192)
        while payload.count < 1_048_576 {
            let length = chunk.withUnsafeMutableBufferPointer {
                stream.read($0.baseAddress!, maxLength: $0.count)
            }
            if length <= 0 { break }
            payload.append(contentsOf: chunk.prefix(length))
        }
        copy.httpBody = payload
        return copy
    }

    override func startLoading() {
        Self.lock.lock()
        let callback = request.url?.host.flatMap { Self.resolvers[$0] }
        let extraHeaders = request.url?.host.flatMap { Self.headers[$0] } ?? [:]
        Self.lock.unlock()
        guard let url = request.url, let callback else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let observedRequest = requestWithMaterializedBody()
        let (status, body) = callback(observedRequest)
        print("TVWIRE \(request.httpMethod ?? "?") \(url.path) status \(status) bytes \(body.count) requestBytes \(observedRequest.httpBody?.count ?? -1)")
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": "application/json",
                "Content-Length": String(body.count),
                "Cache-Control": "no-store"
            ].merging(extraHeaders) { _, new in new }
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class TVAPIWireTests: XCTestCase {
    private func fixtureAPI(host: String, token: String = "fixture-token") throws -> TypeTypeAPI {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TVAPIWireProtocol.self]
        return try TypeTypeAPI(
            address: "https://\(host)", session: URLSession(configuration: config),
            token: token
        )
    }

    func testComponentVersionsUseOfficialProxyRoutesAndIsolateFailures() async throws {
        let host = "component-versions-wire.invalid"
        let api = try fixtureAPI(host: host)
        final class Requests {
            let lock = NSLock()
            var paths: Set<String> = []
        }
        let requests = Requests()
        TVAPIWireProtocol.install(host: host) { request in
            let path = request.url?.path ?? ""
            requests.lock.lock()
            requests.paths.insert(path)
            requests.lock.unlock()
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            let label = path.split(separator: "/").last.map(String.init) ?? ""
            switch path {
            case "/api/version/live": return (404, Data())
            case "/api/version/downloader": return (503, Data())
            case "/api/version/token": return (200, Data(#"{"service":"token"}"#.utf8))
            case "/api/version/web", "/api/version/server", "/api/version/recommender":
                let version = label == "web" ? "1.25.0-rc.4" :
                    (label == "server" ? "1.25.0-rc.8" : "1.24.1")
                return (200, Data("""
                    {"service":"\(label)","version":"\(version)",
                    "revision":"0123456789abcdef","shortRevision":"0123456",
                    "buildTime":"2026-12-27T11:18:29Z"}
                    """.utf8))
            default:
                XCTFail("Unexpected version route: \(path)")
                return (400, Data())
            }
        }
        let versions = await api.componentVersions()
        XCTAssertEqual(versions[.frontend]?.version, "1.25.0-rc.4")
        XCTAssertEqual(versions[.server]?.version, "1.25.0-rc.8")
        XCTAssertEqual(versions[.recommender]?.version, "1.24.1")
        XCTAssertEqual(versions[.server]?.revision, "0123456789abcdef")
        XCTAssertEqual(versions[.server]?.buildTime, "2026-12-27T11:18:29Z")
        XCTAssertNil(versions[.token])
        XCTAssertNil(versions[.downloader])
        XCTAssertNil(versions[.live])
        XCTAssertEqual(requests.paths, Set(["web", "server", "token", "downloader",
            "live", "recommender"].map { "/api/version/" + $0 }))
        XCTAssertTrue(TVVersionComponent.live.isOptional)
        XCTAssertTrue(TVVersionComponent.recommender.isOptional)
        XCTAssertFalse(TVVersionComponent.token.isOptional)
    }

    @MainActor
    func testServerAvailabilityDistinguishesGatewayFailureFromRecoveredInstance() async throws {
        let host = "server-reachability-wire.invalid"
        let api = try fixtureAPI(host: host)
        let availability = TVServerAvailability()
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.url?.path, "/api/instance")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return (503, Data())
        }
        let unavailable = await availability.check(api: api)
        XCTAssertFalse(unavailable)
        XCTAssertTrue(availability.isUnavailable(api.origin))

        TVAPIWireProtocol.install(host: host) { _ in
            return (200, Data(#"{"name":"TypeType","version":"1.24.0","apiVersion":1}"#.utf8))
        }
        let recovered = await availability.check(api: api, force: true)
        XCTAssertTrue(recovered)
        XCTAssertFalse(availability.isUnavailable(api.origin))
        XCTAssertEqual(availability.versionWarnings[api.origin], "1.24.0")
        availability.acknowledgeVersionWarning(for: api.origin)
        let stillReachable = await availability.check(api: api, force: true)
        XCTAssertTrue(stillReachable)
        XCTAssertNil(availability.versionWarnings[api.origin])
        TVAPIWireProtocol.install(host: host) { _ in
            (200, Data(#"{"name":"TypeType","version":"1.24.1","apiVersion":1}"#.utf8))
        }
        _ = await availability.check(api: api, force: true)
        XCTAssertNil(availability.versionWarnings[api.origin])
        TVAPIWireProtocol.install(host: host) { _ in
            (200, Data(#"{"name":"TypeType","version":"1.25.0","apiVersion":1}"#.utf8))
        }
        _ = await availability.check(api: api, force: true)
        XCTAssertNil(availability.versionWarnings[api.origin])

        // A new, older version is eligible for a warning, but an offline
        // or unauthorized response cannot keep an unconfirmed advisory alive.
        TVAPIWireProtocol.install(host: host) { _ in
            (200, Data(#"{"name":"TypeType","version":"1.23.9","apiVersion":1}"#.utf8))
        }
        _ = await availability.check(api: api, force: true)
        XCTAssertEqual(availability.versionWarnings[api.origin], "1.23.9")

        // A proxy's successful HTML page is not a TypeType instance.
        TVAPIWireProtocol.install(host: host) { _ in
            (200, Data("<html>Proxy page</html>".utf8))
        }
        let invalid = await availability.check(api: api, force: true)
        XCTAssertFalse(invalid)
        XCTAssertNil(availability.versionWarnings[api.origin])

        // Authentication problems are separate from transport outages.
        TVAPIWireProtocol.install(host: host) { _ in (401, Data()) }
        let unauthorized = await availability.check(api: api, force: true)
        XCTAssertTrue(unauthorized)
        XCTAssertFalse(availability.isUnavailable(api.origin))
    }

    func testServerCompatibilityVersionOrdering() {
        for version in ["1.23.9", "1.23.9+build.5", "1.24.0", "v1.24.1-rc.2", "1.24.1-rc.10"] {
            XCTAssertTrue(TVServerCompatibility.needsWarning(version), version)
        }
        for version in ["1.24.1", "v1.24.1+build", "1.24.2", "1.25.0-rc.2", "v1.25.0-rc.6", "1.25.0-rc.10", "1.25.0", "1.25.0+build", "1.26.0", "2.0.0", "dev", "", "v", "-", "v+metadata",
                        "1.23.9+", "1.23.9+bad+build", "1.23.9-01", "1.23.9-rc..1",
                        "1.23.9-?", "1.23.9.4", "01.23.9"] {
            XCTAssertFalse(TVServerCompatibility.needsWarning(version), version)
        }
    }

    func testServerAvailabilityOnlyProbesSuspectTransportFailures() {
        XCTAssertTrue(TVServerAvailability.warrantsProbe(URLError(.cannotConnectToHost)))
        XCTAssertTrue(TVServerAvailability.warrantsProbe(URLError(.timedOut)))
        XCTAssertTrue(TVServerAvailability.warrantsProbe(URLError(.notConnectedToInternet)))
        XCTAssertFalse(TVServerAvailability.warrantsProbe(URLError(.cancelled)))
        XCTAssertFalse(TVServerAvailability.warrantsProbe(TypeTypeError.http(401, "auth/me")))
        XCTAssertFalse(TVServerAvailability.warrantsProbe(TypeTypeError.videoUnavailable))
    }

    func testCommentTranslationUsesRawTextAndLanguage() async throws {
        let host = "comment-translation-wire.invalid"
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/api/comments/translate")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let body = try? JSONDecoder().decode([String: String].self,
                                                  from: request.httpBody ?? Data())
            XCTAssertEqual(body, ["text": "Great<br>video!", "language": "de"])
            return (200, Data(#"{"text":"Tolles<br>Video!"}"#.utf8))
        }
        let api = try fixtureAPI(host: host)
        let result = try await api.translateComment("Great<br>video!", language: "de")
        XCTAssertEqual(result, "Tolles<br>Video!")
        XCTAssertEqual(TVCommentText.plain(result), "Tolles\nVideo!")
    }

    func testDeviceLoginNameFallsBackToAccountProfile() async throws {
        let host = "device-login-name-wire.invalid"
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/api/profile/account")
            return (200, Data(#"{"name":"Test Member","email":"member@example.invalid"}"#.utf8))
        }
        let api = try fixtureAPI(host: host)
        let identity = TVAccountIdentity(id: "opaque-id", role: "user", publicUsername: nil)
        let label = await api.resolvedAccountLabel(identity, fallback: identity.id)
        XCTAssertEqual(label, "Test Member")
    }

    func testPublicHandleDoesNotRequireAccountLookup() async throws {
        let host = "device-login-public-handle.invalid"
        TVAPIWireProtocol.install(host: host) { _ in
            XCTFail("No profile lookup needed for public handle")
            return (500, Data())
        }
        let api = try fixtureAPI(host: host)
        let identity = TVAccountIdentity(id: "opaque-id", role: "user", publicUsername: "Member")
        let label = await api.resolvedAccountLabel(identity, fallback: nil, lookUp: true)
        XCTAssertEqual(label, "Member")
    }

    func testCommentTranslationAvailability() {
        XCTAssertFalse(TVCommentTranslationPolicy.canTranslate("😊 12:34", targetLanguage: "de"))
        XCTAssertFalse(TVCommentTranslationPolicy.canTranslate("https://example.invalid", targetLanguage: "de"))
        XCTAssertTrue(TVCommentTranslationPolicy.canTranslate("Hi", targetLanguage: "de"))
    }

    func test122GuestHistoryRequestsAreSuppressedBeforeTransport() async throws {
        let host = "guest-privacy-122.invalid"
        TVAPIWireProtocol.install(host: host) { _ in
            XCTFail("Guest history must not reach the server")
            return (500, Data())
        }
        let claims = Data(#"{"sub":"guest:example"}"#.utf8).base64EncodedString()
        let api = try fixtureAPI(host: host, token: "header." + claims + ".signature")
        XCTAssertTrue(api.isGuestSession)
        let video = VideoItem(id: "v", title: "Video", url: "https://youtu.be/abc123def45",
                              thumbnailUrl: nil, uploaderName: nil, duration: 300, isLive: false)
        let history = try await api.historyPage(offset: 0)
        let search = try await api.searchHistory()
        let saved = try await api.savedPosition(videoURL: video.url)
        let unchanged = await api.withProgress([video])
        XCTAssertTrue(history.isEmpty)
        XCTAssertTrue(search.isEmpty)
        XCTAssertNil(saved)
        XCTAssertEqual(unchanged, [video])
        try await api.addHistory(video: video, milliseconds: 1000)
        do {
            try await api.savePosition(videoURL: video.url, milliseconds: 1000)
            XCTFail("Guest must not report a successful progress write")
        } catch TypeTypeError.http(401, _) {}
        do {
            _ = try await api.addSearchHistory("test")
            XCTFail("Guest must not report a successful search write")
        } catch TypeTypeError.http(401, _) {}
    }

    func testGoAccountDeletionReadsOnlyIdentityAndProfilesBeforeConfirmation() async throws {
        let host = "account-delete-122.invalid"
        let lock = NSLock()
        var methods: [String] = []
        TVAPIWireProtocol.install(host: host) { request in
            lock.withLock { methods.append((request.httpMethod ?? "") + " " + (request.url?.path ?? "")) }
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/api/profile/account"):
                return (200, Data(#"{"managedByOidc":false}"#.utf8))
            case ("GET", "/api/profiles"):
                return (200, Data(#"{"profiles":[{"id":"owner"},{"id":"child"}],"activeProfileId":"owner"}"#.utf8))
            case ("DELETE", "/api/account"):
                let body = try? JSONDecoder().decode([String:String].self, from: request.httpBody ?? Data())
                XCTAssertEqual(body, ["currentPassword": "fixture-password"])
                return (204, Data())
            default:
                XCTFail("Unexpected request")
                return (404, Data())
            }
        }
        let api = try fixtureAPI(host: host)
        let info = try await api.accountDeletionInfo()
        XCTAssertEqual(info.profileIDs, Set(["owner", "child"]))
        XCTAssertEqual(Set(lock.withLock { methods }), Set(["GET /api/profile/account", "GET /api/profiles"]))
        try await api.deleteOwnAccount(info, confirmation: "fixture-password")
        XCTAssertEqual(lock.withLock { methods }.filter { $0.hasPrefix("DELETE") }, ["DELETE /api/account"])
    }

    func testGoAccountDeletionFailsSafelyWithoutACompleteProfileList() async throws {
        let host = "account-delete-invalid-profiles.invalid"
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.httpMethod, "GET")
            if request.url?.path == "/api/profile/account" {
                return (200, Data(#"{"managedByOidc":false}"#.utf8))
            }
            XCTAssertEqual(request.url?.path, "/api/profiles")
            return (200, Data(#"{"profiles":[],"activeProfileId":"missing"}"#.utf8))
        }
        let api = try fixtureAPI(host: host)
        do {
            _ = try await api.accountDeletionInfo()
            XCTFail("An invalid profile list must not authorize deletion")
        } catch TypeTypeError.unexpectedResponse {}
    }

    func testOfflineFormerServerNeverDeletesOrInvalidatesLocalLogin() async throws {
        let host = "inactive-offline-\(UUID().uuidString.lowercased()).invalid"
        let old = try XCTUnwrap(URL(string: "https://\(host)/"))
        let current = try XCTUnwrap(URL(string: "https://current-server.invalid/"))
        let credentials = TypeTypeCredentials.shared
        defer { _ = TVStoredAccountCleanup.delete(old, excluding: current) }
        guard credentials.save("saved-old-token", for: old) else {
            throw XCTSkip("Simulator Keychain unavailable")
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TVAPIWireProtocol.self]
        let session = URLSession(configuration: config)
        let login = TVInactiveLogin(
            origin: old, userID: nil, label: "Previous sign-in"
        )
        TVAPIWireProtocol.install(host: host) { _ in
            (503, Data(#"{"error":"Server temporarily unavailable"}"#.utf8))
        }
        let offline = await TVInactiveAccountChecker.check(
            login, currentOrigin: current, session: session
        )
        XCTAssertEqual(offline, .serverUnavailable)
        XCTAssertEqual(credentials.token(for: old), "saved-old-token")

        TVAPIWireProtocol.install(host: host) { _ in
            (401, Data(#"{"error":"Invalid token"}"#.utf8))
        }
        let expired = await TVInactiveAccountChecker.check(
            login, currentOrigin: current, session: session
        )
        XCTAssertEqual(expired, .signInRequired)
        XCTAssertEqual(credentials.token(for: old), "saved-old-token")
        // Never allow the checker to contact or mutate the current server.
        let blocked = await TVInactiveAccountChecker.check(
            login, currentOrigin: old, session: session
        )
        XCTAssertEqual(blocked, .storageFailure)
        XCTAssertEqual(credentials.token(for: old), "saved-old-token")
    }

    func testInactiveProfileRefreshIsExplicitAndPreservesCurrentServer() async throws {
        let oldHost = "inactive-refresh-\(UUID().uuidString.lowercased()).invalid"
        let old = try XCTUnwrap(URL(string: "https://\(oldHost)/"))
        let current = try XCTUnwrap(URL(string: "https://connected-\(UUID().uuidString.lowercased()).invalid/"))
        let credentials = TypeTypeCredentials.shared
        defer {
            _ = TVStoredAccountCleanup.delete(old, excluding: current)
            credentials.clear(for: current)
        }
        guard credentials.save("connected-access", for: current),
              credentials.save("expired-access", for: old),
              credentials.saveRefreshToken("old-refresh", for: old) else {
            throw XCTSkip("Simulator Keychain unavailable")
        }
        let member = TVAccountIdentity(
            id: "member-7", role: "user", publicUsername: "Member"
        )
        XCTAssertTrue(credentials.remember(
            member, token: "expired-access", displayIdentifier: nil, for: old
        ))

        // The real server returns a signed JWT; the client only reads
        // its unsigned subject for bookkeeping, not as authentication.
        let payload = Data(#"{"sub":"member-7","sid":"test-session"}"#.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let renewedToken = "e30.\(payload).signature"
        var refreshCalls = 0
        TVAPIWireProtocol.install(
            host: oldHost,
            headers: ["Set-Cookie": "refresh_token=rotated-refresh; Path=/; Secure; HttpOnly"]
        ) { request in
            switch request.url?.path {
            case "/api/auth/me":
                if request.value(forHTTPHeaderField: "Authorization") ==
                    "Bearer \(renewedToken)" {
                    return (200, Data(
                        #"{"id":"member-7","role":"user","publicUsername":"Member"}"#.utf8
                    ))
                }
                return (401, Data(#"{"error":"Invalid token"}"#.utf8))
            case "/api/auth/refresh":
                refreshCalls += 1
                XCTAssertEqual(request.httpMethod, "POST")
                let body = (try? JSONSerialization.jsonObject(
                    with: request.httpBody ?? Data()
                )) as? [String: String]
                XCTAssertEqual(body?["token"], "old-refresh")
                return (200, Data(#"{"accessToken":"\#(renewedToken)"}"#.utf8))
            default:
                XCTFail("Unexpected session check endpoint \(request.url?.path ?? "")")
                return (404, Data())
            }
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TVAPIWireProtocol.self]
        let session = URLSession(configuration: config)
        let login = TVInactiveLogin(
            origin: old, userID: "member-7", label: "Member"
        )
        // Checking is not triggered by listing the old server.
        let before = try TVStoredAccountCleanup.inactiveServers(excluding: current)
        XCTAssertTrue(before.contains { $0.origin == old })
        XCTAssertEqual(refreshCalls, 0)

        let result = await TVInactiveAccountChecker.check(
            login, currentOrigin: current, session: session
        )
        XCTAssertEqual(result, .renewed)
        XCTAssertEqual(refreshCalls, 1)
        XCTAssertEqual(credentials.profileAccessToken("member-7", for: old), renewedToken)
        XCTAssertEqual(credentials.profileRefreshToken("member-7", for: old),
                       "rotated-refresh")
        // This was the selected profile on the former server; keep its
        // legacy active slot consistent for reconnect without another login.
        XCTAssertEqual(credentials.token(for: old), renewedToken)
        XCTAssertEqual(credentials.refreshToken(for: old), "rotated-refresh")
        XCTAssertEqual(credentials.token(for: current), "connected-access")

        let rechecked = await TVInactiveAccountChecker.check(
            login, currentOrigin: current, session: session
        )
        XCTAssertEqual(rechecked, .valid)
        XCTAssertEqual(refreshCalls, 1)
    }

    func testSearchHistoryReadsPostsAndDeletesAccountRoutes() async throws {
        let host = "search-history-contract.example"
        let lock = NSLock()
        var methods: [String] = []
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.url?.path, "/api/search-history")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"),
                           "Bearer fixture-token")
            let method = request.httpMethod ?? ""
            lock.withLock { methods.append(method) }
            switch method {
            case "GET":
                let parts = URLComponents(url: request.url!,
                                          resolvingAgainstBaseURL: false)
                XCTAssertEqual(parts?.queryItems?.first(where: { $0.name == "page" })?.value, "1")
                XCTAssertEqual(parts?.queryItems?.first(where: { $0.name == "limit" })?.value, "8")
                return (200, Data(
                    #"[{"id":"server-1","term":"Original","searchedAt":1234}]"#.utf8
                ))
            case "POST":
                let json = (try? JSONSerialization.jsonObject(
                    with: request.httpBody ?? Data()
                )) as? [String: String]
                XCTAssertEqual(json?["term"], "Next search")
                return (201, Data(
                    #"{"id":"server-2","term":"Next search","searchedAt":1235}"#.utf8
                ))
            case "DELETE": return (204, Data())
            default:
                XCTFail("Unexpected search-history method \(method)")
                return (405, Data())
            }
        }
        let api = try fixtureAPI(host: host)
        let entries = try await api.searchHistory(limit: 8)
        XCTAssertEqual(entries.map(\.term), ["Original"])
        XCTAssertEqual(entries.first?.id, "server-1")
        let stored = try await api.addSearchHistory("  Next search  ")
        XCTAssertEqual(stored.term, "Next search")
        try await api.clearSearchHistory()
        XCTAssertEqual(lock.withLock { methods }, ["GET", "POST", "DELETE"])
    }

    func testSponsorBlockGlobalModeSavesBothFieldsInOneAtomicPut() async throws {
        let host = "sponsor-settings-atomic.example"
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.httpMethod, "PUT")
            XCTAssertEqual(request.url?.path, "/api/settings")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"),
                           "Bearer fixture-token")
            let fields = (try? JSONSerialization.jsonObject(
                with: request.httpBody ?? Data()
            )) as? [String: Any]
            XCTAssertEqual(fields?["sponsorBlockMode"] as? String, "disabled")
            let actions = fields?["sponsorBlockCategoryActions"] as? [String: String]
            XCTAssertEqual(actions?["sponsor"], "disabled")
            XCTAssertEqual(actions?["intro"], "disabled")
            XCTAssertEqual(fields?.count, 2)
            return (200, Data(#"{"sponsorBlockMode":"disabled","sponsorBlockCategoryActions":{"sponsor":"disabled","intro":"disabled"}}"#.utf8))
        }
        let api = try fixtureAPI(host: host)
        let settings = try await api.setAccountSettings([
            "sponsorBlockMode": .text("disabled"),
            "sponsorBlockCategoryActions":
                .actions(["sponsor": "disabled", "intro": "disabled"])
        ])
        XCTAssertEqual(settings.sponsorBlockMode, "disabled")
        XCTAssertEqual(settings.sponsorBlockCategoryActions?["sponsor"], "disabled")
    }

    func testMissingDeviceCodeRouteRemainsAnHTTPError() async throws {
        let host = "device-code-unsupported.example"
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/api/auth/device/start")
            return (404, Data(#"{"error":"Not Found"}"#.utf8))
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TVAPIWireProtocol.self]
        let session = URLSession(configuration: config)
        let api = try TypeTypeAPI(address: "https://\(host)", session: session)
        let service = SabrService(api: api, session: session)

        do {
            _ = try await service.deviceLoginStart()
            XCTFail("A missing device-code endpoint should have a helpful error")
        } catch SabrFailure.server(let status, _) {
            XCTAssertEqual(status, 404)
        }
    }

    func testDeviceCodeForbiddenDoesNotMasqueradeAsMissingServerFeature() async throws {
        let host = "device-code-disabled.example"
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.url?.path, "/api/auth/device/start")
            return (403, Data(#"{"code":"device_login_disabled"}"#.utf8))
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TVAPIWireProtocol.self]
        let session = URLSession(configuration: config)
        let api = try TypeTypeAPI(address: "https://\(host)", session: session)
        let service = SabrService(api: api, session: session)

        do {
            _ = try await service.deviceLoginStart()
            XCTFail("A disabled device-code API must preserve its HTTP error")
        } catch SabrFailure.server(let status, let path) {
            XCTAssertEqual(status, 403)
            XCTAssertEqual(path, TVL10n.value("login.deviceDisabled"))
        }
    }

    func testExpiredAccountJWTAutomaticallyRefreshesWithSavedCookie() async throws {
        let host = "refresh-token-contract.example"
        let origin = try TypeTypeAPI(address: "https://" + host).origin
        let store = TypeTypeCredentials.shared
        store.clear(for: origin)
        guard store.save("expired-jwt", for: origin),
              store.saveRefreshToken("old-refresh-secret", for: origin) else {
            throw XCTSkip("Simulator Keychain not available")
        }
        defer { store.clear(for: origin) }

        let lock = NSLock()
        var routes: [(String, String, String?, String?)] = []
        TVAPIWireProtocol.install(
            host: host,
            headers: ["Set-Cookie":
                "refresh_token=rotated-secret; Path=/; HttpOnly; Secure; SameSite=Lax"]
        ) { request in
            let path = request.url?.path ?? ""
            let json = (try? JSONSerialization.jsonObject(
                with: request.httpBody ?? Data()
            )) as? [String: String]
            lock.withLock {
                routes.append((request.httpMethod ?? "", path,
                               request.value(forHTTPHeaderField: "Authorization"),
                               json?["token"]))
            }
            if path == "/api/auth/refresh" {
                return (200, Data(#"{"accessToken":"renewed-jwt"}"#.utf8))
            }
            if path == "/api/auth/me" {
                let renewed = request.value(forHTTPHeaderField: "Authorization")
                    == "Bearer renewed-jwt"
                return (renewed ? 200 : 401,
                    Data(renewed
                        ? #"{"id":"member-42","role":"user","publicUsername":"tester"}"#.utf8
                        : #"{"error":"Invalid token"}"#.utf8))
            }
            return (404, Data())
        }
        let api = try fixtureAPI(host: host, token: "unused")
        // A test-only injected token must not silently mutate Keychain.
        do {
            _ = try await api.currentAccount()
            XCTFail("Injected tokens should not be automatically refreshed")
        } catch TypeTypeError.http(401, _) {}

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TVAPIWireProtocol.self]
        let realAccountAPI = try TypeTypeAPI(
            address: "https://" + host, session: URLSession(configuration: config)
        )
        let identity = try await realAccountAPI.currentAccount()
        XCTAssertEqual(identity?.id, "member-42")
        XCTAssertEqual(store.token(for: origin), "renewed-jwt")
        XCTAssertEqual(store.refreshToken(for: origin), "rotated-secret")
        let captured = lock.withLock { routes }
        XCTAssertTrue(captured.contains { $0.1 == "/api/auth/refresh" &&
            $0.3 == "old-refresh-secret" })
        XCTAssertTrue(captured.contains { $0.1 == "/api/auth/me" &&
            $0.2 == "Bearer renewed-jwt" })
    }

    func testPasswordLoginReadsRefreshCookieWithoutPersistingGuestBearer() async throws {
        TVAPIWireProtocol.install(
            host: "password-cookie.example",
            headers: ["Set-Cookie":
                "refresh_token=password-rotation; Path=/; HttpOnly; Secure; SameSite=Lax"]
        ) { request in
            guard request.url?.path == "/api/auth/login" else {
                return (404, Data())
            }
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return (200, Data(#"{"accessToken":"access-from-password"}"#.utf8))
        }
        let api = try fixtureAPI(host: "password-cookie.example")
        let result = try await api.passwordLoginSession(
            identifier: "user@example.org", password: "test"
        )
        XCTAssertEqual(result.accessToken, "access-from-password")
        XCTAssertEqual(result.refreshToken, "password-rotation")
    }

    func testPasswordLoginUsesIdentifierWithoutGuestBearer() async throws {
        let lock = NSLock()
        var captured: (String, String, String?, Data?)?
        TVAPIWireProtocol.install(host: "password-login.example") { request in
            lock.withLock {
                captured = (request.httpMethod ?? "", request.url?.path ?? "",
                            request.value(forHTTPHeaderField: "Authorization"), request.httpBody)
            }
            return (200, Data(#"{"accessToken":"account-access-token"}"#.utf8))
        }
        let api = try fixtureAPI(host: "password-login.example")
        let token = try await api.passwordLogin(
            identifier: "  member@example.com  ", password: "sample-password"
        )
        XCTAssertEqual(token, "account-access-token")
        let recorded = lock.withLock { captured }
        XCTAssertEqual(recorded?.0, "POST")
        XCTAssertEqual(recorded?.1, "/api/auth/login")
        XCTAssertNil(recorded?.2, "Existing guest bearer must not accompany password login")
        let json = try JSONSerialization.jsonObject(
            with: try XCTUnwrap(recorded?.3)
        ) as? [String: String]
        XCTAssertEqual(json?["identifier"], "member@example.com")
        XCTAssertEqual(json?["password"], "sample-password")
    }

    func testWatchedTogglePersistsExactMillisecondsOnTypeTypeServer() async throws {
        let lock = NSLock()
        var writes: [(String, String?, Int64)] = []
        TVAPIWireProtocol.install(host: "watched-progress.example") { request in
            let json = (try? JSONSerialization.jsonObject(
                with: request.httpBody ?? Data()
            )) as? [String: Int64]
            lock.withLock {
                writes.append((
                    request.httpMethod ?? "",
                    request.url?.query,
                    json?["position"] ?? -1
                ))
            }
            return (200, Data(#"{"videoUrl":"unused","position":0}"#.utf8))
        }
        let video = VideoItem(id: "video-1", title: "Sample",
                              url: "https://www.youtube.com/watch?v=abc123def45",
                              thumbnailUrl: nil, uploaderName: nil,
                              duration: 87, isLive: false)
        let api = try fixtureAPI(host: "watched-progress.example")
        try await api.setWatched(true, video: video)
        try await api.setWatched(false, video: video)
        let recorded = lock.withLock { writes }
        XCTAssertEqual(recorded.count, 2)
        XCTAssertEqual(recorded.map { $0.0 }, ["PUT", "PUT"])
        XCTAssertEqual(recorded.map { $0.2 }, [87_000, 0])
        XCTAssertTrue(recorded.allSatisfy { $0.1?.contains("url=") == true })
    }

    func testSubscriptionsAndChannelPagesUseCanonicalServerRoutes() async throws {
        let lock = NSLock()
        var requests: [(String, String, String?)] = []
        let channelURL = "https://www.youtube.com/channel/UCE_M8A5yxnLfW0KghEeajjw"
        TVAPIWireProtocol.install(host: "channels-list.example") { request in
            let path = request.url?.path ?? ""
            let params = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems ?? []
            let channel = params.first(where: { $0.name == "url" })?.value
            lock.withLock { requests.append((request.httpMethod ?? "", path, channel)) }
            if path == "/api/subscriptions" {
                return (200, Data(
                    #"[{"channelUrl":"https://www.youtube.com/channel/UCE_M8A5yxnLfW0KghEeajjw","name":"Apple","avatarUrl":"","subscribedAt":100}]"#.utf8
                ))
            }
            if path == "/api/channel" {
                return (200, Data(
                    #"{"name":"Apple","description":"Tech","avatarUrl":"","bannerUrl":"","videos":[{"id":"v1","url":"https://youtu.be/abc123def45","title":"News","viewCount":135000,"publishedAt":1800000000000,"requiresMembership":true}],"nextpage":"page2"}"#.utf8
                ))
            }
            return (404, Data())
        }
        let api = try fixtureAPI(host: "channels-list.example")
        let subscriptions = try await api.subscriptions()
        XCTAssertEqual(subscriptions.count, 1)
        XCTAssertEqual(subscriptions[0].channelUrl, channelURL)
        let channel = try await api.channel(channelURL)
        XCTAssertEqual(channel.name, "Apple")
        XCTAssertEqual(channel.videos.first?.requiresMembership, true)
        XCTAssertEqual(channel.nextpage, "page2")
        _ = try await api.channel(channelURL, nextpage: "page2")
        let recorded = lock.withLock { requests }
        XCTAssertEqual(recorded.map { $0.1 },
                       ["/api/subscriptions", "/api/channel", "/api/channel"])
        XCTAssertEqual(recorded[1].2, channelURL)
        XCTAssertEqual(recorded[2].2, channelURL)
    }

    func testSubscriptionFeedOrderIsSentForEveryCursorPage() async throws {
        let lock = NSLock()
        var seenQueries: [String] = []
        TVAPIWireProtocol.install(host: "subscription-sort.example") { request in
            lock.withLock { seenQueries.append(request.url?.query ?? "") }
            return (200, Data(#"{"videos":[],"nextpage":null}"#.utf8))
        }
        let api = try fixtureAPI(host: "subscription-sort.example")
        _ = try await api.subscriptionFeed(order: .oldest)
        _ = try await api.subscriptionFeed(cursor: "next-page", order: .oldest)
        _ = try await api.subscriptionFeed()
        let urls = lock.withLock { seenQueries }
        XCTAssertEqual(urls.count, 3)
        func value(_ query: String, _ key: String) -> String? {
            URLComponents(string: "https://example.invalid/?" + query)?
                .queryItems?.first(where: { $0.name == key })?.value
        }
        XCTAssertEqual(value(urls[0], "order"), "oldest")
        XCTAssertEqual(value(urls[1], "order"), "oldest")
        XCTAssertEqual(value(urls[1], "cursor"), "next-page")
        XCTAssertEqual(value(urls[2], "order"), "newest")
    }

    func testRecommendationsForwardServerCursor() async throws {
        let lock = NSLock()
        var queries: [String] = []
        TVAPIWireProtocol.install(host: "recommendations-page.example") { request in
            lock.withLock { queries.append(request.url?.query ?? "") }
            return (200, Data(
                #"{"items":[{"id":"vid","title":"Video","url":"https://youtu.be/abc123def45"}],"nextCursor":"third-page","hasMore":true}"#.utf8
            ))
        }
        let api = try fixtureAPI(host: "recommendations-page.example")
        let page = try await api.home(cursor: "second-page", limit: 30)
        XCTAssertEqual(page.items.count, 1)
        XCTAssertEqual(page.nextCursor, "third-page")
        XCTAssertEqual(page.hasMore, true)
        let query = try XCTUnwrap(lock.withLock { queries.last })
        let parameters = URLComponents(string: "https://example.invalid/?" + query)?.queryItems ?? []
        XCTAssertEqual(parameters.first(where: { $0.name == "cursor" })?.value, "second-page")
        XCTAssertEqual(parameters.first(where: { $0.name == "limit" })?.value, "30")
    }

    @MainActor
    func testHomePagingUsesEveryOpaqueCursorUntilVisibleResults() async throws {
        let lock = NSLock()
        var cursors: [String?] = []
        TVAPIWireProtocol.install(host: "recommendations-filtered.example") { request in
            let cursor = request.url.flatMap {
                URLComponents(url: $0, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "cursor" })?.value
            }
            lock.withLock { cursors.append(cursor) }
            switch cursor {
            case nil:
                return (200, Data(#"{"items":[],"nextCursor":"rec.A-_2","hasMore":true}"#.utf8))
            case "rec.A-_2":
                return (200, Data(#"{"items":[{"id":"hidden","title":"Short","url":"https://youtu.be/hidden00001","isShortFormContent":true}],"nextCursor":"rec.B-_3","hasMore":true}"#.utf8))
            case "rec.B-_3":
                return (200, Data(#"{"items":[{"id":"visible","title":"Video","url":"https://youtu.be/visible0001"}],"nextCursor":null,"hasMore":false}"#.utf8))
            default:
                return (400, Data())
            }
        }
        let api = try fixtureAPI(host: "recommendations-filtered.example")
        let batch = try await TVHomePagingPolicy.collect(
            after: nil, isVisible: { $0.contains { !$0.isShort } },
            fetch: { try await api.home(cursor: $0) }
        )
        XCTAssertEqual(lock.withLock { cursors }, [nil, "rec.A-_2", "rec.B-_3"])
        XCTAssertEqual(batch.items.map(\.id), ["hidden", "visible"])
        XCTAssertTrue(batch.hasVisibleItems)
        XCTAssertNil(batch.nextCursor)
    }

    func testPasswordLoginRejectsIncorrectCredentials() async throws {
        TVAPIWireProtocol.install(host: "password-reject.example") { _ in
            (401, Data(#"{"error":"Invalid credentials"}"#.utf8))
        }
        let api = try fixtureAPI(host: "password-reject.example")
        do {
            _ = try await api.passwordLogin(identifier: "member", password: "wrong")
            XCTFail("Unauthorized login should fail")
        } catch TypeTypeError.loginInvalidCredentials {
            // Expected.
        }
    }

    func testCurrentAccountDistinguishesGuestFromSignedInUser() async throws {
        let lock = NSLock()
        var captured: [(String, String?)] = []
        TVAPIWireProtocol.install(host: "guest-identity.example") { request in
            lock.lock()
            captured.append((request.url?.path ?? "",
                             request.value(forHTTPHeaderField: "Authorization")))
            lock.unlock()
            return (200, Data(#"{"id":"guest:opaque","role":"guest","publicUsername":null}"#.utf8))
        }
        TVAPIWireProtocol.install(host: "member-identity.example") { request in
            lock.lock()
            captured.append((request.url?.path ?? "",
                             request.value(forHTTPHeaderField: "Authorization")))
            lock.unlock()
            return (200, Data(#"{"id":"member-42","role":"user","publicUsername":"tester"}"#.utf8))
        }
        let guest = try await fixtureAPI(host: "guest-identity.example").currentAccount()
        XCTAssertEqual(guest?.isGuest, true)
        XCTAssertNil(guest?.visibleName)
        let member = try await fixtureAPI(host: "member-identity.example").currentAccount()
        XCTAssertEqual(member?.isGuest, false)
        XCTAssertEqual(member?.visibleName, "tester")
        let observed = lock.withLock { captured }
        XCTAssertEqual(observed.count, 2)
        XCTAssertTrue(observed.allSatisfy {
            $0.0 == "/api/auth/me" && $0.1 == "Bearer fixture-token"
        })
    }

    func testCurrentAccountDoesNotTreatExpiredTokenAsGuest() async throws {
        TVAPIWireProtocol.install(host: "expired-identity.example") { _ in
            (401, Data(#"{"error":"Invalid token"}"#.utf8))
        }
        do {
            _ = try await fixtureAPI(host: "expired-identity.example").currentAccount()
            XCTFail("Expired account sessions must not be displayed as guests")
        } catch TypeTypeError.http(let status, let path) {
            XCTAssertEqual(status, 401)
            XCTAssertEqual(path, "auth/me")
        }
    }

    func testSettingsAndProgressUseRealServerMethods() async throws {
        let lock = NSLock()
        var records: [(String, String, String, String?, Data?)] = []
        TVAPIWireProtocol.install(host: "settings.example") { request in
            let url = request.url!
            lock.lock()
            records.append((
                request.httpMethod ?? "", url.path, url.absoluteString,
                request.value(forHTTPHeaderField: "Authorization"), request.httpBody
            ))
            lock.unlock()
            if url.path == "/api/settings" {
                return (200, Data(
                    #"{"disableWatchHistory":false,"subtitlesEnabled":true,"defaultQuality":"1080p"}"#.utf8
                ))
            }
            if request.httpMethod == "GET" {
                return (200, Data(#"{"videoUrl":"v","position":87654}"#.utf8))
            }
            return (200, Data("{}".utf8))
        }
        let api = try fixtureAPI(host: "settings.example")
        let loaded = try await api.accountSettings()
        XCTAssertEqual(loaded.defaultQuality, "1080p")
        XCTAssertEqual(loaded.subtitlesEnabled, true)
        _ = try await api.setAccountSetting("hideShorts", value: .boolean(true))
        let videoURL = "https://www.youtube.com/watch?v=abc123def45"
        let resumed = try await api.savedPosition(videoURL: videoURL)
        XCTAssertEqual(resumed, 87_654)
        try await api.savePosition(videoURL: videoURL, milliseconds: 90_500)
        let video = VideoItem(
            id: videoURL, title: "Video", url: videoURL,
            thumbnailUrl: nil, uploaderName: nil, duration: 300, isLive: false
        )
        try await api.addHistory(video: video, milliseconds: 90_500)
        let captured = lock.withLock { records }
        XCTAssertEqual(captured.map { $0.0 }, ["GET","PUT","GET","PUT","POST"])
        XCTAssertTrue(captured.allSatisfy { $0.3 == "Bearer fixture-token" })
        XCTAssertEqual(captured[0].1, "/api/settings")
        XCTAssertEqual(captured[1].1, "/api/settings")
        XCTAssertTrue(captured[2].2.contains("%3Fv="))
        XCTAssertTrue(captured[3].2.contains("progress?url="))
        XCTAssertEqual(captured[4].1, "/api/history")
        let settingsBody = try JSONSerialization.jsonObject(
            with: captured[1].4 ?? Data()
        ) as? [String: Any]
        XCTAssertEqual(settingsBody?["hideShorts"] as? Bool, true)
        let progressBody = try JSONSerialization.jsonObject(
            with: captured[3].4 ?? Data()
        ) as? [String: Any]
        XCTAssertEqual(progressBody?["position"] as? Int, 90_500)
    }
    func testInstanceHomeAndSearchPathsUseApiDirectory() async throws {
        TVAPIWireProtocol.install(host: "browse.example") { request in
            guard request.httpMethod == "GET" else { return (405, Data()) }
            guard let url = request.url,
                  let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                return (400, Data())
            }
            switch url.path {
            case "/api/instance":
                return (200, Data(
                    #"{"name":"TypeType","version":"1","apiVersion":1}"#.utf8
                ))
            case "/api/recommendations/home":
                guard parts.queryItems?.contains(where: {
                    $0.name == "service" && $0.value == "0"
                }) == true else { return (400, Data()) }
                return (200, Data(#"{"items":[],"hasMore":false}"#.utf8))
            case "/api/search":
                guard parts.queryItems?.contains(where: {
                    $0.name == "q" && $0.value == "test"
                }) == true else { return (400, Data()) }
                return (200, Data(#"{"items":[]}"#.utf8))
            default: return (404, Data())
            }
        }
        let api = try fixtureAPI(host: "browse.example")
        try await api.validate()
        let home = try await api.home()
        XCTAssertTrue(home.items.isEmpty)
        let results = try await api.search("test")
        XCTAssertTrue(results.items.isEmpty)
    }

    func testFavoritesAndWatchLaterUseAuthenticatedWrites() async throws {
        let lock = NSLock()
        var requests: [(String, String, String?)] = []
        var favoriteSaved = false
        var laterSaved = false
        let videoURL = "https://www.youtube.com/watch?v=abc123def45"
        TVAPIWireProtocol.install(host: "actions.example") { request in
            guard let url = request.url else { return (400, Data()) }
            let method = request.httpMethod ?? ""
            let path = url.path
            lock.lock()
            requests.append((
                method, URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .percentEncodedPath ?? "",
                request.value(forHTTPHeaderField: "Authorization")
            ))
            var status = 204
            var body = Data()
            if method == "GET" && path == "/api/favorites" {
                status = 200
                body = favoriteSaved
                    ? Data("[{\"videoUrl\":\"\(videoURL)\",\"title\":\"Video\",\"thumbnail\":\"\",\"channelName\":\"\",\"duration\":120}]".utf8)
                    : Data("[]".utf8)
            } else if method == "GET" && path == "/api/watch-later" {
                status = 200
                body = laterSaved
                    ? Data("[{\"url\":\"\(videoURL)\",\"title\":\"Video\",\"thumbnail\":\"\",\"channelName\":\"\",\"duration\":120}]".utf8)
                    : Data("[]".utf8)
            } else if path.hasPrefix("/api/favorites/") {
                favoriteSaved = method == "POST"
            } else if path == "/api/watch-later" && method == "POST" {
                laterSaved = true
            } else if path.hasPrefix("/api/watch-later/") && method == "DELETE" {
                laterSaved = false
            }
            lock.unlock()
            return (status, body)
        }
        let api = try fixtureAPI(host: "actions.example")
        let video = VideoItem(id: videoURL, title: "Video", url: videoURL,
            thumbnailUrl: nil, uploaderName: nil, duration: 120, isLive: false)
        try await api.setFavorite(videoURL: videoURL, enabled: true)
        try await api.setFavorite(videoURL: videoURL, enabled: false)
        try await api.setWatchLater(video: video, enabled: true)
        try await api.setWatchLater(video: video, enabled: false)
        let logged = lock.withLock { requests }
        XCTAssertEqual(logged.map { $0.0 }, ["POST", "DELETE", "POST", "DELETE"])
        XCTAssertTrue(logged.allSatisfy { $0.2 == "Bearer fixture-token" })
        XCTAssertTrue(logged[0].1.hasPrefix("/api/favorites/"))
        XCTAssertTrue(logged[1].1.contains("%3Fv="))
        XCTAssertEqual(logged[2].1, "/api/watch-later")
        XCTAssertTrue(logged[3].1.hasPrefix("/api/watch-later/"))
    }

    @MainActor
    func testLibraryActionsResolveSavedYoutubeAliasFromSharedSnapshot() async throws {
        let lock = NSLock()
        var writes: [(String, String)] = []
        let storedURL = "https://www.youtube.com/watch?v=abc123def45"
        let alias = "https://youtu.be/abc123def45"
        TVAPIWireProtocol.install(host: "alias-actions.example") { request in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""
            if method == "GET" && path == "/api/favorites" {
                return (200, Data("[{\"videoUrl\":\"\(storedURL)\",\"title\":\"Video\",\"thumbnail\":\"\",\"channelName\":\"\",\"duration\":120}]".utf8))
            }
            if method == "GET" && path == "/api/watch-later" {
                return (200, Data("[{\"url\":\"\(storedURL)\"}]".utf8))
            }
            if method == "GET" && path == "/api/dislikes" { return (200, Data("[]".utf8)) }
            lock.withLock { writes.append((method, path)) }
            return (204, Data())
        }
        let api = try fixtureAPI(host: "alias-actions.example")
        let video = VideoItem(id: alias, title: "Video", url: alias,
                              thumbnailUrl: nil, uploaderName: nil,
                              duration: 120, isLive: false)
        let reactions = TVFavoriteMembership.shared
        let later = TVWatchLaterMembership.shared
        reactions.invalidate()
        later.invalidate()
        defer { reactions.invalidate(); later.invalidate() }
        await reactions.ensureLoaded(api: api)
        await later.ensureLoaded(api: api)
        try await reactions.setReaction(video: video, dislike: false, enabled: false, api: api)
        try await later.setSaved(video, enabled: true, api: api)
        try await later.setSaved(video, enabled: false, api: api)
        let items = lock.withLock { writes }
        XCTAssertEqual(items.map { $0.0 }, ["DELETE", "DELETE"])
        XCTAssertTrue(items.allSatisfy {
            $0.1.contains("youtube.com/watch") && $0.1.contains("abc123def45")
        })
    }

    func testStreamRoutingRejectsSpoofedYoutubeHost() async throws {
        let api = try fixtureAPI(host: "host-validation.example")
        let video = VideoItem(
            id: "abc123def45", title: "Video",
            url: "https://notyoutube.com/watch?v=abc123def45",
            thumbnailUrl: nil, uploaderName: nil, duration: 120, isLive: false
        )
        do {
            _ = try await api.stream(for: video)
            XCTFail("Spoofed domains must not be sent to the YouTube route")
        } catch TypeTypeError.unavailableFormat {
            // Expected.
        }
    }

    func testStreamMetadataCacheScopeIsolatedPerAccount() throws {
        let first = try TypeTypeAPI(address: "https://scope.example", token: "user-one")
        let second = try TypeTypeAPI(address: "https://scope.example", token: "user-two")
        XCTAssertNotEqual(first.metadataCacheScope, second.metadataCacheScope)
    }

    @MainActor
    func testWatchLaterThumbnailMembershipSharedAcrossViewsAndAliases() async throws {
        let lock = NSLock()
        var requestCount = 0
        TVAPIWireProtocol.install(host: "thumbnail-membership.example") { request in
            guard request.url?.path == "/api/watch-later" else {
                return (404, Data())
            }
            lock.withLock { requestCount += 1 }
            return (200, Data(
                #"[{"url":"https://www.youtube.com/watch?v=abc123def45","title":"Saved","thumbnail":"","channelName":"Owner","duration":300}]"#.utf8
            ))
        }
        let api = try fixtureAPI(host: "thumbnail-membership.example")
        let store = TVWatchLaterMembership.shared
        store.invalidate()
        await store.ensureLoaded(api: api)
        await store.ensureLoaded(api: api)
        XCTAssertEqual(lock.withLock { requestCount }, 1,
                       "Many cards should share one membership GET")
        XCTAssertTrue(store.contains("https://youtu.be/abc123def45"))
        store.mark("https://www.youtube.com/watch?v=abc123def45",
                   present: false, api: api)
        XCTAssertFalse(store.contains("https://youtu.be/abc123def45"))
        store.mark("https://youtu.be/abc123def45", present: true, api: api)
        XCTAssertTrue(store.contains("https://www.youtube.com/watch?v=abc123def45"))
        store.invalidate()
    }

    func testHideVideoNeedsOnlyTheIndependentGoWriteRoute() async throws {
        let host = "hide-video-wire.invalid"
        let videoURL = "https://youtu.be/abc123def45"
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.httpMethod, "PUT")
            XCTAssertEqual(request.url?.path, "/api/hidden-videos")
            let payload = try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())
            let body = payload as? [String: Any]
            XCTAssertEqual(body?["url"] as? String, videoURL)
            XCTAssertEqual(body?["place"] as? String, "continue")
            XCTAssertEqual(body?["hidden"] as? Bool, true)
            return (204, Data())
        }
        let api = try fixtureAPI(host: host)
        try await api.setHidden(videoURL: videoURL, place: .continueWatching, hidden: true)
    }

    @MainActor
    func testWatchLaterFailureBecomesRetryableAndOnlyURLsAreRequired() async throws {
        let host = "watch-later-retry.invalid"
        let api = try fixtureAPI(host: host)
        let membership = TVWatchLaterMembership.shared
        membership.invalidate()
        defer { membership.invalidate() }
        let video = "https://youtu.be/abc123def45"
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.url?.path, "/api/watch-later")
            return (503, Data())
        }
        await membership.ensureLoaded(api: api)
        XCTAssertEqual(membership.menuStatus(for: video, api: api), .failed)
        XCTAssertFalse(membership.loaded)

        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.url?.path, "/api/watch-later")
            // No display metadata is needed for an exact membership snapshot.
            return (200, Data(#"[{"url":"https://www.youtube.com/watch?v=abc123def45"}]"#.utf8))
        }
        await membership.retryLoading(api: api)
        XCTAssertEqual(membership.menuStatus(for: video, api: api), .saved)
        XCTAssertEqual(membership.menuStatus(for: "https://youtu.be/def456ghi78", api: api),
                       .notSaved)
    }

    @MainActor
    func testWatchLaterInFlightSnapshotCannotUndoNewlySavedVideo() async throws {
        let lock = NSLock()
        var started = false
        let gate = DispatchSemaphore(value: 0)
        let stored = "https://youtu.be/abc123def45"
        let newlySaved = "https://youtu.be/def456ghi78"
        TVAPIWireProtocol.install(host: "pending-watch-later.example") { request in
            lock.withLock { started = true }
            _ = gate.wait(timeout: .now() + 8)
            return (200, Data("[{\"url\":\"\(stored)\",\"title\":\"Old\",\"thumbnail\":\"\",\"channelName\":\"Owner\",\"duration\":300}]".utf8))
        }
        let api = try fixtureAPI(host: "pending-watch-later.example")
        let membership = TVWatchLaterMembership.shared
        membership.invalidate()
        let loading = Task { await membership.ensureLoaded(api: api) }
        for _ in 0..<200 {
            if lock.withLock({ started }) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(lock.withLock { started })
        membership.mark(newlySaved, present: true, api: api)
        gate.signal()
        await loading.value
        XCTAssertTrue(membership.contains(stored))
        XCTAssertTrue(membership.contains(newlySaved))
        membership.invalidate()
    }

    @MainActor
    func testWatchLaterSnapshotsAreScopedToTheAuthenticatedUser() async throws {
        TVAPIWireProtocol.install(host: "scoped-watch-later.example") { request in
            let isFirst = request.value(forHTTPHeaderField: "Authorization") == "Bearer first"
            let url = isFirst
                ? "https://youtu.be/abc123def45" : "https://youtu.be/def456ghi78"
            return (200, Data("[{\"url\":\"\(url)\",\"title\":\"Saved\",\"thumbnail\":\"\",\"channelName\":\"Owner\",\"duration\":300}]".utf8))
        }
        let first = try fixtureAPI(host: "scoped-watch-later.example", token: "first")
        let second = try fixtureAPI(host: "scoped-watch-later.example", token: "second")
        let membership = TVWatchLaterMembership.shared
        membership.invalidate()
        await membership.ensureLoaded(api: first)
        XCTAssertTrue(membership.contains("https://youtu.be/abc123def45"))
        XCTAssertTrue(membership.contains("https://youtu.be/abc123def45",
                                          scope: first.metadataCacheScope))
        XCTAssertFalse(membership.contains("https://youtu.be/abc123def45",
                                           scope: second.metadataCacheScope))
        XCTAssertEqual(membership.menuStatus(for: "https://youtu.be/abc123def45", api: second), .failed)
        await membership.ensureLoaded(api: second)
        XCTAssertFalse(membership.contains("https://youtu.be/abc123def45"))
        XCTAssertTrue(membership.contains("https://youtu.be/def456ghi78"))
        XCTAssertFalse(membership.contains("https://youtu.be/def456ghi78",
                                           scope: first.metadataCacheScope))
        XCTAssertTrue(membership.contains("https://youtu.be/def456ghi78",
                                          scope: second.metadataCacheScope))
        membership.invalidate()
    }

    @MainActor
    func testWatchLaterKnownMembershipDoesNotRepeatAnUpsert() async throws {
        let lock = NSLock()
        var requests: [String] = []
        let videoURL = "https://www.youtube.com/watch?v=abc123def45"
        TVAPIWireProtocol.install(host: "existing-watch-later.example") { request in
            let action = "\(request.httpMethod ?? "") \(request.url?.path ?? "")"
            lock.withLock { requests.append(action) }
            if action == "GET /api/watch-later" {
                return (200, Data(
                    #" [{"url":"https://www.youtube.com/watch?v=abc123def45","title":"Already saved","thumbnail":"","channelName":"Owner","duration":300}] "#.utf8
                ))
            }
            XCTFail("The existing account snapshot already proves the video is saved")
            return (500, Data())
        }
        let video = VideoItem(id: videoURL, title: "Already saved", url: videoURL,
                              thumbnailUrl: nil, uploaderName: "Owner",
                              duration: 300, isLive: false)
        let api = try fixtureAPI(host: "existing-watch-later.example")
        let membership = TVWatchLaterMembership.shared
        membership.invalidate()
        defer { membership.invalidate() }
        await membership.ensureLoaded(api: api)
        try await membership.setSaved(video, enabled: true, api: api)
        XCTAssertEqual(lock.withLock { requests }, ["GET /api/watch-later"])
    }

    @MainActor
    func testWatchLaterLibraryRowDeletesWithoutWaitingForMembership() async throws {
        let host = "watch-later-row-go.invalid"
        let storedURL = "https://youtu.be/abc123def45"
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.httpMethod, "DELETE")
            XCTAssertTrue(request.url?.path.hasPrefix("/api/watch-later/") == true)
            XCTAssertTrue(request.url?.absoluteString.contains("youtu.be") == true)
            return (204, Data())
        }
        let api = try fixtureAPI(host: host)
        let membership = TVWatchLaterMembership.shared
        membership.invalidate()
        defer { membership.invalidate() }
        let video = VideoItem(id: storedURL, title: "Video", url: storedURL,
                              thumbnailUrl: nil, uploaderName: nil, duration: 120, isLive: false)
        try await membership.setSaved(video, enabled: false, api: api, knownStored: true)
        XCTAssertEqual(membership.menuStatus(for: storedURL, api: api), .notSaved)
        XCTAssertFalse(membership.loaded, "A removed row does not prove complete membership")
    }

    func testHistoryRemovalUsesServerRowIDAndDeletesAllViewings() async throws {
        let host = "history-removal-go.invalid"
        let entryID = "9cafc578-152b-470f-858f-7e53ba727fa3"
        let videoURL = "https://youtu.be/abc123def45"
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
            if request.httpMethod == "GET" {
                XCTAssertEqual(request.url?.path, "/api/history")
                return (200, Data("""
                    [{"id":"\(entryID)","url":"\(videoURL)","title":"Video","thumbnail":"",
                      "channelName":"Channel","duration":120,"progress":30}]
                    """.utf8))
            }
            XCTAssertEqual(request.httpMethod, "DELETE")
            XCTAssertEqual(request.url?.path, "/api/history/" + entryID)
            XCTAssertNil(request.url?.query, "Do not request viewing=single")
            XCTAssertNil(request.httpBody, "DELETE needs no body or second progress write")
            return (204, Data())
        }
        let api = try fixtureAPI(host: host)
        let rows = try await api.historyPage(offset: 0)
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.id, videoURL, "Preserve card identity")
        XCTAssertEqual(row.historyEntryID, entryID)
        XCTAssertEqual(row.watchPositionMs, 30_000)
        try await api.removeHistory(entryID: try XCTUnwrap(row.historyEntryID))
    }

    func testHistoryRemovalRejectsInvalidIDAndServerFailure() async throws {
        let host = "history-removal-failure.invalid"
        let entryID = "9cafc578-152b-470f-858f-7e53ba727fa3"
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.httpMethod, "DELETE")
            XCTAssertEqual(request.url?.path, "/api/history/" + entryID)
            return (404, Data())
        }
        let api = try fixtureAPI(host: host)
        do {
            try await api.removeHistory(entryID: "../history")
            XCTFail("Invalid history ID must not be sent")
        } catch {
            XCTAssertTrue(error is TypeTypeError)
        }
        do {
            try await api.removeHistory(entryID: entryID)
            XCTFail("A failed delete must not report success")
        } catch {
            XCTAssertEqual(TVServerErrorMapping.httpStatus(error), 404)
        }
    }

    func testGoSponsorBlockIsReadThroughTheServerAndUsesMilliseconds() async throws {
        let host = "sponsorblock-go.invalid"
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/api/sponsorblock/segments")
            XCTAssertEqual(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "videoId" })?.value, "abc123def45")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
            return (200, Data(#"{"segments":[{"startTime":12000,"endTime":18500,"category":"sponsor","action":"skip"}],"available":true}"#.utf8))
        }
        let api = try fixtureAPI(host: host)
        let result = try await api.sponsorBlockSegments(videoID: "abc123def45")
        XCTAssertTrue(result.available)
        XCTAssertEqual(result.segments.first?.startTime, 12)
        XCTAssertEqual(result.segments.first?.endTime, 18.5)
    }

    func testGoGroupMembershipUsesOneJSONContractForBothMethods() async throws {
        let host = "group-membership-go.invalid"
        let group = "00000000-0000-0000-0000-000000000001"
        let channel = "https://www.youtube.com/@channel"
        let lock = NSLock()
        var methods: [String] = []
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.url?.path, "/api/subscriptions/groups/\(group)/channels")
            XCTAssertNil(request.url?.query)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let json = try? JSONDecoder().decode([String:String].self, from: request.httpBody ?? Data())
            XCTAssertEqual(json, ["channelUrl": channel])
            lock.withLock { methods.append(request.httpMethod ?? "") }
            return (204, Data())
        }
        let api = try fixtureAPI(host: host)
        try await api.setSubscriptionGroupMembership(group, channelURL: channel, included: true)
        try await api.setSubscriptionGroupMembership(group, channelURL: channel, included: false)
        XCTAssertEqual(lock.withLock { methods }, ["PUT", "DELETE"])
    }

    func testPlaylistsProgressBatchAndAccountBlocksUseExpectedRoutes() async throws {
        let lock = NSLock()
        var requests: [(String, String, Data?)] = []
        let videoURL = "https://www.youtube.com/watch?v=abc123def45"
        TVAPIWireProtocol.install(host: "collections.example") { request in
            let path = request.url?.path ?? ""
            lock.lock()
            requests.append((request.httpMethod ?? "", path, request.httpBody))
            lock.unlock()
            switch (request.httpMethod ?? "", path) {
            case ("GET", "/api/playlists"):
                return (200, Data(
                    #"[{"id":"one","name":"My list","videoCount":1}]"#.utf8
                ))
            case ("GET", "/api/playlists/one"):
                return (200, Data(
                    #"{"id":"one","name":"My list","videos":[]}"#.utf8
                ))
            case ("POST", "/api/progress/batch"):
                return (200, Data(
                    #"[{"videoUrl":"https://www.youtube.com/watch?v=abc123def45","position":68000}]"#.utf8
                ))
            case ("POST", "/api/playlists"):
                return (201, Data(
                    #"{"id":"new","name":"New list","videos":[]}"#.utf8
                ))
            default:
                return (201, Data("{}".utf8))
            }
        }
        let api = try fixtureAPI(host: "collections.example")
        let lists = try await api.playlists()
        XCTAssertEqual(lists.first?.id, "one")
        let opened = try await api.playlist("one")
        XCTAssertEqual(opened.name, "My list")
        let created = try await api.createPlaylist(name: "New list")
        XCTAssertEqual(created.id, "new")
        var video = VideoItem(
            id: videoURL, title: "Example", url: videoURL,
            thumbnailUrl: nil, uploaderName: "Channel",
            duration: 120, isLive: false
        )
        video.uploaderUrl = "https://www.youtube.com/@channel"
        try await api.addToPlaylist(lists[0].id, video: video)
        try await api.renamePlaylist("one", name: "Renamed", description: "Details")
        try await api.removeFromPlaylist("one", videoURL: video.url)
        try await api.deletePlaylist("one")
        try await api.blockVideo(video)
        try await api.blockChannel(video)
        let decorated = await api.withProgress([video])
        XCTAssertEqual(decorated.first?.watchPositionMs, 68_000)
        let items = lock.withLock { requests }
        XCTAssertTrue(items.contains { $0.0 == "POST" && $0.1 == "/api/playlists/one/videos" })
        XCTAssertTrue(items.contains { $0.0 == "PUT" && $0.1 == "/api/playlists/one" })
        XCTAssertTrue(items.contains { $0.0 == "DELETE" && $0.1 == "/api/playlists/one" })
        XCTAssertTrue(items.contains { $0.0 == "DELETE" &&
            $0.1.hasPrefix("/api/playlists/one/videos/") })
        XCTAssertTrue(items.contains { $0.0 == "POST" && $0.1 == "/api/blocked/videos" })
        XCTAssertTrue(items.contains { $0.0 == "POST" && $0.1 == "/api/blocked/channels" })
        XCTAssertTrue(items.contains { $0.0 == "POST" && $0.1 == "/api/progress/batch" })
        let addPayload = items.first { $0.1 == "/api/playlists/one/videos" }?.2 ?? Data()
        let parsed = try JSONSerialization.jsonObject(with: addPayload) as? [String: Any]
        XCTAssertEqual(parsed?["channelUrl"] as? String, video.uploaderUrl)
        let renameBody = items.first { $0.0 == "PUT" && $0.1 == "/api/playlists/one" }?.2 ?? Data()
        let rename = try JSONSerialization.jsonObject(with: renameBody) as? [String: Any]
        XCTAssertEqual(rename?["name"] as? String, "Renamed")
        XCTAssertEqual(rename?["description"] as? String, "Details")
    }

    func testYoutubeLiveUsesNativeHLSRouteAndVODRemainsSabr() async throws {
        TVAPIWireProtocol.install(host: "livestream.example") { request in
            let path = request.url?.path ?? ""
            switch path {
            case "/api/streams/youtube/live":
                return (200, Data(
                    #"{"hlsUrl":"/media/live.m3u8","isLive":true}"#.utf8
                ))
            case "/api/streams/youtube/sabr":
                return (200, Data(
                    #"{"hlsUrl":"/media/vod.m3u8","isLive":false}"#.utf8
                ))
            default:
                return (404, Data())
            }
        }
        let api = try fixtureAPI(host: "livestream.example")
        let url = "https://www.youtube.com/watch?v=abc123def45"
        let live = VideoItem(
            id: url, title: "Live", url: url, thumbnailUrl: nil,
            uploaderName: nil, duration: nil, isLive: true
        )
        let vod = VideoItem(
            id: url, title: "VOD", url: url, thumbnailUrl: nil,
            uploaderName: nil, duration: 120, isLive: false
        )
        let response = try await api.stream(for: live)
        XCTAssertEqual(response.hlsUrl, "/media/live.m3u8")
        let vodResponse = try await api.stream(for: vod)
        XCTAssertEqual(vodResponse.hlsUrl, "/media/vod.m3u8")
    }

    @MainActor
    func testBoundAccountRejectsQueuedWritesAfterProfileSwitchButAllowsRenewal() async throws {
        let host = "bound-account-\(UUID().uuidString.lowercased()).invalid"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TVAPIWireProtocol.self]
        let api = try TypeTypeAPI(address: "https://" + host,
                                  session: URLSession(configuration: config))
        let store = TypeTypeCredentials.shared
        defer { store.clear(for: api.origin) }
        func jwt(_ subject: String, _ signature: String) -> String {
            let payload = Data("{\"sub\":\"\(subject)\"}".utf8)
                .base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            return "e30.\(payload).\(signature)"
        }
        let original = jwt("alice", "old")
        let renewed = jwt("alice", "new")
        let other = jwt("bob", "new")
        guard store.save(original, for: api.origin) else {
            throw XCTSkip("Simulator Keychain unavailable")
        }
        let lock = NSLock()
        var tokens: [String] = []
        TVAPIWireProtocol.install(host: host) { request in
            lock.withLock {
                tokens.append(request.value(forHTTPHeaderField: "Authorization") ?? "")
            }
            return (204, Data())
        }
        let bound = api.boundToCurrentAccount()
        XCTAssertTrue(store.save(renewed, for: api.origin))
        XCTAssertTrue(bound.isCurrentAccount)
        try await bound.savePosition(videoURL: "https://youtu.be/abc123def45", milliseconds: 1000)
        XCTAssertTrue(store.save(other, for: api.origin))
        XCTAssertFalse(bound.isCurrentAccount)
        XCTAssertFalse(bound.boundToCurrentAccount().isCurrentAccount,
                       "Rebinding a queued operation must not adopt a new profile")
        do {
            try await bound.savePosition(videoURL: "https://youtu.be/abc123def45", milliseconds: 2000)
            XCTFail("Old progress must not reach the new account")
        } catch {}
        XCTAssertEqual(lock.withLock { tokens }, ["Bearer " + renewed])
    }

    @MainActor
    func testNewPlaybackStartIsNotDeduplicatedAgainstPreviousVideo() async throws {
        let host = "progress-new-playback.invalid"
        let lock = NSLock()
        var paths: [String] = []
        TVAPIWireProtocol.install(host: host) { request in
            lock.withLock { paths.append(request.url?.path ?? "") }
            return (204, Data())
        }
        let api = try fixtureAPI(host: host)
        let writer = TVPlaybackProgressWriter()
        let first = VideoItem(id: "first", title: "First", url: "https://youtu.be/abc123def45",
                              thumbnailUrl: nil, uploaderName: nil, duration: 300, isLive: false)
        let second = VideoItem(id: "second", title: "Second", url: "https://youtu.be/def456ghi78",
                               thumbnailUrl: nil, uploaderName: nil, duration: 300, isLive: false)
        await writer.enable(true)
        await writer.checkpoint(api: api, video: first, positionMs: 1000, started: true)
        await writer.flush()
        await writer.enable(true)
        await writer.checkpoint(api: api, video: second, positionMs: 1000, started: true)
        await writer.flush()
        XCTAssertEqual(lock.withLock { paths },
                       ["/api/history", "/api/progress", "/api/history", "/api/progress"])
    }

    @MainActor
    func testPlaybackPresenceStartProgressStopContract() async throws {
        let lock = NSLock()
        var calls: [(method: String, path: String, body: Data?,
                     auth: String?)] = []
        TVAPIWireProtocol.install(host: "presence.example") { request in
            lock.lock()
            calls.append((request.httpMethod ?? "",
                          request.url?.path ?? "", request.httpBody,
                          request.value(forHTTPHeaderField: "Authorization")))
            lock.unlock()
            return (204, Data())
        }
        let api = try fixtureAPI(host: "presence.example")
        let video = VideoItem(
            id: "presence", title: "Test playback",
            url: "https://www.youtube.com/watch?v=abc123def45",
            thumbnailUrl: "https://img.example/one.jpg",
            uploaderName: "Example", duration: 123, isLive: false
        )
        let identity = TVPlaybackPresenceIdentity(
            clientName: "TypeType tvOS", clientVersion: "test",
            deviceId: "stable-test-device", deviceName: "Apple TV",
            deviceType: "apple_tv"
        )
        let reporter = TVPlaybackPresenceReporter(identity: identity)
        let owner = UUID()
        reporter.start(owner: owner, api: api, video: video,
                       positionMs: 25_000, paused: false)
        reporter.progress(owner: owner, video: video,
                          positionMs: 41_700, paused: true)
        reporter.stop(owner: owner)
        reporter.stop(owner: owner)
        await reporter.flush()

        let captured = lock.withLock { calls }
        XCTAssertEqual(captured.map { $0.method }, ["POST", "POST", "POST"])
        XCTAssertEqual(captured.map { $0.path }, [
            "/api/sessions/playback/start",
            "/api/sessions/playback/progress",
            "/api/sessions/playback/stop"
        ])
        XCTAssertTrue(captured.allSatisfy { $0.auth == "Bearer fixture-token" })
        let started = try XCTUnwrap(JSONSerialization.jsonObject(
            with: try XCTUnwrap(captured[0].body)
        ) as? [String: Any])
        XCTAssertEqual(started["videoUrl"] as? String, video.url)
        XCTAssertEqual(started["durationMs"] as? Int, 123_000)
        XCTAssertEqual(started["positionMs"] as? Int, 25_000)
        XCTAssertEqual(started["deviceType"] as? String, "apple_tv")
        let progress = try XCTUnwrap(JSONSerialization.jsonObject(
            with: try XCTUnwrap(captured[1].body)
        ) as? [String: Any])
        XCTAssertEqual(progress["positionMs"] as? Int, 41_700)
        XCTAssertEqual(progress["paused"] as? Bool, true)
        let stopped = try XCTUnwrap(JSONSerialization.jsonObject(
            with: try XCTUnwrap(captured[2].body)
        ) as? [String: Any])
        XCTAssertEqual(stopped["deviceId"] as? String, "stable-test-device")
        XCTAssertNil(stopped["videoUrl"])
    }

    @MainActor
    func testStalePlayerStopDoesNotClearNewPlayingSession() async throws {
        let lock = NSLock()
        var paths: [String] = []
        TVAPIWireProtocol.install(host: "switch.example") { request in
            lock.lock()
            paths.append(request.url?.path ?? "")
            lock.unlock()
            return (204, Data())
        }
        let api = try fixtureAPI(host: "switch.example")
        let identity = TVPlaybackPresenceIdentity(
            clientName: "TypeType tvOS", clientVersion: "test",
            deviceId: "other-device", deviceName: "Apple TV",
            deviceType: "apple_tv"
        )
        let reporter = TVPlaybackPresenceReporter(identity: identity)
        let old = UUID()
        let next = UUID()
        let first = VideoItem(
            id: "a", title: "A", url: "https://youtu.be/abc123def45",
            thumbnailUrl: nil, uploaderName: nil, duration: 60, isLive: false
        )
        let second = VideoItem(
            id: "b", title: "B", url: "https://youtu.be/12345678901",
            thumbnailUrl: nil, uploaderName: nil, duration: 80, isLive: false
        )
        reporter.start(owner: old, api: api, video: first,
                       positionMs: 0, paused: false)
        reporter.start(owner: next, api: api, video: second,
                       positionMs: 500, paused: false)
        reporter.stop(owner: old)
        reporter.progress(owner: old, video: first, positionMs: 800, paused: false)
        reporter.stop(owner: next)
        await reporter.flush()
        let captured = lock.withLock { paths }
        XCTAssertEqual(captured, [
            "/api/sessions/playback/start",
            "/api/sessions/playback/start",
            "/api/sessions/playback/stop"
        ])
    }

    func testNonYoutubeUnplayableStreamReturnsDistinctError() async throws {
        TVAPIWireProtocol.install(host: "unplayable.example") { request in
            guard request.url?.path == "/api/streams/bilibili" else {
                return (404, Data())
            }
            return (422, Data(
                #"{"error":"No compatible stream is available for this video","code":"no_playable_streams"}"#.utf8
            ))
        }
        let api = try fixtureAPI(host: "unplayable.example")
        let video = VideoItem(
            id: "bili", title: "Video",
            url: "https://www.bilibili.com/video/BV1xx411c7mD",
            thumbnailUrl: nil, uploaderName: nil, duration: 120,
            isLive: false
        )
        do {
            _ = try await api.stream(for: video)
            XCTFail("Server-declared unavailable video must return a distinct error")
        } catch TypeTypeError.videoUnavailable {
            // Expected.
        }
    }

    func testYoutube404ContentUnavailableIsNotTreatedAsExpiredSession() async throws {
        TVAPIWireProtocol.install(host: "gone.example") { request in
            guard request.url?.path == "/api/streams/youtube/sabr" else {
                return (404, Data())
            }
            return (404, Data(
                #"{"error":"This content is not available","code":"content_unavailable"}"#.utf8
            ))
        }
        let api = try fixtureAPI(host: "gone.example")
        let url = "https://www.youtube.com/watch?v=abc123def45"
        let video = VideoItem(
            id: url, title: "Unavailable", url: url,
            thumbnailUrl: nil, uploaderName: nil, duration: 120, isLive: false
        )
        do {
            _ = try await api.stream(for: video)
            XCTFail("Structured permanent 404 must not become generic HTTP error")
        } catch TypeTypeError.videoUnavailable {
            // Expected.
        }
    }

    func testHLSBootstrapPreservesServerRetryAfterHeader() async throws {
        TVAPIWireProtocol.install(
            host: "busy.example",
            headers: ["Retry-After": "35"]
        ) { request in
            guard request.url?.path == "/api/streams/bilibili" else {
                return (404, Data())
            }
            return (503, Data(
                #"{"error":"Provider is rate limited","code":"provider_rate_limited"}"#.utf8
            ))
        }
        let api = try fixtureAPI(host: "busy.example")
        let video = VideoItem(
            id: "busy", title: "Sample",
            url: "https://www.bilibili.com/video/BV1xx411c7mD",
            thumbnailUrl: nil, uploaderName: nil,
            duration: 180, isLive: false
        )
        do {
            _ = try await api.stream(for: video)
            XCTFail("503 must preserve backoff instead of returning generic HTTP error")
        } catch TypeTypeError.retryAfter(let status, let route, let seconds) {
            XCTAssertEqual(status, 503)
            XCTAssertEqual(route, "streams/bilibili")
            XCTAssertEqual(seconds, 35)
        }
    }

}


extension TVAPIWireTests {
    func testAdvancedSearchWireFiltersPaginationAndResultKinds() async throws {
        let lock = NSLock()
        var queries: [[URLQueryItem]] = []
        TVAPIWireProtocol.install(host: "new-search.example") { request in
            let parts = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            let raw = parts?.percentEncodedQuery ?? ""
            XCTAssertFalse(raw.contains("+"))
            XCTAssertFalse(raw.contains(";"))
            let params = parts?.queryItems ?? []
            lock.withLock { queries.append(params) }
            if request.url?.path == "/api/search/filters" {
                return (200, Data(#"{"contentFilters":[{"value":"videos","label":"Videos"}],"sortFilters":[{"value":"date","label":"Date"}],"filterGroups":[{"key":"duration","label":"Duration","multiSelect":true,"options":[{"value":"long","label":"Long"}]}]}"#.utf8))
            }
            return (200, Data(#"{"items":[],"nextpage":"cursor2","searchSuggestion":"suggested","isCorrectedSearch":true,"channels":[{"id":"c","name":"Channel","url":"https://www.youtube.com/@channel"}],"playlists":[{"id":"p","title":"Public","url":"https://www.youtube.com/playlist?list=PL123"}]}"#.utf8))
        }
        let api = try fixtureAPI(host: "new-search.example")
        let filters = try await api.searchFilters(contentFilter: "videos")
        XCTAssertEqual(filters.contentFilters.first?.value, "videos")
        XCTAssertEqual(filters.filterGroups.first?.key, "duration")
        let page = try await api.search("C++; Swift", nextpage: "cursor+1/=",
                                        contentFilter: "videos", filters: ["date", "long"])
        XCTAssertEqual(page.nextpage, "cursor2")
        XCTAssertEqual(page.channels?.first?.name, "Channel")
        XCTAssertEqual(page.playlists?.first?.title, "Public")
        XCTAssertEqual(page.searchSuggestion, "suggested")
        XCTAssertEqual(page.isCorrectedSearch, true)
        let all = lock.withLock { queries }
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all[0].first(where: { $0.name == "contentFilter" })?.value, "videos")
        XCTAssertEqual(all[1].first(where: { $0.name == "q" })?.value, "C++; Swift")
        XCTAssertEqual(all[1].filter { $0.name == "filter" }.map(\.value), ["date", "long"])
        XCTAssertEqual(all[1].first(where: { $0.name == "nextpage" })?.value, "cursor+1/=")
    }

    func testChannelExtrasWireRoutesAndSort() async throws {
        let lock = NSLock()
        var requests: [(String, String)] = []
        TVAPIWireProtocol.install(host: "new-channel.example") { request in
            let path = request.url?.path ?? ""
            let params = request.url?.query ?? ""
            lock.withLock { requests.append((path, params)) }
            switch path {
            case "/api/channel":
                return (200, Data(#"{"name":"Channel","videos":[],"hasCourses":true}"#.utf8))
            case "/api/channel/playlists":
                return (200, Data(#"{"playlists":[{"id":"p","title":"Course","url":"https://www.youtube.com/playlist?list=PL123"}],"nextpage":null}"#.utf8))
            case "/api/channel/posts":
                return (200, Data(#"{"posts":[{"id":"post1","text":"Hello","type":"text"}],"nextpage":null}"#.utf8))
            case "/api/podcasts":
                return (200, Data(#"{"podcasts":[{"id":"pod1","title":"Podcast","url":"https://www.youtube.com/playlist?list=PL456"}],"episodes":[],"nextpage":null}"#.utf8))
            case "/api/podcasts/episodes":
                return (200, Data(#"{"podcast":null,"episodes":[],"nextpage":null}"#.utf8))
            case "/api/playlist":
                return (200, Data(#"{"playlist":null,"videos":[],"nextpage":null}"#.utf8))
            default: return (404, Data())
            }
        }
        let api = try fixtureAPI(host: "new-channel.example")
        let url = "https://www.youtube.com/@channel"
        let channel = try await api.channel(url, sort: "popular")
        XCTAssertEqual(channel.hasCourses, true)
        let courses = try await api.channelPlaylists(url, tab: "courses")
        let posts = try await api.channelPosts(url)
        let podcasts = try await api.channelPodcasts(url)
        XCTAssertEqual(courses.playlists.count, 1)
        XCTAssertEqual(posts.posts.first?.id, "post1")
        XCTAssertEqual(podcasts.podcasts.count, 1)
        _ = try await api.podcastEpisodes("https://www.youtube.com/playlist?list=PL456")
        _ = try await api.publicPlaylist("https://www.youtube.com/playlist?list=PL123")
        let records = lock.withLock { requests }
        XCTAssertEqual(records.count, 6)
        XCTAssertTrue(records[0].1.contains("sort=popular"))
        XCTAssertTrue(records[1].1.contains("tab=courses"))
    }

    func testBlockedContentListAndEncodedRemoval() async throws {
        let lock = NSLock()
        var requests: [(String, String, Data?)] = []
        TVAPIWireProtocol.install(host: "new-blocked.example") { request in
            let path = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
            lock.withLock { requests.append((request.httpMethod ?? "", path, request.httpBody)) }
            if request.httpMethod == "GET" {
                if path.hasSuffix("/keywords") {
                    return (200, Data(#"[{"keyword":"clickbait"}]"#.utf8))
                }
                return (200, Data(#"[{"url":"https://youtu.be/abc123def45","name":"Spam"}]"#.utf8))
            }
            return (204, Data())
        }
        let api = try fixtureAPI(host: "new-blocked.example")
        let blockedVideos = try await api.blockedVideos()
        let blockedChannels = try await api.blockedChannels()
        let blockedKeywords = try await api.blockedKeywords()
        XCTAssertEqual(blockedVideos.first?.name, "Spam")
        XCTAssertEqual(blockedChannels.count, 1)
        XCTAssertEqual(blockedKeywords.first?.keyword, "clickbait")
        try await api.addBlockedKeyword("  clickbait  ")
        try await api.removeBlock(.videos, value: "https://youtu.be/abc123def45")
        try await api.removeBlock(.keywords, value: "clickbait")
        let records = lock.withLock { requests }
        XCTAssertEqual(records.count, 6)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(
            with: try XCTUnwrap(records[3].2)
        ) as? [String: String])
        XCTAssertEqual(json["keyword"], "clickbait")
        // URLComponents initially encodes URL separators. URLSession may
        // normalize percent-encoded slashes before URLProtocol sees them;
        // the server's variadic URL-tail route accepts both representations.
        let originalURL = try TVBlockedRoutes.itemURL(
            base: api.origin.appendingPathComponent("api", isDirectory: true),
            category: .videos, key: "https://youtu.be/abc123def45"
        )
        let encoded = try XCTUnwrap(URLComponents(
            url: originalURL, resolvingAgainstBaseURL: false
        )?.percentEncodedPath)
        XCTAssertTrue(encoded.contains("%3A%2F%2F"))
        let wire = records[4].1
        XCTAssertTrue(wire.contains("%3A%2F%2F") ||
                      wire.hasSuffix("/blocked/videos/https://youtu.be/abc123def45"))
        XCTAssertEqual(records[4].0, "DELETE")
        XCTAssertEqual(records[5].0, "DELETE")
    }
}


extension TVAPIWireTests {
    func testCommentsRepliesAndAuthenticatedVoiceWireContract() async throws {
        let lock = NSLock()
        var requests: [(String, [URLQueryItem], String?)] = []
        TVAPIWireProtocol.install(host: "comments-wire.example") { request in
            let comps = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            lock.withLock {
                requests.append((request.url?.path ?? "", comps?.queryItems ?? [],
                                 request.value(forHTTPHeaderField: "Authorization")))
            }
            switch request.url?.path {
            case "/api/comments":
                return (200, Data(#"{"comments":[{"id":"comment1","text":"Nice &amp; clear","author":"Author","authorUrl":"https://youtube.com/@author","authorAvatarUrl":"","likeCount":10,"textualLikeCount":"10","publishedTime":"Yesterday","isHeartedByUploader":true,"isPinned":false,"uploaderVerified":false,"replyCount":1,"repliesPage":"reply-token","image":{"url":"https://example.com/image.webp","animated":true},"voiceReply":{"url":"https://www.youtube.com/watch?v=98765432109","durationMs":3000,"transcript":"Hello","playable":true}}],"nextpage":"comment-next","commentsDisabled":false}"#.utf8))
            case "/api/comments/replies":
                return (200, Data(#"{"comments":[{"id":"reply1","text":"Reply","author":"Responder","replyCount":0}],"nextpage":null,"commentsDisabled":false}"#.utf8))
            case "/api/comments/voice":
                return (200, Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70]))
            default:
                return (404, Data())
            }
        }
        let api = try fixtureAPI(host: "comments-wire.example")
        let videoURL = "https://www.youtube.com/watch?v=abc123def45"
        let page = try await api.comments(videoURL: videoURL)
        XCTAssertEqual(page.nextpage, "comment-next")
        XCTAssertEqual(page.comments.first?.id, "comment1")
        XCTAssertEqual(page.comments.first?.image?.animated, true)
        XCTAssertEqual(page.comments.first?.voiceReply?.transcript, "Hello")
        XCTAssertEqual(page.comments.first?.repliesPage, "reply-token")
        let replyPage = try await api.commentReplies(videoURL: videoURL,
                                                     repliesPage: "reply-token")
        XCTAssertEqual(replyPage.comments.first?.id, "reply1")
        let voiceBytes = try await api.commentVoiceAudio(
            watchURL: "https://www.youtube.com/watch?v=98765432109"
        )
        XCTAssertEqual(voiceBytes.count, 8)
        let collected = lock.withLock { requests }
        XCTAssertEqual(collected.count, 3)
        XCTAssertTrue(collected.allSatisfy { $0.2 == "Bearer fixture-token" })
        XCTAssertEqual(collected[0].1.first(where: { $0.name == "url" })?.value,
                       videoURL)
        XCTAssertEqual(collected[1].1.first(where: { $0.name == "repliesPage" })?.value,
                       "reply-token")
        XCTAssertEqual(collected[2].1.first(where: { $0.name == "url" })?.value,
                       "https://www.youtube.com/watch?v=98765432109")
    }

    func testCommentTextStripsHTMLButPreservesReadableLines() {
        XCTAssertEqual(TVCommentText.plain("Hello<br />world &amp; friends"),
                       "Hello\nworld & friends")
        XCTAssertEqual(TVCommentText.plain("<b>Hi</b> &lt;3"), "Hi <3")
    }
}

extension TVAPIWireTests {
    func test124InstanceCapabilitiesAndAIFilterWrite() async throws {
        let host = "v124-capabilities.example"
        TVAPIWireProtocol.install(host: host) { request in
            if request.url?.path == "/api/instance" {
                XCTAssertEqual(request.httpMethod, "GET")
                return (200, Data(#"{"name":"TypeType","version":"1.24.0","apiVersion":1,"aiLabels":{"enabled":true},"returnYoutubeDislike":{"enabled":true}}"#.utf8))
            }
            XCTAssertEqual(request.url?.path, "/api/settings")
            XCTAssertEqual(request.httpMethod, "PUT")
            XCTAssertEqual(try? JSONDecoder().decode([String: Bool].self,
                from: request.httpBody ?? Data()), ["hideAiLabeledVideos": true])
            return (200, Data(#"{"hideAiLabeledVideos":true}"#.utf8))
        }
        let api = try fixtureAPI(host: host)
        let info = try await api.instance()
        XCTAssertEqual(info.aiLabels?.enabled, true)
        XCTAssertEqual(info.returnYoutubeDislike?.enabled, true)
        let settings = try await api.setAccountSetting("hideAiLabeledVideos", value: .boolean(true))
        XCTAssertFalse(settings.enabled(.aiLabeledVideos))
    }

    func test125MusicOnHomeSettingUsesAccountPUTAndDecodesOlderServer() async throws {
        let older = try JSONDecoder().decode(TVServerSettings.self, from: Data("{}".utf8))
        XCTAssertNil(older.hideMusicOnHome)
        XCTAssertTrue(older.enabled(.musicOnHome))
        let host = "v125-music-filter.example"
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.url?.path, "/api/settings")
            if request.httpMethod == "PUT" {
                XCTAssertEqual(try? JSONDecoder().decode([String: Bool].self,
                    from: request.httpBody ?? Data()), ["hideMusicOnHome": true])
                return (200, Data(#"{"hideMusicOnHome":true}"#.utf8))
            }
            XCTAssertEqual(request.httpMethod, "GET")
            return (200, Data(#"{"hideMusicOnHome":false}"#.utf8))
        }
        let api = try fixtureAPI(host: host)
        var settings = try await api.accountSettings()
        XCTAssertEqual(settings.hideMusicOnHome, false)
        XCTAssertTrue(settings.enabled(.musicOnHome))
        settings.setEnabled(.musicOnHome, false)
        XCTAssertEqual(settings.hideMusicOnHome, true)
        let saved = try await api.setAccountSetting(TVServerToggle.musicOnHome.rawValue, value: .boolean(true))
        XCTAssertFalse(saved.enabled(.musicOnHome))
    }

    func test124LibraryLayoutGETAndPUTPreserveForeignIDs() async throws {
        let host = "v124-library-layout.example"
        let json = Data(#"{"items":[{"id":"downloads","visible":false},{"id":"favorites","visible":true}]}"#.utf8)
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.url?.path, "/api/settings/layouts/library")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
            if request.httpMethod == "PUT" {
                let body = try? JSONDecoder().decode(TVLibraryLayout.self, from: request.httpBody ?? Data())
                XCTAssertEqual(body?.items.first?.id, "downloads")
                XCTAssertEqual(body?.items.first?.visible, false)
            } else { XCTAssertEqual(request.httpMethod, "GET") }
            return (200, json)
        }
        let api = try fixtureAPI(host: host)
        let layout = try await api.libraryLayout()
        let saved = try await api.setLibraryLayout(layout)
        XCTAssertEqual(layout, saved)
    }

    func test124FeedPreparingAndSnapshotFields() async throws {
        let host = "v124-feed-progress.example"
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.url?.path, "/api/subscriptions/feed")
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
            if query?.first(where: { $0.name == "limit" })?.value == "1" {
                return (200, Data(#"{"videos":[],"generation":42,"generatedAt":1797635402000,"refreshing":false}"#.utf8))
            }
            return (202, Data(#"{"code":"subscription_feed_preparing","retryAfterMs":5000,"progress":{"channels":20,"left":8,"elapsedMs":5000,"remainingMs":22000,"held":false}}"#.utf8))
        }
        let api = try fixtureAPI(host: host)
        let waiting = try await api.subscriptionFeed()
        XCTAssertEqual(waiting.code, "subscription_feed_preparing")
        XCTAssertEqual(waiting.progress?.completed, 12)
        XCTAssertEqual(waiting.progress?.roundedRemainingSeconds, 25)
        let snapshot = try await api.subscriptionFeed(limit: 1)
        XCTAssertEqual(snapshot.generation, 42)
        XCTAssertEqual(snapshot.refreshing, false)
    }

    func test124BootstrapQualityAndExplicitStartHints() async throws {
        let host = "v124-quality.example"
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.url?.path, "/api/streams/youtube/sabr/bootstrap")
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(query.first(where: { $0.name == "quality" })?.value, "1080")
            XCTAssertEqual(query.first(where: { $0.name == "t" })?.value, "0")
            XCTAssertNil(query.first(where: { $0.name == "without" }))
            XCTAssertNil(query.first(where: { $0.name == "savedMs" }))
            return (200, Data(#"{"id":"abc123def45"}"#.utf8))
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TVAPIWireProtocol.self]
        let session = URLSession(configuration: config)
        let api = try TypeTypeAPI(address: "https://\(host)", session: session, token: "fixture-token")
        let service = SabrService(api: api, session: session, bindAccount: true)
        _ = try await service.bootstrap(videoURL: "https://youtu.be/abc123def45",
                                        qualityHint: 1080, startPositionMs: 0)
    }

    func testOptionalSearchTotalDoesNotRequireSeparateRequest() async throws {
        let host = "search-total.invalid"
        TVAPIWireProtocol.install(host: host, headers: ["X-Total-Count": "42"]) { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if request.url?.path == "/api/channel" {
                XCTAssertEqual(query.first(where: { $0.name == "url" })?.value,
                               "https://www.youtube.com/@sample/search?query=Music")
                return (200, Data(#"{"name":"Sample","videos":[],"nextpage":"opaque"}"#.utf8))
            }
            XCTAssertEqual(request.url?.path, "/api/search")
            XCTAssertEqual(query.first(where: { $0.name == "q" })?.value, "Music")
            return (200, Data(#"{"items":[],"nextpage":"opaque"}"#.utf8))
        }
        let api = try fixtureAPI(host: host)
        let channel = try await api.searchChannel("https://www.youtube.com/@sample", term: "Music")
        XCTAssertEqual(channel.totalCount, 42)
        XCTAssertEqual(channel.nextpage, "opaque")
        let search = try await api.search("Music")
        XCTAssertEqual(search.totalCount, 42)
        XCTAssertEqual(search.nextpage, "opaque")
    }

    func test125HistorySearchAndRawCountHeader() async throws {
        let host = "v125-history-search.invalid"
        TVAPIWireProtocol.install(host: host, headers: ["X-Total-Count": "101"]) { request in
            XCTAssertEqual(request.url?.path, "/api/history")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(query.first(where: { $0.name == "q" })?.value, "Köln & Musik")
            XCTAssertEqual(query.first(where: { $0.name == "offset" })?.value, "100")
            XCTAssertEqual(query.first(where: { $0.name == "limit" })?.value, "1")
            return (200, Data(#"[{"id":"row-101","url":"https://youtu.be/abc123def45","title":"Köln & Musik","thumbnail":"","channelName":"Test","duration":120,"progress":12}]"#.utf8))
        }
        let api = try fixtureAPI(host: host)
        let page = try await api.historyResultPage(offset: 100, limit: 1, search: "  Köln & Musik  ")
        XCTAssertEqual(page.items.count, 1)
        XCTAssertEqual(page.totalCount, 101)
        XCTAssertEqual(page.items.first?.historyEntryID, "row-101")
        XCTAssertFalse(page.hasMore(offset: 100, limit: 1))
        XCTAssertTrue(page.hasMore(offset: 99, limit: 1))

        let legacy = TVHistoryPage(items: page.items, totalCount: nil)
        XCTAssertTrue(legacy.hasMore(offset: 100, limit: 1))
        XCTAssertFalse(legacy.hasMore(offset: 100, limit: 100))
        XCTAssertFalse(TVHistoryPage(items: [], totalCount: 101).hasMore(offset: 0, limit: 1))
    }

    func testHistorySearchPropagatesHTTPError() async throws {
        let host = "history-search-404.invalid"
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.url?.path, "/api/history")
            return (404, Data())
        }
        do {
            _ = try await fixtureAPI(host: host).historyResultPage(offset: 0, search: "Music")
            XCTFail("An HTTP error must not be interpreted as empty history")
        } catch {
            XCTAssertEqual(TVServerErrorMapping.httpStatus(error), 404)
        }
    }

    func testHistorySearchAcceptsCountlessRepairedMetadata() async throws {
        let host = "history-search-repaired.invalid"
        TVAPIWireProtocol.install(host: host) { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(query.first(where: { $0.name == "q" })?.value, "Music")
            // A proxy may strip the total header. The server may also repair
            // stored metadata after searching; display text is not proof of
            // whether the server actually applied the query.
            return (200, Data(#"[{"id":"row","url":"https://youtu.be/abc123def45","title":"Cooking","thumbnail":"","channelName":"Food","duration":120,"progress":12}]"#.utf8))
        }
        let page = try await fixtureAPI(host: host).historyResultPage(offset: 0, search: "Music")
        XCTAssertEqual(page.items.count, 1)
        XCTAssertNil(page.totalCount)
    }

    func test125HistoryUnfilteredOmitsSearch() async throws {
        let host = "v125-history-unfiltered.invalid"
        TVAPIWireProtocol.install(host: host) { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertNil(query.first(where: { $0.name == "q" }))
            return (200, Data("[]".utf8))
        }
        let page = try await fixtureAPI(host: host).historyResultPage(offset: 0, search: "   ")
        XCTAssertNil(page.totalCount)
        XCTAssertTrue(page.items.isEmpty)
    }

    func test125BootstrapExcludesOnlyUnavailableAVC() async throws {
        let host = "v125-without-avc.invalid"
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.url?.path, "/api/streams/youtube/sabr/bootstrap")
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(query.first(where: { $0.name == "without" })?.value, "avc")
            XCTAssertEqual(query.first(where: { $0.name == "t" })?.value, "0")
            return (200, Data(#"{"id":"abc123def45"}"#.utf8))
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TVAPIWireProtocol.self]
        let session = URLSession(configuration: config)
        let api = try TypeTypeAPI(address: "https://\(host)", session: session, token: "fixture-token")
        let service = SabrService(api: api, session: session, bindAccount: true)
        _ = try await service.bootstrap(videoURL: "https://youtu.be/abc123def45",
                                        startPositionMs: 0, withoutAVC: true)
    }

    @MainActor
    func testRemoteManagedAndPublicPlaylistUseAuthenticatedExistingRoutes() async throws {
        let id = "7de22dbb-c918-4e49-b23f-664d9f7b244d"
        let host = "remote-playlists.example"
        let lock = NSLock()
        var queries: [String?] = []
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
            if request.url?.path == "/api/playlists/" + id {
                return (200, Data(#"{"id":"7de22dbb-c918-4e49-b23f-664d9f7b244d","name":"Mine","videos":[{"url":"https://www.youtube.com/watch?v=abc123def45","title":"A","thumbnail":"","duration":120},{"url":"https://www.youtube.com/watch?v=69KAz0puy7Y","title":"B","thumbnail":"","duration":180}]}"#.utf8))
            }
            guard request.url?.path == "/api/playlist", let url = request.url else { return (404, Data()) }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            XCTAssertEqual(query?.first(where: { $0.name == "url" })?.value,
                           "https://www.youtube.com/playlist?list=PLabc123")
            let cursor = query?.first(where: { $0.name == "nextpage" })?.value
            lock.withLock { queries.append(cursor) }
            if cursor == nil {
                return (200, Data(#"{"videos":[{"id":"a","title":"A","url":"https://www.youtube.com/watch?v=abc123def45"}],"nextpage":"opaque-next"}"#.utf8))
            }
            XCTAssertEqual(cursor, "opaque-next")
            return (200, Data(#"{"videos":[{"id":"b","title":"B","url":"https://www.youtube.com/watch?v=69KAz0puy7Y"}],"nextpage":null}"#.utf8))
        }
        let api = try fixtureAPI(host: host)
        let selected = "https://youtu.be/69KAz0puy7Y"
        let managed = try await TVRemotePlaylistRequest(
            source: .managed(id), selectedURL: selected).load(api: api)
        XCTAssertEqual(managed.videos.count, 2)
        XCTAssertEqual(managed.startIndex, 1)
        let remote = try await TVRemotePlaylistRequest(
            source: .publicURL("https://www.youtube.com/playlist?list=PLabc123"),
            selectedURL: selected).load(api: api)
        XCTAssertEqual(remote.videos.count, 2)
        XCTAssertEqual(remote.startIndex, 1)
        XCTAssertEqual(lock.withLock { queries }, [nil, "opaque-next"])
    }

    func test124RemoteStateUsesAuthenticatedEndpoint() async throws {
        let host = "v124-remote-state.example"
        TVAPIWireProtocol.install(host: host) { request in
            XCTAssertEqual(request.url?.path, "/api/remote/tv/state")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
            let body = try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            XCTAssertEqual(body?["deviceId"] as? String, "apple-tv-fixture")
            XCTAssertEqual(body?["screen"] as? String, "home")
            return (204, Data())
        }
        let api = try fixtureAPI(host: host)
        try await api.setRemoteTVState(TVRemoteState(deviceId: "apple-tv-fixture", name: "Apple TV",
            screen: "home", video: nil, positionMs: 0, durationMs: 0, playing: false))
    }
}
