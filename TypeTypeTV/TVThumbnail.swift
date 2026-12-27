import SwiftUI
import UIKit
import ImageIO

/// Decode only a bounded thumbnail instead of eagerly expanding potentially
/// huge third-party images. This limits memory spikes from highly compressed
/// CDN artwork without changing the original aspect ratio.
enum TVThumbnailDecoder {
    static let maximumPixelDimension = 2_048

    static func decode(_ data: Data, maximumDimension: Int = maximumPixelDimension) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: TVThumbnailRequestPolicy.pixelLimit(maximumDimension),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(
            source, 0, options as CFDictionary
        ) else { return nil }
        return UIImage(cgImage: image)
    }

    // Sprite coordinates refer to the original image, not a downsampled
    // thumbnail. Keep the same 4096px bound as the existing seek loader.
    static func decodeStoryboardPage(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              (1...4096).contains(width), (1...4096).contains(height),
              width * height <= 8_388_608,
              let image = CGImageSourceCreateImageAtIndex(source, 0, [
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}

/// A decoded UIImage is immutable after its CGImage-backed creation and can
/// safely cross from a worker task to the MainActor for display.
private struct TVThumbnailDecoded: @unchecked Sendable {
    let image: UIImage
}

/// Public TypeType/YouTube artwork is independent of account membership.
/// Reuse identical images across accounts, keyed by the complete source URL
/// (including query parameters) and the requested decode size.
enum TVThumbnailRequestPolicy {
    static func pixelLimit(_ requested: Int) -> Int {
        min(TVThumbnailDecoder.maximumPixelDimension, max(64, requested))
    }

    static func cacheKey(url: URL, pixels: Int) -> String {
        "\(url.absoluteString)\n#pixels=\(pixelLimit(pixels))"
    }
    /// Public image routes are intentionally guest-accessible. Keep account
    /// authentication for private TypeType media but not for these endpoints.
    static func isPublicServerImage(_ url: URL, origin: URL) -> Bool {
        guard url.scheme == origin.scheme,
              url.host?.lowercased() == origin.host?.lowercased(),
              url.port == origin.port else { return false }
        return ["/api/proxy", "/api/dearrow/thumbnail",
                "/proxy", "/dearrow/thumbnail"].contains(url.path)
    }
}

/// All TypeType video images share the server-first policy used by Top Shelf.
/// Normal rails remain inexpensive; large detail/startup artwork tries the
/// highest YouTube resolutions before small canonical thumbnails.
enum TVThumbnailImageQuality: String {
    case standard, hero
}

enum TVThumbnailSources {
    /// Only artwork actually downloaded from the current TypeType DeArrow
    /// thumbnail endpoint earns a DeArrow mark. Failed DeArrow attempts
    /// followed by the original/proxy/YouTube image do not show the badge.
    static func isDeArrowArtwork(_ url: URL, origin: URL) -> Bool {
        url.scheme == origin.scheme &&
            url.host?.lowercased() == origin.host?.lowercased() &&
            url.port == origin.port &&
            (url.path == "/api/dearrow/thumbnail" ||
             url.path == "/dearrow/thumbnail")
    }

    static func urls(primary: URL?, fallbackPrimary: URL? = nil,
                     videoURL: String?, origin: URL,
                     quality: TVThumbnailImageQuality = .standard) -> [URL] {
        // DeArrow precedes the original TypeType image. If the DeArrow fetch
        // fails, preserve that original URL before regular proxy/CDN fallback.
        if let fallbackPrimary, let primary, primary != fallbackPrimary {
            let normal = urls(
                primary: fallbackPrimary, videoURL: videoURL, origin: origin,
                quality: quality
            )
            let preferred = TVTopShelfPosterPolicy.publicServerURL(
                primary, origin: origin
            ) ?? primary
            return [preferred] + normal.filter { $0 != preferred }
        }
        let variants = quality == .hero
            ? ["maxresdefault", "hq720", "sddefault", "hqdefault", "mqdefault"]
            : ["hqdefault", "mqdefault"]
        var candidates = TVTopShelfPosterPolicy.candidates(
            primary: primary, videoURL: videoURL ?? "", origin: origin,
            variants: variants, highResolutionFirst: quality == .hero
        )

        // The native app may display account-authorized images and other
        // server-supplied third-party artwork which the credential-free Top
        // Shelf extension deliberately cannot publish. Preserve those URLs;
        // known public hosts are already routed through TypeType's proxy.
        if let primary,
           TVTopShelfPosterPolicy.publicServerURL(primary, origin: origin) == nil {
            candidates.insert(primary, at: 0)
        }
        var ordered: [URL] = []
        for candidate in candidates where !ordered.contains(candidate) {
            ordered.append(candidate)
        }
        return ordered
    }

    /// Some missing high-resolution images return tiny, valid JPEGs rather
    /// than HTTP errors. Check the nested filename for proxied images too.
    static func accepts(_ image: UIImage, from url: URL,
                        quality: TVThumbnailImageQuality) -> Bool {
        let originalURL: URL
        if url.path == "/api/proxy" || url.path == "/proxy",
           let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "url" })?.value,
           let remote = URL(string: raw) {
            originalURL = remote
        } else {
            originalURL = url
        }

        // YouTube returns a valid 120x90 JPEG with HTTP 200 when some
        // thumbnail sizes are unavailable. Reject that placeholder in
        // standard cards too, so the existing HQ/MQ fallbacks can run.
        // The public DeArrow renderer can also return a tiny HTTP-200
        // fallback when a frame is unavailable. Treat those 120x90 images
        // as failed so the original TypeType artwork is tried next.
        // Other custom TypeType/provider artwork is left untouched.
        if url.path == "/api/dearrow/thumbnail" ||
           url.path == "/dearrow/thumbnail" {
            guard let bitmap = image.cgImage else { return false }
            return bitmap.width >= 160 && bitmap.height >= 90
        }
        let host = originalURL.host?.lowercased() ?? ""
        guard host == "ytimg.com" || host.hasSuffix(".ytimg.com") ||
              host == "img.youtube.com" else { return true }
        let filename = originalURL.lastPathComponent.lowercased()
        let variants = ["maxresdefault.jpg", "hq720.jpg", "sddefault.jpg",
                        "hqdefault.jpg", "mqdefault.jpg"]
        guard variants.contains(filename) else { return true }
        guard let bitmap = image.cgImage, bitmap.width >= 160,
              bitmap.height >= 90 else { return false }

        // Preserve the stricter policy for fullscreen hero variants.
        if quality == .hero &&
            ["maxresdefault.jpg", "hq720.jpg", "sddefault.jpg"].contains(filename) {
            return bitmap.width >= 640 && bitmap.height >= 360
        }
        return true
    }
}

