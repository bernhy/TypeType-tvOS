# Experimental SABR startup A/B — 2026-11-30

Branch: `feature/sabr-startup-compare-20261130`. The baseline remains unchanged when the new device-local switch is **off** (default); `main` is not modified.

## Purpose and trigger

The existing startup waits for account settings, outstanding progress writes and resume position **before** requesting the YouTube SABR bootstrap. This experiment overlaps the exact same bootstrap GET with those necessary account/privacy/resume operations. It does **not** change codec selection, video/audio renderers, format fallbacks, session/window/segment methods, buffer policies, seeking or recovery.

- **Off**: existing serialized account/resume → SABR bootstrap → session → compressed A/V rendering.
- **On, tile Play/Pause**: start exactly one one-shot `GET /api/streams/youtube/sabr/bootstrap?url=...` as the confirmed direct-play navigation is initiated; consume that request from the player once the existing account/resume steps finish.
- **On, detail Play/Pause**: trigger at the confirmed Play/Pause action. Merely navigating to the detail screen never triggers bootstrap.
- **On, native detail Play button (Button)**: both remote OK on Play and remote Play/Pause call the same guarded `startPlayback()` action, which starts the one-shot bootstrap before the existing `navigationDestination` opens the player. The native SwiftUI Button retains the existing focus binding. Opening details or merely changing focus does not prepare playback.
- **Off/on during seek, quality switch, audio switch and SABR recovery**: still use the established pipeline; the experiment applies only to an initial VOD playback request with no explicit position or recycled session.
- **Live/HLS and non-YouTube videos**: unchanged; no experimental bootstrap.
- Only one pending direct-play preparation exists at once. Requests are keyed by exact video URL, server origin and current in-memory credential; pending results are consumed once, canceled on abandoned navigation or another video request, and rejected if older than 30 s. No timers or tile-attached network tasks.

The SABR bootstrap already supplies initial formats, audio/subtitle information, SponsorBlock and end-screen metadata where available. No full `/streams/youtube/sabr` request or separate metadata synchronization is required for the native player; the existing nonblocking SponsorBlock fallback remains asynchronous. **We intentionally do not invent a second heavyweight metadata request** just to mimic the web React player's incremental UI.

## How to compare

1. Build the same **Debug** revision for the same Apple TV and use the same Kotlin TypeType instance and identical YouTube VOD, selected quality and audio.
2. In **Einstellungen → Gerät**, leave **Early SABR bootstrap** off. Start the video via remote Play/Pause on a tile and once via the detail page. Record at least five clean starts per path. Exclude explicit resume, any server errors, retries or token renewal when comparing best-case performance.
3. Filter Xcode console for `TypeType SABR STARTUP`. A single `clock-started` summary is emitted for each successful start in **Debug builds**, even with `typetype.sabrVerboseDiagnostics` off (no high-rate renderer/display polling). It reports `earlyBootstrap=0`, `settingsMs`, `historyReadyMs`, `positionReadyMs`, `bootstrapWaitMs`, `bootstrapNetworkMs`, `bootstrapMs`, `sessionMs`, `audioQueuedMs`, `videoQueuedMs` and `clockMs`. All milestones except network duration are relative to player controller start. `-1` means not reached.
4. Enable the device-local switch and run the same trials. Expect `earlyBootstrap=1`; `earlyLeadMs` records the time between tile Play and controller start for direct-play, and can also be positive for either confirmed detail-page start. `bootstrapNetworkMs` includes early time, while `bootstrapWaitMs` measures only the time the player still waits for the already running request. A negative/zero or noisy improvement is possible; do **not** assume any speedup until tested.
5. Compare **median `clockMs` and observed first visible frame**, not just `bootstrapWaitMs`. The existing Debug-only `typetype.sabrVerboseDiagnostics` option enables the `displayReadyMs` readiness probe if explicitly required; it is a sampled `AVSampleBufferDisplayLayer.isReadyForDisplay` indicator, **not** an exact first-frame timestamp. No display poll runs in ordinary Release builds.
6. Repeat with a completed video, a partly watched video, an account signed in, a guest account, server restart, quick Back, opening another video and a deliberate network failure. Check no unexpected sign-out, no extra bootstrap on focus, no duplicate bootstrap requests after a successful early response, no cache or session leaks, and full recovery fallback.

## Performance and privacy constraints

A successful early bootstrap replaces **one** baseline request; it does not send a second request or open a SABR playback session until the start position and user privacy/history settings are known. It can nevertheless trigger upstream YouTube work earlier, so it is limited to *confirmed playback*, not selection focus or opening details. Cancellation propagates from the player to an in-flight URLSession task. The main thread never synchronously waits for a result. No video URLs, JWTs, session IDs or YouTube tokens are included in startup metric logs.

## CI

The project CI is configured to run on `main`/specific branches and PRs, not on this new feature branch. An automatic build is therefore **not proof of success here**. The existing Xcode 26.2 CI has an unrelated SwiftUI `SabrPlayerView` type-checking limitation, while the user's Xcode 26.6 device build was reported successful. Test this branch in Xcode 26.6 before considering any merge. CI/Xcode alignment is a separate follow-up.
