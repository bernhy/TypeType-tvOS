import Foundation
import XCTest
import UIKit
@testable import TypeTypeTV

final class TVPlaylistAndThumbnailTests: XCTestCase {
    func testThumbnailDecoderPreservesShapeWithinPixelBudget() throws {
        let originalSize = CGSize(width: 64, height: 32)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let png = UIGraphicsImageRenderer(size: originalSize, format: format).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(origin: .zero, size: originalSize))
        }
        let decoded = try XCTUnwrap(TVThumbnailDecoder.decode(png)?.cgImage)
        XCTAssertLessThanOrEqual(decoded.width, TVThumbnailDecoder.maximumPixelDimension)
        XCTAssertLessThanOrEqual(decoded.height, TVThumbnailDecoder.maximumPixelDimension)
        XCTAssertEqual(decoded.width, 64)
        XCTAssertEqual(decoded.height, 32)
    }

    func testThumbnailSizingAndSharedPublicImageKeys() throws {
        let image = try XCTUnwrap(URL(string: "https://typetype.example/api/files/image"))
        let sameURL = try XCTUnwrap(URL(string: "https://typetype.example/api/files/image"))
        let otherServer = try XCTUnwrap(URL(string: "https://other.example/api/files/image"))
        let external = try XCTUnwrap(URL(string: "https://cdn.example/image"))

        XCTAssertEqual(TVThumbnailRequestPolicy.pixelLimit(1), 64)
        XCTAssertEqual(TVThumbnailRequestPolicy.pixelLimit(1_024), 1_024)
        XCTAssertEqual(TVThumbnailRequestPolicy.pixelLimit(9_999), 2_048)

        // The same public image is shared regardless of which account
        // discovered it, including a public image proxied by TypeType.
        let key = TVThumbnailRequestPolicy.cacheKey(url: image, pixels: 1_024)
        XCTAssertEqual(key, TVThumbnailRequestPolicy.cacheKey(url: sameURL, pixels: 1_024))
        XCTAssertEqual(key, image.absoluteString + "\n#pixels=1024")

        // Different delivered images and different decode sizes remain
        // separate; publicly available CDN thumbnails share the same key.
        XCTAssertNotEqual(key, TVThumbnailRequestPolicy.cacheKey(url: otherServer, pixels: 1_024))
        XCTAssertNotEqual(key, TVThumbnailRequestPolicy.cacheKey(url: image, pixels: 2_048))
        let alternateQuality = try XCTUnwrap(
            URL(string: "https://typetype.example/api/files/image?quality=high")
        )
        XCTAssertNotEqual(key, TVThumbnailRequestPolicy.cacheKey(
            url: alternateQuality, pixels: 1_024
        ))
        XCTAssertEqual(
            TVThumbnailRequestPolicy.cacheKey(url: external, pixels: 1_024),
            external.absoluteString + "\n#pixels=1024"
        )
    }

    func testPublicImageRequestsAreAnonymousButPrivateMediaStayAuthenticated() {
        let origin = URL(string: "https://instance.example/")!
        for path in [
            "/api/proxy?url=https%3A%2F%2Fi.ytimg.com%2Fvi%2Fabc123def45%2Fhqdefault.jpg",
            "/api/dearrow/thumbnail?videoId=abc123def45&time=30",
            "/proxy?url=https%3A%2F%2Fi.ytimg.com%2Fvi%2Fabc123def45%2Fhqdefault.jpg"
        ] {
            XCTAssertTrue(TVThumbnailRequestPolicy.isPublicServerImage(
                URL(string: "https://instance.example" + path)!, origin: origin
            ))
        }
        for address in [
            "https://instance.example/api/files/private.jpg",
            "https://instance.example/api/streams/youtube/sabr",
            "https://other.example/api/proxy?url=x",
            "http://instance.example/api/proxy?url=x"
        ] {
            XCTAssertFalse(TVThumbnailRequestPolicy.isPublicServerImage(
                URL(string: address)!, origin: origin
            ))
        }
    }

    func testThumbnailReappearanceReusesResolvedCacheWithoutRetryingFallbacks() throws {
        let request = TVThumbnailRequest(
            primary: nil, fallbackPrimary: nil, videoURL: "https://youtu.be/ABCDEFGHIJK",
            origin: URL(string: "https://instance.example/")!, pixels: 1_024, quality: .standard
        )
        let first = try XCTUnwrap(request.candidates.first)
        let fallback = try XCTUnwrap(request.candidates.dropFirst().first)
        let previous = TVThumbnailResolvedSource(request: request, source: fallback)

        var lookedUp: [URL] = []
        let restored = try XCTUnwrap(request.cachedSelection(previous: previous) { source -> String? in
            lookedUp.append(source)
            return source == fallback ? "fallback" : nil
        })
        XCTAssertEqual(lookedUp, [fallback])
        XCTAssertEqual(restored.source, fallback)
        XCTAssertTrue(restored.confirmed)

        let firstHit = try XCTUnwrap(request.cachedSelection(previous: nil) {
            $0 == first ? "preferred" : nil
        })
        XCTAssertEqual(firstHit.source, first)
        XCTAssertTrue(firstHit.confirmed)
        let preview = try XCTUnwrap(request.cachedSelection(previous: nil) {
            $0 == fallback ? "fallback" : nil
        })
        XCTAssertEqual(preview.source, fallback)
        XCTAssertFalse(preview.confirmed, "A new cell must still try the preferred artwork")

        let changed = TVThumbnailRequest(
            primary: URL(string: "https://instance.example/api/dearrow/thumbnail?videoId=ABCDEFGHIJK&time=12")!,
            fallbackPrimary: nil, videoURL: request.videoURL, origin: request.origin,
            pixels: request.pixels, quality: request.quality
        )
        lookedUp = []
        let changedPreview = try XCTUnwrap(changed.cachedSelection(previous: previous) { source -> String? in
            lookedUp.append(source)
            return source == fallback ? "fallback" : nil
        })
        XCTAssertEqual(lookedUp.first, changed.candidates.first)
        XCTAssertEqual(changedPreview.source, fallback)
        XCTAssertFalse(changedPreview.confirmed, "A new DeArrow request must not be bypassed")
        XCTAssertNil(request.cachedSelection(previous: previous) { _ -> String? in nil })
    }

    func testYouTubeThumbnailFallbackFollowsTopShelfServerFirstOrder() throws {
        let origin = try XCTUnwrap(URL(string: "https://instance.example/"))
        let video = "https://www.youtube.com/watch?v=ABCDEFGHIJK"
        let hq = try XCTUnwrap(URL(string: "https://i.ytimg.com/vi/ABCDEFGHIJK/hqdefault.jpg"))
        let mq = try XCTUnwrap(URL(string: "https://i.ytimg.com/vi/ABCDEFGHIJK/mqdefault.jpg"))
        let original = try XCTUnwrap(URL(string: "https://cdn.example.com/dearrow/ABCDEFGHIJK.jpg"))
        func remote(_ url: URL) -> String? {
            URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "url" })?.value
        }
        let standard = TVThumbnailSources.urls(primary: nil, videoURL: video, origin: origin)
        XCTAssertEqual(standard.count, 4)
        XCTAssertEqual(standard.map(\.path), ["/api/proxy", "/api/proxy",
                                                   hq.path, mq.path])
        XCTAssertEqual(remote(standard[0]), hq.absoluteString)
        XCTAssertEqual(remote(standard[1]), mq.absoluteString)
        XCTAssertEqual(Array(standard.suffix(2)), [hq, mq])
        // TypeType-provided artwork stays first, even when its host is not
        // eligible for the public/anonymous Top Shelf proxy.
        XCTAssertEqual(TVThumbnailSources.urls(
            primary: original, videoURL: video, origin: origin
        ), [original] + standard)
        XCTAssertEqual(TVThumbnailSources.urls(
            primary: hq, videoURL: video, origin: origin
        ), standard, "A canonical YouTube primary must go through TypeType first")
        XCTAssertEqual(TVThumbnailSources.urls(
            primary: original, videoURL: nil, origin: origin
        ), [original])
        XCTAssertTrue(TVThumbnailSources.urls(
            primary: nil, videoURL: nil, origin: origin
        ).isEmpty)

        let deArrow = URL(string:
            "https://instance.example/dearrow/thumbnail?videoId=ABCDEFGHIJK&time=12")!
        let serverArtwork = TVThumbnailSources.urls(
            primary: deArrow, videoURL: video, origin: origin
        )
        XCTAssertEqual(serverArtwork.first?.path, "/api/dearrow/thumbnail")
        XCTAssertEqual(Array(serverArtwork.dropFirst()), standard)
    }

    func testHeroArtworkPrefersMaxResolutionAndPreservesDeArrow() throws {
        let origin = URL(string: "https://instance.example/")!
        let video = "https://youtu.be/ABCDEFGHIJK"
        let hq = URL(string: "https://i.ytimg.com/vi/ABCDEFGHIJK/hqdefault.jpg")!
        let custom = URL(string: "https://cdn.example/dearrow/ABCDEFGHIJK.webp")!
        let hero = TVThumbnailSources.urls(
            primary: hq, videoURL: video, origin: origin, quality: .hero
        )
        XCTAssertEqual(hero.count, 10)
        XCTAssertEqual(hero.prefix(5).map(\.path), Array(repeating: "/api/proxy", count: 5))
        let remote = URLComponents(url: hero[0], resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "url" })?.value
        XCTAssertEqual(remote, "https://i.ytimg.com/vi/ABCDEFGHIJK/maxresdefault.jpg")
        XCTAssertEqual(hero[5].lastPathComponent, "maxresdefault.jpg")
        XCTAssertEqual(hero[6].lastPathComponent, "hq720.jpg")
        XCTAssertEqual(hero[8], hq)
        XCTAssertEqual(hero[9].lastPathComponent, "mqdefault.jpg")
        XCTAssertEqual(TVThumbnailSources.urls(
            primary: custom, videoURL: video, origin: origin, quality: .hero
        ), [custom] + hero)
        let deArrow = URL(string:
            "https://instance.example/api/dearrow/thumbnail?videoId=ABCDEFGHIJK&time=12")!
        XCTAssertEqual(TVThumbnailSources.urls(
            primary: deArrow, videoURL: video, origin: origin, quality: .hero
        ).first, deArrow)
        XCTAssertEqual(TVThumbnailSources.urls(
            primary: hq, videoURL: video, origin: origin
        ).count, 4, "Grid cells must not fetch high-resolution variants")
    }

    func testYouTubePlaceholderFallbackInStandardCardsAndHero() {
        func artwork(width: CGFloat, height: CGFloat) -> UIImage {
            // UIImageRenderer defaults to the simulator's screen scale.
            // Pixel-based thumbnail validation must use exact 1x pixels,
            // otherwise a 120x90 fixture is decoded as 240x180 at 2x.
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let renderer = UIGraphicsImageRenderer(
                size: CGSize(width: width, height: height), format: format
            )
            return renderer.image { context in
                UIColor.red.setFill()
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            }
        }

        let placeholder = artwork(width: 120, height: 90)
        let validMQ = artwork(width: 320, height: 180)
        let validHQ = artwork(width: 480, height: 360)
        let validHero = artwork(width: 640, height: 360)
        let videoID = "ABCDEFGHIJK"

        for name in ["maxresdefault.jpg", "hq720.jpg", "sddefault.jpg",
                     "hqdefault.jpg", "mqdefault.jpg"] {
            let direct = URL(string: "https://i.ytimg.com/vi/\(videoID)/\(name)")!
            var proxied = URLComponents(string: "https://instance.example/api/proxy")!
            proxied.queryItems = [
                URLQueryItem(name: "url", value: direct.absoluteString)
            ]
            let proxyURL = proxied.url!
            for url in [direct, proxyURL] {
                XCTAssertFalse(
                    TVThumbnailSources.accepts(placeholder, from: url, quality: .standard),
                    "\(name): 120x90 placeholder must be rejected in standard cards"
                )
                XCTAssertFalse(
                    TVThumbnailSources.accepts(placeholder, from: url, quality: .hero),
                    "\(name): 120x90 placeholder must be rejected in hero"
                )
                XCTAssertTrue(TVThumbnailSources.accepts(validMQ, from: url,
                                                         quality: .standard))
            }
        }

        let mq = URL(string: "https://i.ytimg.com/vi/\(videoID)/mqdefault.jpg")!
        let hq = URL(string: "https://i.ytimg.com/vi/\(videoID)/hqdefault.jpg")!
        XCTAssertTrue(TVThumbnailSources.accepts(validMQ, from: mq, quality: .standard))
        XCTAssertTrue(TVThumbnailSources.accepts(validHQ, from: hq, quality: .standard))
        XCTAssertTrue(TVThumbnailSources.accepts(validHQ, from: hq, quality: .hero))

        let maxres = URL(string:
            "https://i.ytimg.com/vi/\(videoID)/maxresdefault.jpg")!
        XCTAssertFalse(TVThumbnailSources.accepts(validHQ, from: maxres, quality: .hero))
        XCTAssertTrue(TVThumbnailSources.accepts(validHero, from: maxres, quality: .hero))

        // Custom images are unrestricted, but TypeType's DeArrow renderer
        // must not claim a 120x90 HTTP-200 placeholder as real artwork.
        let custom = URL(string: "https://cdn.example/dearrow/\(videoID).webp")!
        let deArrow = URL(string:
            "https://instance.example/api/dearrow/thumbnail?videoId=\(videoID)&time=12")!
        XCTAssertTrue(TVThumbnailSources.accepts(placeholder, from: custom,
                                                 quality: .standard))
        XCTAssertTrue(TVThumbnailSources.accepts(placeholder, from: custom,
                                                 quality: .hero))
        XCTAssertFalse(TVThumbnailSources.accepts(placeholder, from: deArrow,
                                                  quality: .standard))
        XCTAssertFalse(TVThumbnailSources.accepts(placeholder, from: deArrow,
                                                  quality: .hero))
        XCTAssertTrue(TVThumbnailSources.accepts(validMQ, from: deArrow,
                                                 quality: .standard))
    }

    func testEmptyStoredWatchLaterAndPlaylistThumbnailsCanRecover() throws {
        let origin = URL(string: "https://instance.example/")!
        let watchLater = try JSONDecoder().decode(TVWatchLaterDTO.self, from: Data(#"""
        {"url":"https://www.youtube.com/watch?v=ABCDEFGHIJK",
         "title":"Missing persisted thumbnail","thumbnail":"","channelName":"Author",
         "duration":120}
        """#.utf8))
        let playlist = try JSONDecoder().decode(TVPlaylistVideoDTO.self, from: Data(#"""
        {"url":"https://youtu.be/ABCDEFGHIJK",
         "title":"Missing persisted thumbnail","thumbnail":"","duration":120}
        """#.utf8))
        for video in [watchLater.video, playlist.video] {
            let urls = TVThumbnailSources.urls(
                primary: URL(string: video.thumbnailUrl ?? ""),
                videoURL: video.url, origin: origin
            )
            XCTAssertEqual(urls.count, 4)
            XCTAssertEqual(urls[0].path, "/api/proxy")
            XCTAssertEqual(urls.last?.absoluteString,
                           "https://i.ytimg.com/vi/ABCDEFGHIJK/mqdefault.jpg")
        }
    }

    func testThumbnailFallbackRejectsSpoofedOrUnsupportedVideoAddresses() throws {
        let origin = URL(string: "https://instance.example/")!
        let original = try XCTUnwrap(URL(string: "https://cdn.example.com/cover.webp"))
        for videoURL in [
            "https://youtube.com.evil.example/watch?v=ABCDEFGHIJK",
            "https://www.youtube.com/watch?v=not-an-id",
            "https://www.twitch.tv/videos/123456789",
            "file:///private/ABCDEFGHIJK"
        ] {
            XCTAssertTrue(TVThumbnailSources.urls(
                primary: nil, videoURL: videoURL, origin: origin
            ).isEmpty)
            XCTAssertEqual(TVThumbnailSources.urls(
                primary: original, videoURL: videoURL, origin: origin
            ), [original])
        }
        XCTAssertEqual(TVThumbnailSources.urls(
            primary: nil, videoURL: "https://youtu.be/ABCDEFGHIJK", origin: origin
        ).first?.path, "/api/proxy")
    }

    func testThumbnailDecoderDownsamplesButPreservesAspectRatio() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let data = UIGraphicsImageRenderer(
            size: CGSize(width: 800, height: 400), format: format
        ).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 800, height: 400))
        }
        let image = try XCTUnwrap(
            TVThumbnailDecoder.decode(data, maximumDimension: 128)?.cgImage
        )
        XCTAssertLessThanOrEqual(image.width, 128)
        XCTAssertLessThanOrEqual(image.height, 128)
        XCTAssertEqual(Double(image.width) / Double(image.height), 2, accuracy: 0.02)
    }

    func testMediaURLsCannotEscapeOriginViaProtocolRelativePath() throws {
        let https = try TypeTypeAPI(address: "https://typetype.example")
        XCTAssertEqual(
            https.relativeMediaURL("/api/files/image.jpg")?.absoluteString,
            "https://typetype.example/api/files/image.jpg"
        )
        XCTAssertEqual(
            https.relativeMediaURL("media/segment.m4s")?.absoluteString,
            "https://typetype.example/media/segment.m4s"
        )
        XCTAssertEqual(
            https.relativeMediaURL("https://cdn.example/thumb.jpg")?.absoluteString,
            "https://cdn.example/thumb.jpg"
        )
        XCTAssertNil(https.relativeMediaURL("//untrusted.example/thumb.jpg"))
        XCTAssertNil(https.relativeMediaURL("javascript:alert(1)"))
        XCTAssertNil(https.relativeMediaURL("http://untrusted.example/thumb.jpg"))

        let local = try TypeTypeAPI(address: "http://192.168.0.42:8080")
        XCTAssertNil(local.relativeMediaURL("//untrusted.example/segment.m4s"))
        XCTAssertEqual(
            local.relativeMediaURL("/media/segment.m4s")?.absoluteString,
            "http://192.168.0.42:8080/media/segment.m4s"
        )
    }

    func testOversizedHistoryProgressCannotOverflowMilliseconds() throws {
        let raw = Data(#"""
        {"id":"history1","url":"https://youtu.be/abc123def45",
         "title":"Example","thumbnail":"","channelName":"Channel",
         "duration":120,"progress":9223372036854775807}
        """#.utf8)
        let entry = try JSONDecoder().decode(TVHistoryDTO.self, from: raw)
        XCTAssertEqual(entry.video.watchPositionMs,
                       (Int64.max / 1_000) * 1_000)
    }

    func testVideoProgressHasGoDefaultLastMinuteThreshold() {
        let base = VideoItem(
            id: "sample", title: "Sample", url: "https://youtu.be/abc123def45",
            thumbnailUrl: nil, uploaderName: "Channel", duration: 120, isLive: false
        )
        let partial = base.withProgress(40_000)
        XCTAssertEqual(partial.watchPositionMs, 40_000)
        XCTAssertEqual(partial.watched, false)
        XCTAssertEqual(base.withProgress(60_000).watched, true)
        XCTAssertEqual(base.withProgress(120_000).watched, true)
        XCTAssertEqual(base.withProgress(0).watched, false)
    }

    func testPlaylistVideosPreserveProgressAndChannelMetadata() throws {
        let text = #"""
        {
          "id":"playlist-1","name":"Favorites from home","description":"A list",
          "videoCount":1,
          "videos":[{
            "url":"https://www.youtube.com/watch?v=abc123def45",
            "title":"Sample","thumbnail":"https://img.example/a.jpg",
            "duration":120,"channelName":"Channel",
            "channelUrl":"https://www.youtube.com/@channel",
            "watchPosition":110000,"watched":true
          }]
        }
        """#
        let playlist = try JSONDecoder().decode(
            TVPlaylistDTO.self, from: Data(text.utf8)
        )
        XCTAssertEqual(playlist.name, "Favorites from home")
        XCTAssertEqual(playlist.count, 1)
        let video = try XCTUnwrap(playlist.items.first)
        XCTAssertEqual(video.watchPositionMs, 110_000)
        XCTAssertEqual(video.watched, true)
        XCTAssertEqual(video.uploaderUrl, "https://www.youtube.com/@channel")
        XCTAssertEqual(video.duration, 120)
    }

    func testPlaylistAndChannelBlockPayloadMatchTypeTypeServer() throws {
        var video = VideoItem(
            id: "abc", title: "A video", url: "https://youtu.be/abc123def45",
            thumbnailUrl: "https://img.example/thumb.jpg", uploaderName: "Channel",
            duration: 72, isLive: false
        )
        video.uploaderUrl = "https://www.youtube.com/@thechannel"
        let added = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(TVPlaylistVideoWrite(video: video))
        ) as? [String: Any]
        XCTAssertEqual(added?["url"] as? String, video.url)
        XCTAssertEqual(added?["channelUrl"] as? String, video.uploaderUrl)
        XCTAssertEqual(added?["duration"] as? Int, 72)

        let blocked = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(
                TVBlockWrite(url: video.uploaderUrl!, name: video.uploaderName,
                             thumbnailUrl: nil)
            )
        ) as? [String: Any]
        XCTAssertEqual(blocked?["name"] as? String, "Channel")
        XCTAssertNil(blocked?["global"])
        XCTAssertEqual(blocked?["url"] as? String, video.uploaderUrl)
    }
}
