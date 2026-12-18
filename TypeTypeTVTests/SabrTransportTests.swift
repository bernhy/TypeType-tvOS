import Foundation
import CryptoKit
import XCTest
@testable import TypeTypeTV

/// In-process SABR HTTP simulator. No public YouTube/TypeType endpoint, account
/// credentials or Apple TV is required for these transport contract tests.
private final class MockSabrProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, Data))?

    static func use(_ next: @escaping (URLRequest) -> (Int, Data)) {
        lock.lock()
        handler = next
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let resolve = Self.handler
        Self.lock.unlock()
        guard let resolve, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (status, bytes) = resolve(request)
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !bytes.isEmpty { client?.urlProtocol(self, didLoad: bytes) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class SabrTransportTests: XCTestCase {
    private func fixtureService(
        retry: SabrEarlyTransportRetryPolicy = SabrEarlyTransportRetryPolicy(
            delaysMilliseconds: [1, 1]
        )
    ) throws -> SabrService {
        let api = try TypeTypeAPI(address: "https://mock.local")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockSabrProtocol.self]
        let session = URLSession(configuration: configuration)
        return SabrService(api: api, session: session, transportRetry: retry)
    }

    private func fixtureSelection() -> SabrSelection {
        SabrSelection(
            video: SabrBootstrap.Video(
                itag: 137, codec: "avc1", mimeType: "video/mp4",
                width: 1920, height: 1080, fps: 30, bitrate: 6_000_000,
                deliveryMethod: "sabr"
            ),
            audio: SabrBootstrap.Audio(
                itag: 140, codec: "mp4a.40.2", mimeType: "audio/mp4",
                audioTrackId: nil, audioTrackName: nil, audioLocale: nil,
                isOriginal: true, deliveryMethod: "sabr"
            )
        )
    }

    func testSessionStateProbeDetectsRestartEvenWhenServerResponds() async throws {
        let svc = try fixtureService()
        MockSabrProtocol.use { request in
            XCTAssertEqual(request.url?.path, "/api/sabr/playback/old/state")
            XCTAssertEqual(request.timeoutInterval, 3)
            return (404, Data())
        }
        let missing = await svc.sessionProbe(sessionId: "old", generation: 1)
        XCTAssertEqual(missing, .missing)
        MockSabrProtocol.use { _ in
            (200, Data(#"{"sessionId":"old","generation":1,"state":"playing"}"#.utf8))
        }
        let healthy = await svc.sessionProbe(sessionId: "old", generation: 1)
        XCTAssertEqual(healthy, .healthy)
        let stale = await svc.sessionProbe(sessionId: "old", generation: 2)
        XCTAssertEqual(stale, .missing)
        svc.invalidateMediaRequests(sessionId: "old")
        XCTAssertThrowsError(try svc.checkSessionLiveness("old"))
        XCTAssertNoThrow(try svc.checkSessionLiveness("fresh"))
    }

    func testFreshSessionCanWarmMediaWindowThenSeekOnHandover() async throws {
        let lock = NSLock()
        var requests: [String] = []
        MockSabrProtocol.use { req in
            let path = req.url?.path ?? ""
            lock.lock()
            requests.append(path)
            lock.unlock()
            if path == "/api/sabr/playback/abc123def45" {
                return (202, Data(
                    #"{"sessionId":"fresh","generation":8,"ready":false,"status":"IDLE"}"#.utf8
                ))
            }
            if path == "/api/sabr/playback/fresh/window" {
                return (200, Data("""
                {
                  "sessionId":"fresh","generation":8,"ready":true,
                  "audio":{"initUrl":"sabr/playback/fresh/140/init?generation=8","segments":[]},
                  "video":{"initUrl":"sabr/playback/fresh/137/init?generation=8","segments":[]}
                }
                """.utf8))
            }
            if path == "/api/sabr/playback/fresh/seek" {
                return (202, Data(
                    #"{"sessionId":"fresh","generation":9,"ready":false,"status":"REPOSITIONING"}"#.utf8
                ))
            }
            return (404, Data())
        }
        let svc = try fixtureService()
        let selected = fixtureSelection()
        let prepared = try await svc.start(
            videoId: "abc123def45", selection: selected, positionMs: 40_000
        )
        let window = try await svc.window(
            sessionId: prepared.sessionId, selection: selected,
            generation: prepared.generation, positionMs: 40_000
        )
        XCTAssertTrue(window.ready)
        let handoff = try await svc.seek(
            sessionId: prepared.sessionId, selection: selected, positionMs: 53_000
        )
        XCTAssertEqual(handoff.sessionId, prepared.sessionId)
        XCTAssertEqual(handoff.generation, 9)
        let trace = lock.withLock { requests }
        XCTAssertEqual(trace, [
            "/api/sabr/playback/abc123def45",
            "/api/sabr/playback/fresh/window",
            "/api/sabr/playback/fresh/seek"
        ])
    }

    func testInitializationPairRequestsOnlyChangedTracks() async throws {
        let lock = NSLock()
        var paths: [String] = []
        MockSabrProtocol.use { request in
            let path = request.url?.path ?? ""
            lock.withLock { paths.append(path) }
            XCTAssertEqual(request.httpMethod, "GET")
            if let url = request.url {
                XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "generation" })?.value, "8")
            }
            if path.hasSuffix("/140/init") { return (200, Data([1, 2])) }
            if path.hasSuffix("/137/init") { return (200, Data([3, 4])) }
            return (404, Data())
        }
        let service = try fixtureService()
        let audioURL = "sabr/playback/fresh/140/init?generation=8"
        let videoURL = "sabr/playback/fresh/137/init?generation=8"
        let pair = try await service.initializationData(
            audioURL: audioURL, videoURL: videoURL,
            sessionId: "fresh", selection: fixtureSelection(), generation: 8
        )
        XCTAssertEqual(pair.audio, Data([1, 2]))
        XCTAssertEqual(pair.video, Data([3, 4]))
        XCTAssertEqual(Set(lock.withLock { paths }), Set([
            "/api/sabr/playback/fresh/140/init", "/api/sabr/playback/fresh/137/init"
        ]))
        XCTAssertEqual(lock.withLock { paths.count }, 2)
        let changed = try await service.initializationData(
            audioURL: nil, videoURL: videoURL,
            sessionId: "fresh", selection: fixtureSelection(), generation: 8
        )
        XCTAssertNil(changed.audio)
        XCTAssertEqual(changed.video, Data([3, 4]))
        XCTAssertEqual(lock.withLock { paths.count }, 3)
        XCTAssertEqual(lock.withLock { paths.last }, "/api/sabr/playback/fresh/137/init")
    }

    func testInitializationResourcesRemainAvailableWithoutNetwork() async throws {
        let lock = NSLock()
        var calls = 0
        MockSabrProtocol.use { request in
            lock.withLock { calls += 1 }
            return (200, Data([1, 2, 3]))
        }
        let service = try fixtureService()
        let cache = SabrFragmentCache(maxMiB: 64)
        let audioURL = "sabr/playback/fresh/140/init?generation=8"
        let videoURL = "sabr/playback/fresh/137/init?generation=8"
        let initial = try await service.initializationData(
            audioURL: audioURL, videoURL: videoURL, sessionId: "fresh",
            selection: fixtureSelection(), generation: 8, cache: cache
        )
        XCTAssertEqual(lock.withLock { calls }, 2)
        MockSabrProtocol.use { _ in
            lock.withLock { calls += 1 }
            return (503, Data())
        }
        let offline = try await service.initializationData(
            audioURL: audioURL, videoURL: videoURL, sessionId: "fresh",
            selection: fixtureSelection(), generation: 8, cache: cache
        )
        XCTAssertEqual(initial.audio, offline.audio)
        XCTAssertEqual(initial.video, offline.video)
        XCTAssertEqual(lock.withLock { calls }, 2)
        do {
            _ = try await service.initializationData(
                audioURL: audioURL, videoURL: nil, sessionId: "wrong",
                selection: fixtureSelection(), generation: 8, cache: cache
            )
            XCTFail("Cache hits must still validate session provenance")
        } catch SabrFailure.invalidResponse {}
        await cache.clear()
    }

    func testConcurrentCacheWaitersObserveCommittedBytes() async throws {
        let cache = SabrFragmentCache(maxMiB: 64)
        let payload = Data(repeating: 0xAB, count: 32_768)
        let lock = NSLock()
        var loads = 0
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    let bytes = try await cache.data(for: "shared") {
                        lock.withLock { loads += 1 }
                        try await Task.sleep(nanoseconds: 20_000_000)
                        return payload
                    }
                    XCTAssertEqual(bytes, payload)
                    let count = await cache.itemCount
                    XCTAssertEqual(count, 1, "The shared task must commit before any waiter returns")
                }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(lock.withLock { loads }, 1)
        await cache.clear()
    }

    func testBoundSabrTransportUsesInjectedAccountToken() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockSabrProtocol.self]
        let api = try TypeTypeAPI(address: "https://mock.local", token: "fixture-account")
        let service = SabrService(api: api, session: URLSession(configuration: configuration),
                                  bindAccount: true)
        MockSabrProtocol.use { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-account")
            return (200, Data([1, 2]))
        }
        let bytes = try await service.fragmentData(
            "sabr/playback/fresh/140/init?generation=8", sessionId: "fresh",
            itag: 140, generation: 8
        )
        XCTAssertEqual(bytes, Data([1, 2]))
    }

    func testHealthProbeRequiresRealServerJSONAndDetectsOutage() async throws {
        MockSabrProtocol.use { request in
            XCTAssertEqual(request.url?.path, "/api/health")
            XCTAssertEqual(request.httpMethod, "GET")
            return (200, Data(#"{"status":"ok"}"#.utf8))
        }
        let service = try fixtureService()
        let healthy = await service.serverHealth()
        XCTAssertEqual(healthy, true)
        MockSabrProtocol.use { _ in (503, Data()) }
        let unavailable = await service.serverHealth()
        XCTAssertEqual(unavailable, false)
        MockSabrProtocol.use { _ in (404, Data()) }
        let unsupported = await service.serverHealth()
        XCTAssertEqual(unsupported, false)
        MockSabrProtocol.use { _ in (200, Data("<html>SPA</html>".utf8)) }
        let wrongBackend = await service.serverHealth()
        XCTAssertEqual(wrongBackend, false)
    }

    func testTransientHTTP503IsRetriedBeforeDecoderMailboxRunsDry() async throws {
        let lock = NSLock()
        var received = 0
        MockSabrProtocol.use { req in
            lock.lock()
            received += 1
            let attempt = received
            lock.unlock()
            guard req.httpMethod == "GET",
                  req.url?.path.hasSuffix("/137/segment/1") == true else {
                return (400, Data())
            }
            if attempt <= 2 { return (503, Data()) }
            return (200, Data([0x01, 0x02, 0x03]))
        }
        let bytes = try await fixtureService().fragmentData(
            "sabr/playback/example/137/segment/1?generation=7",
            sessionId: "example", itag: 137, generation: 7
        )
        XCTAssertEqual(bytes, Data([0x01, 0x02, 0x03]))
        XCTAssertEqual(lock.withLock { received }, 3)
    }

    func testExplicitRetryAfterFromServerIsNotOverriddenByFastRetries() async throws {
        let lock = NSLock()
        var count = 0
        MockSabrProtocol.use { _ in
            lock.lock()
            count += 1
            lock.unlock()
            return (503, Data(#"{"error":"busy","retryAfterMs":15000}"#.utf8))
        }
        do {
            _ = try await fixtureService().fragmentData(
                "sabr/playback/example/137/segment/1?generation=7",
                sessionId: "example", itag: 137, generation: 7
            )
            XCTFail("Throttled response must be returned to the existing bounded recovery")
        } catch SabrFailure.throttled(let status, _, let delay) {
            XCTAssertEqual(status, 503)
            XCTAssertEqual(delay, 15)
        }
        XCTAssertEqual(lock.withLock { count }, 1)
    }

    func testTransientWindowFailureIsRetriedWithoutCreatingNewSession() async throws {
        let lock = NSLock()
        var windowRequests = 0
        var startRequests = 0
        MockSabrProtocol.use { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/window") {
                lock.lock()
                windowRequests += 1
                let attempt = windowRequests
                lock.unlock()
                if attempt == 1 { return (503, Data()) }
                return (200, Data("""
                {
                  "sessionId":"example","generation":7,"ready":true,
                  "audio":{"initUrl":"sabr/playback/example/140/init?generation=7","segments":[]},
                  "video":{"initUrl":"sabr/playback/example/137/init?generation=7","segments":[]}
                }
                """.utf8))
            }
            lock.lock()
            startRequests += 1
            lock.unlock()
            return (400, Data())
        }
        let response = try await fixtureService().window(
            sessionId: "example", selection: fixtureSelection(),
            generation: 7, positionMs: 0
        )
        XCTAssertTrue(response.ready)
        XCTAssertEqual(lock.withLock { windowRequests }, 2)
        XCTAssertEqual(lock.withLock { startRequests }, 0,
                       "Short network outages must not restart playback")
    }

    func testSabrHTTPStagesIdentify404WithoutLoggingPrivateSessionURLs() {
        // Only fixed route names are returned; the opaque session ID must
        // never leak into the device log via its failure classification.
        let sensitive = "private-session-bearer-123"
        XCTAssertEqual(SabrHTTPFailureStage.classify(
            method: "POST", path: "sabr/playback/abc123def45"
        ), "session-start")
        XCTAssertEqual(SabrHTTPFailureStage.classify(
            method: "POST", path: "sabr/playback/\(sensitive)/window"
        ), "window")
        XCTAssertEqual(SabrHTTPFailureStage.classify(
            method: "POST", path: "sabr/playback/\(sensitive)/prefetch"
        ), "prefetch")
        XCTAssertEqual(SabrHTTPFailureStage.classify(
            method: "POST", path: "sabr/playback/\(sensitive)/seek"
        ), "session-seek")
        XCTAssertEqual(SabrHTTPFailureStage.classify(
            method: "DELETE", path: "sabr/playback/\(sensitive)"
        ), "session-release")
        XCTAssertEqual(SabrHTTPFailureStage.classify(
            method: "GET", path: "segment", mediaResource: "init"
        ), "media-init")
        XCTAssertEqual(SabrHTTPFailureStage.classify(
            method: "GET", path: "segment", mediaResource: "init.mp4"
        ), "media-init")
        XCTAssertEqual(SabrHTTPFailureStage.classify(
            method: "GET", path: "segment", mediaResource: "149"
        ), "media-fragment")
        XCTAssertEqual(SabrHTTPFailureStage.classify(
            method: "GET", path: "some/custom/path/\(sensitive)"
        ), "other")
        XCTAssertFalse(SabrHTTPFailureStage.classify(
            method: "POST", path: "sabr/playback/\(sensitive)/window"
        ).contains(sensitive))
    }

    func testVanishedSession404IsNotRepeatedByEarlyTransportRetry() async throws {
        let lock = NSLock()
        var attempts = 0
        MockSabrProtocol.use { _ in
            lock.lock()
            attempts += 1
            lock.unlock()
            return (404, Data(#"{"error":"Session not found"}"#.utf8))
        }
        do {
            _ = try await fixtureService().fragmentData(
                "sabr/playback/example/137/segment/1?generation=7",
                sessionId: "example", itag: 137, generation: 7
            )
            XCTFail("A lost session must be handed off to fresh-session recovery")
        } catch SabrFailure.server(let code, _) {
            XCTAssertEqual(code, 404)
        }
        XCTAssertEqual(lock.withLock { attempts }, 1)
    }

    func testGoCombinedSabrWindowUsesOneRequest() async throws {
        let lock = NSLock()
        var paths: [String] = []
        MockSabrProtocol.use { request in
            let path = request.url?.path ?? ""
            lock.lock()
            paths.append(path)
            lock.unlock()
            if path.hasSuffix("/window") {
                return (200, Data("""
                {
                  "sessionId":"example","generation":7,"ready":true,
                  "durationMs":120000,"endOfStream":false,
                  "audio":{"initUrl":"sabr/playback/example/140/init?generation=7",
                           "segments":[{"url":"sabr/playback/example/140/segment/1?generation=7",
                                        "startMs":5000,"durationMs":4000}]},
                  "video":{"initUrl":"sabr/playback/example/137/init?generation=7",
                           "segments":[{"url":"sabr/playback/example/137/segment/1?generation=7",
                                        "startMs":5000,"durationMs":4000}]}
                }
                """.utf8))
            }
            return (404, Data())
        }
        let service = try fixtureService()
        let received = try await service.window(
            sessionId: "example", selection: fixtureSelection(), generation: 7,
            positionMs: 5_000,
            ranges: [
                SabrBufferedRange(itag: 140, startMs: 5_000, endMs: 9_000),
                SabrBufferedRange(itag: 137, startMs: 5_000, endMs: 9_000)
            ],
            buffer: SabrBufferSettings()
        )
        XCTAssertTrue(received.ready)
        XCTAssertEqual(received.generation, 7)
        XCTAssertEqual(received.video?.segments.first?.startMs, 5_000)
        let requests = lock.withLock { paths }
        XCTAssertEqual(requests, ["/api/sabr/playback/example/window"])
    }

    func testGoWindowPollsPendingDemandOnSameSession() async throws {
        // A 202 response is retried on the same combined Go endpoint.
        let lock = NSLock()
        var paths: [String] = []
        MockSabrProtocol.use { request in
            let path = request.url?.path ?? ""
            lock.lock()
            paths.append(path)
            let count = paths.count
            lock.unlock()
            if path.hasSuffix("/window") {
                if count < 2 {
                    return (202, Data(
                        #"{"ready":false,"generation":4,"status":"repositioning","retryAfterMs":150}"#.utf8))
                }
                return (200, Data("""
                {
                  "sessionId":"example","generation":4,"ready":true,
                  "audio":{"initUrl":"sabr/playback/example/140/init?generation=4","segments":[]},
                  "video":{"initUrl":"sabr/playback/example/137/init?generation=4","segments":[]}
                }
                """.utf8))
            }
            return (404, Data())
        }
        let received = try await fixtureService().window(
            sessionId: "example", selection: fixtureSelection(), generation: 4,
            positionMs: 58_907
        )
        XCTAssertTrue(received.ready)
        let actual = lock.withLock { paths }
        XCTAssertEqual(actual, Array(repeating: "/api/sabr/playback/example/window", count: 2))
    }

    func testProgressiveFragmentHeartbeatUsesPrefetchWithoutNewPositionOrSession() async throws {
        // A ready /window response can still describe an as-yet-unreadable
        // media fragment. Its refresh must not reset the seek position, nor
        // create a new token or bypass /prefetch's targeted-demand behavior.
        let lock = NSLock()
        var requests: [(String, String)] = []
        MockSabrProtocol.use { request in
            lock.lock()
            requests.append((request.httpMethod ?? "", request.url?.path ?? ""))
            lock.unlock()
            return (202, Data(#"{"ready":false,"status":"repositioning"}"#.utf8))
        }
        let service = try fixtureService()
        try await service.refreshMediaPrefetch(
            sessionId: "example", selection: fixtureSelection(),
            generation: 7, positionMs: 58_907,
            buffer: SabrBufferSettings(), requestedBufferGoalMs: 20_000
        )
        let captured = lock.withLock { requests }
        XCTAssertEqual(captured.count, 1)
        XCTAssertEqual(captured.first?.0, "POST")
        XCTAssertEqual(captured.first?.1,
                       "/api/sabr/playback/example/prefetch")
    }

    func testCachedSabrPayloadSHA256DistinguishesTruncatedAndMutatedBytes() {
        // The cache hashes the downloaded payload once, then verifies each
        // local read. An altered file must not be decoded as valid media.
        let payload = Data([0, 0, 0, 12, 109, 111, 111, 102, 1, 2, 3, 4])
        let digest = SHA256.hash(data: payload)
        XCTAssertTrue(SabrCachedPayloadIntegrity.matches(
            payload, count: payload.count, sha256: digest
        ))
        XCTAssertFalse(SabrCachedPayloadIntegrity.matches(
            Data(payload.dropLast()), count: payload.count, sha256: digest
        ))
        var tampered = payload
        tampered[9] ^= 0xff
        XCTAssertFalse(SabrCachedPayloadIntegrity.matches(
            tampered, count: payload.count, sha256: digest
        ))
        XCTAssertFalse(SabrCachedPayloadIntegrity.matches(
            payload, count: payload.count + 1, sha256: digest
        ))
    }

    func testCachedMediaIsRefetchedAfterOnDiskBitFlipOrTruncation() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("typetype-cache-test-\(UUID().uuidString)", isDirectory: true)
        let cache = SabrFragmentCache(maxMiB: 64, cacheDirectory: folder)
        defer {
            // The test cleans up on success or failure; the actor also
            // removes files after clear().
            try? FileManager.default.removeItem(at: folder)
        }
        let key = "test-media"
        let original = Data([0, 0, 0, 16, 109, 111, 111, 102, 1, 2, 3, 4, 5, 6, 7, 8])
        let received = try await cache.data(for: key) { original }
        XCTAssertEqual(received, original)
        let files = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil
        )
        let file = try XCTUnwrap(files.first)
        XCTAssertEqual(files.count, 1)

        var changed = original
        changed[changed.count - 1] ^= 0xff
        try changed.write(to: file, options: .atomic)
        let recovered = try await cache.data(for: key) { original }
        XCTAssertEqual(recovered, original,
                       "Same-length corruption must be discarded and fetched anew")

        let fileAfterRecovery = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil
        ).first)
        try Data(original.prefix(3)).write(to: fileAfterRecovery, options: .atomic)
        let repaired = try await cache.data(for: key) { original }
        XCTAssertEqual(repaired, original,
                       "A truncated file must never reach the decoder")
        let cachedItems = await cache.itemCount
        XCTAssertEqual(cachedItems, 1)
        await cache.clear()
    }

    func testPreloadedSegmentsReusedFromDiskAndBounded() async throws {
        let lock = NSLock()
        var calls = 0
        MockSabrProtocol.use { request in
            lock.lock()
            calls += 1
            lock.unlock()
            guard request.httpMethod == "GET",
                  request.url?.path.contains("/sabr/playback/example/") == true else {
                return (400, Data())
            }
            return (200, Data(repeating: 0xAB, count: 1_024))
        }
        let cache = SabrFragmentCache(maxMiB: 64)
        let service = try fixtureService()
        let url1 = "sabr/playback/example/140/segment/1?generation=7"
        let url2 = "sabr/playback/example/137/segment/1?generation=7"
        try await cache.preloadFully([
            SabrMediaReference(url: url1, itag: 140, startMs: 0, durationMs: 4_000),
            SabrMediaReference(url: url2, itag: 137, startMs: 0, durationMs: 4_000)
        ], service: service, sessionId: "example", generation: 7)
        let cached = try await cache.data(for: url1) {
            XCTFail("A previously prefetched fragment must not be requested again")
            return Data()
        }
        XCTAssertEqual(cached.count, 1024)
        let count = await cache.itemCount
        let used = await cache.bytesInUse
        XCTAssertEqual(count, 2)
        XCTAssertEqual(used, 2_048)
        let hits = lock.withLock { calls }
        XCTAssertEqual(hits, 2)
        await cache.clear()
    }

    func test202PreparingSegmentRetriesAndReturnsOnlyMedia() async throws {
        let lock = NSLock()
        var requests = 0
        let expected = Data([0, 0, 0, 8, 0x6d, 0x64, 0x61, 0x74])
        MockSabrProtocol.use { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path,
                           "/api/sabr/playback/example/137/segment/1")
            lock.lock()
            requests += 1
            let index = requests
            lock.unlock()
            if index <= 2 {
                return (202, Data(#"{"status":"preparing","retryAfterMs":150}"#.utf8))
            }
            return (200, expected)
        }
        let result = try await fixtureService().fragmentData(
            "sabr/playback/example/137/segment/1?generation=7",
            sessionId: "example", itag: 137, generation: 7
        )
        XCTAssertEqual(result, expected, "202 JSON must never reach MP4 decoding")
        let hits = lock.withLock { requests }
        XCTAssertEqual(hits, 3)
    }

    func testDownloadFailureDoesNotPopulateCache() async throws {
        MockSabrProtocol.use { _ in (503, Data(#"{"error":"unavailable"}"#.utf8)) }
        let cache = SabrFragmentCache(maxMiB: 64)
        let service = try fixtureService()
        let url = "sabr/playback/example/137/segment/1?generation=7"
        do {
            try await cache.preloadFully([
                SabrMediaReference(url: url, itag: 137, startMs: 0, durationMs: 4_000)
            ], service: service, sessionId: "example", generation: 7)
            XCTFail("A failed download must not be advertised as cached")
        } catch SabrFailure.server(let code, _) {
            XCTAssertEqual(code, 503)
        }
        let count = await cache.itemCount
        XCTAssertEqual(count, 0)
        await cache.clear()
    }
    func testGoPlaybackStartAlwaysUsesStandardSessionRoute() async throws {
        let lock = NSLock()
        var requests: [(String, String?)] = []
        MockSabrProtocol.use { request in
            lock.lock()
            requests.append((request.url?.path ?? "", request.url?.query))
            lock.unlock()
            return (202, Data(
                #"{"sessionId":"new-session","generation":0,"ready":false,"status":"IDLE"}"#.utf8
            ))
        }
        let service = try fixtureService()
        _ = try await service.start(videoId: "abc123def45",
                                    selection: fixtureSelection(), positionMs: 59_584)
        _ = try await service.start(videoId: "abc123def45",
                                    selection: fixtureSelection(), positionMs: 59_584)
        let captured = lock.withLock { requests }
        XCTAssertEqual(captured.count, 2)
        XCTAssertEqual(captured[0].0, "/api/sabr/playback/abc123def45")
        XCTAssertNil(captured[0].1)
        XCTAssertEqual(captured[1].0, "/api/sabr/playback/abc123def45")
        XCTAssertNil(captured[1].1)
    }

    func testServer1171ReleaseImmediatelyFreesSabrSession() async throws {
        let lock = NSLock()
        var requests: [(String, String)] = []
        MockSabrProtocol.use { request in
            lock.lock()
            requests.append((request.httpMethod ?? "", request.url?.path ?? ""))
            lock.unlock()
            // The new server release endpoint is idempotent (HTTP 204).
            return (204, Data())
        }
        let service = try fixtureService()
        try await service.release(sessionId: "session-token")
        try await service.release(sessionId: "session-token")
        try await service.release(sessionId: "")
        let captured = lock.withLock { requests }
        XCTAssertEqual(captured.count, 2)
        XCTAssertTrue(captured.allSatisfy { $0.0 == "DELETE" })
        XCTAssertTrue(captured.allSatisfy {
            $0.1 == "/api/sabr/playback/session-token"
        })
    }

    func testUnplayableSabrBootstrapIsTerminalNotNetworkRetry() async throws {
        MockSabrProtocol.use { request in
            if request.url?.path == "/api/streams/youtube/sabr/bootstrap" {
                return (422, Data(
                    #"{"error":"No compatible stream is available for this video","code":"no_playable_streams"}"#.utf8
                ))
            }
            return (404, Data())
        }
        let service = try fixtureService()
        do {
            _ = try await service.bootstrap(
                videoURL: "https://www.youtube.com/watch?v=abc123def45"
            )
            XCTFail("Permanently unavailable video must not be retried")
        } catch SabrFailure.unavailable {
            // Expected: do not hammer the server for media it cannot serve.
        }
    }

    func testPermanent404ContentUnavailableDoesNotTriggerNewSabrSession() async throws {
        MockSabrProtocol.use { _ in
            (404, Data(
                #"{"error":"This content is not available","code":"content_unavailable"}"#.utf8
            ))
        }
        let service = try fixtureService()
        do {
            _ = try await service.bootstrap(
                videoURL: "https://www.youtube.com/watch?v=abc123def45"
            )
            XCTFail("Content-unavailable response must be terminal")
        } catch SabrFailure.unavailable {
            // Expected. Only structured 404 content_unavailable is terminal;
            // unstructured 404 is still eligible for session recovery.
        }
    }

}