/// Keep only the identity and source of a previously resolved thumbnail,
/// not another image reference. A changed request (including DeArrow or
/// decode size) must still resolve its preferred source.
struct TVThumbnailRequest: Equatable {
    let primary: URL?
    let fallbackPrimary: URL?
    let videoURL: String?
    let origin: URL
    let pixels: Int
    let quality: TVThumbnailImageQuality

    var videoIdentity: String {
        origin.absoluteString + "|" + (videoURL ?? primary?.absoluteString ?? "")
    }

    func isFirstParty(_ candidate: URL) -> Bool {
        candidate.host?.lowercased() == origin.host?.lowercased() &&
            candidate.scheme == origin.scheme && candidate.port == origin.port
    }

    var candidates: [URL] {
        TVThumbnailSources.urls(
            primary: primary, fallbackPrimary: fallbackPrimary,
            videoURL: videoURL, origin: origin, quality: quality
        ).filter { $0.scheme == "https" || ($0.scheme == "http" && isFirstParty($0)) }
    }

    func cachedSelection<Value>(
        previous: TVThumbnailResolvedSource?, lookup: (URL) -> Value?
    ) -> (source: URL, value: Value, confirmed: Bool)? {
        // A surviving cell can reuse the artwork it already resolved,
        // including a successful fallback, without retrying failed URLs.
        if let previous, previous.request == self,
           let value = lookup(previous.source) {
            return (previous.source, value, true)
        }
        // A newly created cell can show cached fallback artwork immediately,
        // but must still try its preferred source if that has not resolved.
        for (index, candidate) in candidates.enumerated() {
            if let value = lookup(candidate) {
                return (candidate, value, index == 0)
            }
        }
        return nil
    }
}

