# Experimental live SABR (TypeType 1.23.0)

This branch is not production-ready. It is isolated from main. The Go server only advertises live SABR formats through liveSabr=true if it has a selectable video representation above 1080p (internal/api/live_sabr.go). Such a broadcast may also expose a hardware-compatible lower resolution. Ordinary <=1080p-only broadcasts must keep HLS.

- Probe only on confirmed live playback, hand bootstrap to existing player, retain HLS if no native candidate.
- Set isLive in session requests, respect the actual server startTimeMs and decode live window coordinates. Use those coordinates for bounded seeks; no live history or SponsorBlock lookup, no VOD end-screen query.
- Existing native renderer, codecs, recovery and buffer policies remain; no software-decoding requirement or bandwidth auto-quality added.
- This is a first device-test implementation. Validate live edge, timestamp alignment, uninterrupted A/V, moving DVR range, seek, pause/resume, outage and end-of-live on actual hardware. Do not remove HLS until both <=1080p-only broadcasts and fallback are supported by upstream.
- Main's HLS API-prefix correction applies here too. Signed child manifests can still need appropriate root-route handling in a reverse proxy; no server changes have been made.

Test with a currently running YouTube broadcast advertised in 1440p/2160p while keeping the existing hardware codec limit. Start playback, keep it running 3-5 minutes, test skip back, pause/resume, skip forward, and record TypeType LIVE probe / LIVE SABR start and SABR errors. Compare a 1080p-only live in HLS. Never share signed media URLs or tokens.
