# Experimental live SABR (TypeType 1.23.0)

The experimental live SABR path is included in main following successful Apple TV regression tests of ordinary SABR playback, HLS startup timeout, and error-dialog navigation. Actual live SABR decoding, DVR, and successful HLS playback remain unvalidated; the web-player/server issue currently blocks live testing. The Go server only advertises live SABR formats through liveSabr=true if it has a selectable video representation above 1080p (internal/api/live_sabr.go). Such a broadcast may also expose a hardware-compatible lower resolution. Ordinary <=1080p-only broadcasts must keep HLS.

- Probe only on confirmed live playback, hand bootstrap to existing player, retain HLS if no native candidate.
- Set isLive in session requests, respect the actual server startTimeMs and decode live window coordinates. Use those coordinates for bounded seeks; no live history or SponsorBlock lookup, no VOD end-screen query.
- Existing native renderer, codecs, recovery and buffer policies remain; no software-decoding requirement or bandwidth auto-quality added.
- This is a first device-test implementation. Validate live edge, timestamp alignment, uninterrupted A/V, moving DVR range, seek, pause/resume, outage and end-of-live on actual hardware. Do not remove HLS until both <=1080p-only broadcasts and fallback are supported by upstream.
- The initial HLS API-prefix correction is retained. Signed child manifests can still need appropriate root-route handling in a reverse proxy; no server changes have been made.

Test with a currently running YouTube broadcast advertised in 1440p/2160p while keeping the existing hardware codec limit. Start playback, keep it running 3-5 minutes, test skip back, pause/resume, skip forward, and record TypeType LIVE probe / LIVE SABR start and SABR errors. Compare a 1080p-only live in HLS. Never share signed media URLs or tokens.

## Current validation blocker

The 1080p live `JvNotPTImGY` played on YouTube but not in the TypeType browser or tvOS app. The user observed HTTP 200 with `text/html` for an HLS request. In Go 1.23.0, `hlsPath` emits `/streams/hls-manifest?token=...` and `rewriteHLS` uses that root-relative path for signed child playlists; the first manifest is requested below `/api`. A proxy/frontend fallback can therefore return HTML instead of a playlist. Verify the failing request's path, redirects, content type and `#EXTM3U` body before attributing it to a decoder. Fix the server/reverse-proxy path rather than rewrite signed tokens or add a tvOS-only playlist proxy. No server changes made.

HLS now keeps the startup poster non-interactive, shows a loading indicator, detects clock advancement on the actual current AVPlayerItem (including after a refreshed URL), and fails visibly after 25 seconds without playback once an item is installed. Retry obtains a fresh manifest; initial live HLS skips VOD settings/resume/history/SponsorBlock work. Runtime live tests are deferred until web playback is functional; no verified >1080p live sample is available.