struct TVThumbnailResolvedSource: Equatable {
    let request: TVThumbnailRequest
    let source: URL
}

/// A single in-flight HTTP fetch/thumbnail decode per public URL and size.
/// Limit work across the whole TV, not once per lazily materialized card.
/// The URLSession download is asynchronous; ImageIO runs on a detached
/// utility worker, never in SwiftUI's MainActor image-loading task.
private actor TVThumbnailWorkPool {
    static let shared = TVThumbnailWorkPool()
    private struct Entry {
        let task: Task<TVThumbnailDecoded?, Never>
        var subscribers: Set<UUID>
    }
    private var pending: [String: Entry] = [:]
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let maximumConcurrent = 4

    func image(key: String, request: URLRequest, origin: URL,
               firstParty: Bool, pixels: Int, storyboard: Bool = false,
               serverOnly: Bool = false) async -> TVThumbnailDecoded? {
        let subscriber = UUID()
        let task: Task<TVThumbnailDecoded?, Never>
        if var existing = pending[key] {
            existing.subscribers.insert(subscriber)
            pending[key] = existing
            task = existing.task
        } else {
            task = Task.detached(priority: .utility) { () -> TVThumbnailDecoded? in
                await TVThumbnailWorkPool.shared.acquire()
                let result: TVThumbnailDecoded?
                if Task.isCancelled {
                    result = nil
                } else {
                    result = await Self.download(
                        request: request, origin: origin, firstParty: firstParty,
                        pixels: pixels, storyboard: storyboard, serverOnly: serverOnly
                    )
                }
                await TVThumbnailWorkPool.shared.release()
                return result
            }
            pending[key] = Entry(task: task, subscribers: [subscriber])
        }
        // SwiftUI cancels .task when a card scrolls out or a view disappears.
        // Drop that subscriber immediately; only cancel the shared network
        // request once its *last* interested view has gone away.
        return await withTaskCancellationHandler {
            let result = await task.value
            releaseSubscriber(key: key, subscriber: subscriber)
            return Task.isCancelled ? nil : result
        } onCancel: {
            Task { await self.releaseSubscriber(key: key, subscriber: subscriber) }
        }
    }

    private func releaseSubscriber(key: String, subscriber: UUID) {
        guard var entry = pending[key],
              entry.subscribers.remove(subscriber) != nil else { return }
        if entry.subscribers.isEmpty {
            entry.task.cancel()
            pending[key] = nil
        } else {
            pending[key] = entry
        }
    }

    private func acquire() async {
        if active < maximumConcurrent {
            active += 1
        } else {
            await withCheckedContinuation { waiter in waiters.append(waiter) }
        }
    }

    private func release() {
        if waiters.isEmpty {
            active -= 1
        } else {
            waiters.removeFirst().resume()
        }
    }

    private nonisolated static func download(
        request: URLRequest, origin: URL, firstParty: Bool, pixels: Int,
        storyboard: Bool, serverOnly: Bool
    ) async -> TVThumbnailDecoded? {
        do {
            let session = firstParty ? TVNetwork.session(for: origin) : URLSession.shared
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 200, data.count <= 8_000_000,
                  !serverOnly || (http.url?.scheme == origin.scheme &&
                    http.url?.host?.lowercased() == origin.host?.lowercased() &&
                    http.url?.port == origin.port) else { return nil }
            let image = storyboard ? TVThumbnailDecoder.decodeStoryboardPage(data) :
                TVThumbnailDecoder.decode(data, maximumDimension: pixels)
            guard let image else { return nil }
            return TVThumbnailDecoded(image: image)
        } catch {
            // A failed thumbnail must never block browsing or video playback.
            return nil
        }
    }
}

@MainActor
private final class TVThumbnailMemory {
    static let shared = TVThumbnailMemory()
    let cache: NSCache<NSString, UIImage>
    private init() {
        cache = NSCache<NSString, UIImage>()
        cache.countLimit = 100
        cache.totalCostLimit = 128 * 1_048_576
    }

    func configuredCache() -> NSCache<NSString, UIImage> {
        let selected = UserDefaults.standard.integer(forKey: "typetype.thumbnailCacheMiB")
        let bounded = [32, 64, 128, 256].contains(selected) ? selected : 128
        let limit = bounded * 1_048_576
        if cache.totalCostLimit != limit {
            cache.totalCostLimit = limit
        }
        return cache
    }
}

/// Downloads thumbnails through the same verified/pinned session as the API
/// when they originate from the current TypeType instance. CDN images keep
/// Apple's normal system TLS trust; no tokens are forwarded to third parties.
struct TVThumbnail: View {
    let url: URL?
    let origin: URL
    var fallbackPrimary: URL? = nil
    // Default to cover for hero artwork. Card artwork instead uses .fit so
    // focusing it never cuts off faces/text along the edges.
    var contentMode: ContentMode = .fill
    var placeholderSymbol = "play.rectangle.fill"
    // Cards are displayed well below 1024px; larger hero artwork can opt
    // into 2048px without forcing every grid cell to decode a full image.
    var maximumPixelDimension = 1_024
    var videoURL: String? = nil
    var quality: TVThumbnailImageQuality = .standard
    // Leave room below the members-only icon in those video cards.
    var deArrowBadgeTopInset: CGFloat = 8
    @State private var bitmap: UIImage?
    @State private var displayedDeArrowArtwork = false
    @State private var displayedVideoIdentity: String?
    @State private var resolvedSource: TVThumbnailResolvedSource?

    private var thumbnailRequest: TVThumbnailRequest {
        TVThumbnailRequest(
            primary: url, fallbackPrimary: fallbackPrimary, videoURL: videoURL,
            origin: origin, pixels: TVThumbnailRequestPolicy.pixelLimit(maximumPixelDimension),
            quality: quality
        )
    }

    var body: some View {
        let request = thumbnailRequest
        // Both axes stay bounded to the thumbnail viewport. For video
        // cards we use .fit to preserve the whole picture when a focused
        // card grows; hero artwork may still use the default .fill.
        GeometryReader { geometry in
            ZStack {
                if let bitmap {
                    Image(uiImage: bitmap)
                        .resizable()
                        // The server can return 4:3 YouTube hqdefault JPEG
                        // within the DeArrow route when frame extraction
                        // fails. Fit shows pillarboxes (and embedded bars);
                        // fill crops those margins to the 16:9 viewport.
                        // Ordinary cards preserve their original fit policy.
                        .aspectRatio(contentMode: displayedDeArrowArtwork
                            ? .fill : contentMode)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                } else {
                    LinearGradient(
                        colors: [TTTheme.surface, TTTheme.accent.opacity(0.19)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                    Image(systemName: placeholderSymbol)
                        .font(.system(size: 55))
                        .foregroundStyle(TTTheme.accent.opacity(0.5))
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            // Overlay does not contribute to size/focus/layout or trigger a
            // network request. 18pt artwork is sourced from a bundled PNG.
            .overlay(alignment: .topLeading) {
                if bitmap != nil && displayedDeArrowArtwork {
                    Image("DeArrowLogo")
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: 18, height: 18)
                        .padding(4)
                        .background(.black.opacity(0.62),
                                    in: RoundedRectangle(cornerRadius: 7))
                        .padding(.leading, 8)
                        .padding(.top, deArrowBadgeTopInset)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .clipped()
        }
        .clipped()
        .onAppear {
            // Restore a warm image synchronously on return from playback,
            // before the asynchronous loading task would display a placeholder.
            prepareIdentity(request)
            guard bitmap == nil else { return }
            let cache = TVThumbnailMemory.shared.configuredCache()
            if let selection = request.cachedSelection(previous: resolvedSource, lookup: {
                cachedImage($0, request: request, cache: cache)
            }) {
                present(selection.value, source: selection.source, request: request,
                        confirmed: selection.confirmed)
            }
        }
        .task(id: request) {
            prepareIdentity(request)
            guard !Task.isCancelled else { return }
            if bitmap != nil, resolvedSource?.request == request { return }
            await load(request)
        }
        .onDisappear {
            // Lazy grid cells may survive offscreen in SwiftUI's view graph.
            // Release their bitmap; the bounded shared cache can repopulate it.
            bitmap = nil
            displayedDeArrowArtwork = false
        }
    }

    @MainActor
    private func prepareIdentity(_ request: TVThumbnailRequest) {
        // Preserve the original image until a same-video replacement arrives.
        if displayedVideoIdentity != request.videoIdentity {
            displayedVideoIdentity = request.videoIdentity
            bitmap = nil
            displayedDeArrowArtwork = false
            resolvedSource = nil
        }
    }

    @MainActor
    private func cachedImage(
        _ source: URL, request: TVThumbnailRequest, cache: NSCache<NSString, UIImage>
    ) -> UIImage? {
        let key = TVThumbnailRequestPolicy.cacheKey(url: source, pixels: request.pixels) as NSString
        guard let image = cache.object(forKey: key) else { return nil }
        guard TVThumbnailSources.accepts(image, from: source, quality: request.quality) else {
            cache.removeObject(forKey: key)
            return nil
        }
        return image
    }

    @MainActor
    private func present(
        _ image: UIImage, source: URL, request: TVThumbnailRequest, confirmed: Bool = true
    ) {
        displayedDeArrowArtwork = TVThumbnailSources.isDeArrowArtwork(source, origin: request.origin)
        bitmap = image
        resolvedSource = confirmed ? TVThumbnailResolvedSource(request: request, source: source) : nil
    }

    @MainActor
    private func load(_ thumbnail: TVThumbnailRequest) async {
        let cache = TVThumbnailMemory.shared.configuredCache()
        // Also handle SwiftUI starting the task before onAppear.
        if let previous = resolvedSource, previous.request == thumbnail,
           let cached = cachedImage(previous.source, request: thumbnail, cache: cache) {
            present(cached, source: previous.source, request: thumbnail)
            return
        }

        let candidates = thumbnail.candidates
        guard !candidates.isEmpty else {
            bitmap = nil
            displayedDeArrowArtwork = false
            resolvedSource = nil
            return
        }
        let pixels = thumbnail.pixels
        let origin = thumbnail.origin
        for candidate in candidates {
            guard !Task.isCancelled else { return }
            let firstParty = thumbnail.isFirstParty(candidate)
            let key = TVThumbnailRequestPolicy.cacheKey(url: candidate, pixels: pixels) as NSString
            if let cached = cachedImage(candidate, request: thumbnail, cache: cache) {
                present(cached, source: candidate, request: thumbnail)
                return
            }
            var request = URLRequest(url: candidate)
            request.timeoutInterval = (candidate.path == "/api/proxy" || candidate.path == "/proxy") ? 6 : 20
            request.setValue("image/avif,image/webp,image/png,image/jpeg,*/*",
                             forHTTPHeaderField: "Accept")
            if TVThumbnailRequestPolicy.isPublicServerImage(candidate, origin: origin) {
                request.httpShouldHandleCookies = false
            } else if firstParty,
                      let token = TypeTypeCredentials.shared.token(for: origin) {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            guard let decoded = await TVThumbnailWorkPool.shared.image(
                key: key as String, request: request, origin: origin,
                firstParty: firstParty, pixels: pixels
            ), !Task.isCancelled,
               TVThumbnailSources.accepts(decoded.image, from: candidate,
                                          quality: thumbnail.quality) else { continue }
            if let image = decoded.image.cgImage {
                let size = image.bytesPerRow * image.height
                // Re-read the configured limit after the asynchronous fetch.
                TVThumbnailMemory.shared.configuredCache().setObject(
                    decoded.image, forKey: key, cost: size
                )
            }
            present(decoded.image, source: candidate, request: thumbnail)
            return
        }
    }
}


/// Separate small sprite cache: visiting the chapter browser must not
/// evict the player's current seek-preview pages. The ordinary chapter
/// artwork shares the bounded thumbnail cache and worker pool.
@MainActor
private final class TVChapterSpriteMemory {
    static let shared = TVChapterSpriteMemory()
    let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.countLimit = 3
        cache.totalCostLimit = 32 * 1_048_576
    }
}

/// Created exclusively inside the open chapter browser. Visibility gates
/// network work even when the lazy rail realizes offscreen focus targets.
struct TVChapterArtwork: View {
    let primary: URL?
    let storyboard: TVSeekStoryboard.Frame?
    let seekPage: UIImage?
    let origin: URL
    @State private var visible = false
    @State private var bitmap: UIImage?

    private struct RequestKey: Equatable {
        let visible: Bool
        let primary: URL?
        let storyboard: TVSeekStoryboard.Frame?
    }

    var body: some View {
        ZStack {
            Color.clear
            if let bitmap {
                Image(uiImage: bitmap)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Image(systemName: "film")
                    .font(.system(size: 38))
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
        .clipped()
        .accessibilityHidden(true)
        .onScrollVisibilityChange(threshold: 0.1) { visible = $0 }
        .task(id: RequestKey(visible: visible, primary: primary, storyboard: storyboard)) {
            guard visible else { bitmap = nil; return }
            await load()
        }
        .onDisappear { bitmap = nil }
    }

    @MainActor
    private func fetch(_ url: URL, sprite: Bool) async -> UIImage? {
        let key = (sprite ? url.absoluteString + "#chapter-sprite" :
            TVThumbnailRequestPolicy.cacheKey(url: url, pixels: 512)) as NSString
        let cache = sprite ? TVChapterSpriteMemory.shared.cache :
            TVThumbnailMemory.shared.configuredCache()
        if let image = cache.object(forKey: key) { return image }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.httpShouldHandleCookies = false
        request.setValue("image/jpeg,image/png,image/webp,image/avif", forHTTPHeaderField: "Accept")
        guard let decoded = await TVThumbnailWorkPool.shared.image(
            key: (key as String) + "#chapter-server", request: request, origin: origin,
            firstParty: true, pixels: 512, storyboard: sprite, serverOnly: true
        ), !Task.isCancelled, let cg = decoded.image.cgImage else { return nil }
        cache.setObject(decoded.image, forKey: key, cost: cg.bytesPerRow * cg.height)
        return decoded.image
    }

    @MainActor
    private func load() async {
        bitmap = nil
        if let primary, let image = await fetch(primary, sprite: false),
           !Task.isCancelled {
            bitmap = image
            return
        }
        guard !Task.isCancelled, let storyboard else { return }
        let page: UIImage?
        if let seekPage { page = seekPage }
        else { page = await fetch(storyboard.url, sprite: true) }
        guard !Task.isCancelled, let cg = page?.cgImage,
              storyboard.x + storyboard.width <= cg.width,
              storyboard.y + storyboard.height <= cg.height,
              let cropped = cg.cropping(to: CGRect(x: storyboard.x, y: storyboard.y,
                width: storyboard.width, height: storyboard.height)),
              let context = CGContext(data: nil, width: storyboard.width, height: storyboard.height,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        // Copy the small cell so an offscreen card cannot retain a huge
        // sprite page indirectly through CGImage's shared backing store.
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: storyboard.width,
                                         height: storyboard.height))
        if let image = context.makeImage() { bitmap = UIImage(cgImage: image) }
    }
}

/// A stable UIKit thumbnail surface reserved for the SABR startup poster.
/// Unlike regular video-card thumbnails, its decoded image is never added to
/// the shared cache. Once the fade completes we clear UIImageView.image,
/// cancel any unfinished fetch, and release the entry if already cached.
/// makeUIView is never conditional on playback/seek state.
struct TVTransientStartupImage: UIViewRepresentable {
    let url: URL?
    let origin: URL
    let retainsImage: Bool
    var videoURL: String? = nil

    @MainActor
    final class Coordinator: NSObject {
        var requestKey: String?
        var task: Task<Void, Never>?

        func release(_ view: UIImageView, evictCachedImage: Bool = true) {
            task?.cancel()
            task = nil
            let key = requestKey
            requestKey = nil
            view.image = nil
            if evictCachedImage, let key {
                // Evict only this poster image, not the entire shared
                // thumbnail cache used by rails and recommendations.
                TVThumbnailMemory.shared.configuredCache()
                    .removeObject(forKey: key as NSString)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView()
        view.backgroundColor = .clear
        view.contentMode = .scaleAspectFill
        view.clipsToBounds = true
        return view
    }

    func updateUIView(_ view: UIImageView, context: Context) {
        let coordinator = context.coordinator
        let urls = TVThumbnailSources.urls(
            primary: url, videoURL: videoURL, origin: origin, quality: .hero
        )
        guard retainsImage, !urls.isEmpty else {
            if coordinator.requestKey != nil || view.image != nil {
                coordinator.release(view)
            }
            return
        }
        // Track the whole ordered source list so a changed thumbnail URL
        // invalidates the poster even when both videos share a fallback.
        let requestKey = urls.map(\.absoluteString).joined(separator: "\n") +
            "\n#pixels=\(TVThumbnailDecoder.maximumPixelDimension)"
        guard coordinator.requestKey != requestKey else { return }

        coordinator.release(view, evictCachedImage: false)
        coordinator.requestKey = requestKey
        for source in urls {
            let key = TVThumbnailRequestPolicy.cacheKey(
                url: source, pixels: TVThumbnailDecoder.maximumPixelDimension
            ) as NSString
            if let cached = TVThumbnailMemory.shared.configuredCache()
                .object(forKey: key),
               TVThumbnailSources.accepts(cached, from: source, quality: .hero) {
                view.image = cached
                return
            }
        }

        coordinator.task = Task { @MainActor [weak view, weak coordinator] in
            for source in urls {
                guard !Task.isCancelled,
                      coordinator?.requestKey == requestKey else { return }
                let firstParty = source.host?.lowercased() == origin.host?.lowercased() &&
                    source.scheme == origin.scheme && source.port == origin.port
                guard source.scheme == "https" ||
                      (firstParty && source.scheme == "http") else { continue }

                var request = URLRequest(url: source)
                request.timeoutInterval = (source.path == "/api/proxy" || source.path == "/proxy") ? 6 : 20
                request.setValue("image/avif,image/webp,image/png,image/jpeg,*/*",
                                 forHTTPHeaderField: "Accept")
                if TVThumbnailRequestPolicy.isPublicServerImage(source, origin: origin) {
                    request.httpShouldHandleCookies = false
                } else if firstParty,
                          let token = TypeTypeCredentials.shared.token(for: origin) {
                    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                }
                let key = TVThumbnailRequestPolicy.cacheKey(
                    url: source, pixels: TVThumbnailDecoder.maximumPixelDimension
                )
                guard let decoded = await TVThumbnailWorkPool.shared.image(
                    key: key, request: request, origin: origin, firstParty: firstParty,
                    pixels: TVThumbnailDecoder.maximumPixelDimension
                ), !Task.isCancelled,
                      coordinator?.requestKey == requestKey,
                      TVThumbnailSources.accepts(decoded.image, from: source,
                                                 quality: .hero) else { continue }
                // Startup images remain transient; no shared-cache insertion.
                view?.image = decoded.image
                return
            }
        }
    }

    static func dismantleUIView(_ view: UIImageView, coordinator: Coordinator) {
        coordinator.release(view, evictCachedImage: false)
    }
}
