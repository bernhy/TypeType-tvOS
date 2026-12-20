# TypeType tvOS — implementation and server compatibility

## TypeType v1.24.1

The 2026-12-20 source review compared 98 tvOS HTTP method and path combinations with the [Go server at v1.24.1](https://github.com/TypeType-Video/TypeType-Server/tree/e987b435a7c3703354637ecffab94e41c17b4246/internal/api). All matched registered routes. This checks route availability. Response data, server configuration and actual playback still need integration testing.

- The [Go changes since the previous review](https://github.com/TypeType-Video/TypeType-Server/compare/4b142313c7e01f55851195892c712c3e18edef75...e987b435a7c3703354637ecffab94e41c17b4246) change the scope of `DELETE /history/{id}`. The app reads and records history and uses `PUT /progress?url=…` for watched state. It does not issue this delete request.
- Search, continuation tokens and embedded URLs escape literal plus signs and semicolons for Go query parsing. Repeated filters keep their original order.
- On an ongoing YouTube stream, the app requests `liveSabr=true` on the SABR bootstrap. Without a usable live selection, it tries `/streams/youtube/live` for HLS. Verify both the actual server response and playback on Apple TV before claiming live support.

Earlier checkpoints below refer to their respective revisions.

## TypeType v1.24.0

Sources: [release](https://github.com/TypeType-Video/TypeType/releases/tag/v1.24.0),
[Go release merge](https://github.com/TypeType-Video/TypeType-Server/commit/4b142313c7e01f55851195892c712c3e18edef75),
[web release merge](https://github.com/TypeType-Video/TypeType-Frontend/commit/2488f7791c06f9150b5dd82ebba4a31af82b06c7).
The parent release tag's gitlinks still point at the previous component revisions; check the deployed Go binary/API, not merely the parent tag.

| v1.24 change | Native implementation / boundary |
| --- | --- |
| SABR long pause and server recovery | Server-side benefit; existing local pause/seek and 600 s forward / 120 s back targets are unchanged. Long pause on hardware remains unverified. |
| Quality-aware SABR early warmup | Send cached account quality clamped to device limit; exact known whole-second start including zero. No extra startup request or wait; actual codec/audio/itag choice remains native. Reuse depends on a matching server warmup. |
| Restored YouTube end screens | Feed the existing native end-screen overlay from the asynchronous cached full metadata response; keep hideEndScreens and the existing focus handling. |
| Subscriptions generation and progress | Decode HTTP 202 build progress; bounded retry up to 180 s. At most one one-item generation check per 90 s while the feed is mounted. New generation or expired cursor offers manual refresh, never replaces the scrolling grid automatically. |
| AI-labelled videos | Account setting hideAiLabeledVideos available only when /instance advertises aiLabels.enabled. Server filters known labels; no new per-tile requests, client classification or direct third-party access. |
| Estimated dislikes | Display nonnegative likeCount/dislikeCount in their respective detail buttons and compactly next to the SABR OSD thumbs. YouTube dislikes are explicitly estimated (≈). Unknown/negative counts hidden. No direct RYD requests or new metadata requests; counts are distinct from the user’s own reaction. |
| Library order and visibility | GET/PUT /settings/layouts/library, once per mounted library, concurrent with playlist fetch; edit via the gear in the Library rail using native up/down and eye controls. The web sidebar uses a separate `sidebar` layout; the web v1.24 client does not edit `library`. Preserve unsupported IDs and keep one accessible built-in section. |
| Paste link | Confirmed search can route native YouTube video/channel/playlist, supported Bilibili/Nico links and selected same-instance TypeType routes. No arbitrary host fetches; Twitch, short redirect links and web-only navigation/timestamps are not implemented. |
| Playlist duplicates | Read only selected playlist before mutation to detect a stale local index; server insert itself is not idempotent and concurrent cross-client writes still race. |
| Send to TV and queue | Opt-in device setting; foreground authenticated account SSE open/queue/queue_next and explicit play/pause/seek. Open accepts private TypeType and supported public playlist URLs, preserving order and the selected start video across all pages. The temporary single-video queue allows 200 items; opening a playlist preserves its whole list (malformed pagination fails rather than truncating, safety limits 200 pages/10,000 items). Active local playback/picker is not interrupted by new open commands. Remote transport targets the current player, not a pending queue; absolute VOD seek uses the existing fast SABR path and is not offered for live playback. State is independent of history/presence, with no new polling. The web sender UI is upstream work and remains absent in v1.24. No navigation keys, background wake or persistent queue. |
| New metadata repairs, login-required unavailable mapping, subscription recovery and memory efficiency | Go server changes benefit native API consumers without a parallel client repair worker or extra polling. Existing unavailable/error handling retained. |
| Web cinema/sidebar settings, admin reports and installer | Web/admin/deployment concerns; native tvOS navigation and OSD deliberately unchanged. |

See [TEST_1_24.md](TEST_1_24.md) for the actual Apple TV regression checklist. New wire-contract and policy tests require macOS/tvOS CI; localization resource validation runs independently.

## Status vocabulary

- **Implemented** — feature is present in `main`; it may still require device/live-server coverage.
- **Device-confirmed** — the developer has reported the behavior working on physical Apple TV; this is not multi-device certification.
- **Partial / conditional** — depends on metadata, account access, a particular provider/codec or needs additional work.
- **Not shipped** — missing from `main` or exists only on an experimental branch.
- Server capability and tvOS support are **different**: a field/endpoint existing in TypeType Server does not mean the Apple TV UI exposes or honors it.

## Server / client architecture

| Layer | Current TypeType Go server | tvOS `main` | Status / boundary |
| --- | --- | --- | --- |
| Discovery | `/api/instance`, `/api/recommendations/home`, `/api/search`, `/api/search/filters` | `TypeTypeAPI`, Home, Search | Implemented; search continuation tokens kept opaque |
| YouTube VOD metadata | `/api/streams/youtube/sabr/bootstrap` and stream/metadata routes | `SabrService` in `SabrAPI.swift` | Implemented; actual SABR playback is separate from the web player |
| SABR playback | `POST /api/sabr/playback/{videoId}`; seek, combined `/window`, targeted `/prefetch` and DELETE | Native URLSession transport, bounded cache, in-memory fMP4 demux and CoreMedia renderers | Device-confirmed H.264/AAC playback/fast seek; other codecs/conditions need wider QA |
| Other media | Stream routes, HLS sources and provider-specific proxy/manifest routes | `TVHLSPlayback` using `AVPlayerViewController` | Implemented when a compatible HLS URL is available; no tvOS-specific server transcoder or HLS bridge |
| Accounts | `/api/auth/*`, `/api/auth/me`, `/api/settings` | Password login, guest where allowed, device pairing where supported, refresh and per-origin Keychain | Implemented; device-code flow depends on the deployment |
| History / progress | `/api/history`, saved positions, watched-state routes, playback-presence routes | Library history, Continue Watching, session start/progress/stop, immediate local badge refresh | Implemented; server account history remains authoritative |
| Library writes | Favorites, Watch Later, playlists, subscribed channels, block lists | Add/remove/toggle, create/rename/delete playlists, video/channel blocks and keyword blocking | Implemented; account/permission dependent |
| Additional server systems | Profiles, recommendation feedback, notifications, recommender, portability/import, live chat, DeArrow, user-data routes | Not full parity with web/Android | **Server exists ≠ native client implemented**; see gaps below |

The tvOS client uses public tvOS 26 SwiftUI, AVFoundation/CoreMedia/VideoToolbox and URLSession APIs; minimum target is Apple TV 4K (2017). `AVSampleBufferVideoRenderer` does **not** reveal the actual hardware/software decoder chosen for each frame. The `allowSoftwareDecode` preference permits an otherwise-filtered representation; it does not bundle a custom decoder.

## Current Go-only API contract (2026-12-18)

- The client does not detect or accommodate Kotlin/older server versions. Instance/API-version validation, session errors, network retry and disabled-feature errors remain.
- The combined SABR `POST /api/sabr/playback/{sessionId}/window` sets position, registers demand and returns ready/pending segments. It replaces three sequential requests on a ready window. Polling still obeys server retry hints; targeted fragment prefetch and genuine session recovery remain. The ignored `refreshUpstream` parameter is gone.
- Confirmed playback starts the Go bootstrap concurrently with account settings and eligible saved-position reads; only resume waits for older progress writes. VOD track changes and cold user seeks reuse the current playback's bootstrap, while Retry and live playback fetch fresh metadata. Independent audio/video initialization GETs overlap and unchanged tracks are not fetched. Server early-session reuse requires matching account, formats and exact transport start; the web defaults may differ from tvOS hardware, audio preferences and keyframe preroll. No additional hover/focus or prewarm request is sent. Startup timings remain unmeasured on device.
- The first VOD window requests four seconds of presentation media plus up to five seconds of decoder preroll (bounded by the normal buffer goal). Subsequent windows use a bounded per-request goal of at most 20 seconds, independent of the larger local lookahead. The smaller first batch can reduce initial demux latency at the cost of a possible additional window request during initial filling. Live and prewarmed splice producers retain their original goal. Play/Pause remains a local renderer intent, including startup; it does not send an unsupported zero playback rate to Go.
- Local VOD buffering no longer uses the obsolete Kotlin 24 MiB server limit. The configured 30–600 second target is bounded by the Apple TV disk budget and advertised combined bitrate; actual retained forward bytes provide a second limit for VBR/unknown bitrates. The metadata-only mailbox scales with the configured duration; disk pressure evicts played media first, prioritizing eviction of fragments outside the configured 30–600 second VOD rewind horizon before those inside it. Unread forward media and initialization retain their existing priority; older past fragments may survive if space permits. The preference is passed as `backBufferMs`, but Go 1.24 keeps its own short server-side window, independently of the local cache. Live buffer targets remain 12 seconds forward / 15 seconds back. The local target is not a guaranteed outage duration: actual contiguous A/V coverage, network throughput, fragment size, available disk, decoder state and server recovery still matter.
- Coalesced media downloads complete their disk write before any waiter returns; initialization resources use the same validated cache and are staged for new session windows. Established SABR accounts and queued metadata reads are account-bound, including same-subject token renewal. No extra per-card requests are introduced; disk persistence remains best-effort and actual outage coverage must be measured.
- Favorites and Watch Later use direct idempotent Go add operations and exact stored URLs for removal, resolved from the account-scoped membership snapshots; no list read before every write. Favorites use URL-only decoding, and successful membership responses are retained if the other reaction query fails. History progress batches use up to 200 IDs (Go limit).
- Account deletion reads only account/profile and household profiles; explicit confirmation remains. Settings writes use the returned persisted settings rather than fetching them again. Group membership uses the same JSON body for PUT and DELETE.
- SponsorBlock metadata is requested through TypeType, not directly from the third-party service. Packet transfer, TLS protection, permission checks, provider errors, and thumbnail fallbacks are not legacy-server compatibility.


## TypeType 1.20.0 — subscriptions feed (2026-11-26)

- The tvOS subscription feed has a **single native control row**: a watched/unwatched toggle, newest/oldest server-cursor sort, local **All / Today / This week / This month** date filter, and Refresh on the right. No redundant watched toggle was added to Settings.
- The watched toggle saves **`hideWatchedSubscriptionVideos`** through the existing account-scoped `PUT /api/settings` and accepts success only when the returned account settings confirm the value. A rejected value shows a red error and does not alter the visible filter.
- The date filter does not add an API query; it filters existing video timestamps in the device's calendar/time zone. `order=newest|oldest` is sent consistently on *every* `/subscriptions/feed` cursor request.
- Watched filtering uses the existing server account threshold and batched `/progress/batch` results. New rows are published only after progress settles, without briefly showing watched videos. Returning from playback or marking a video watched updates the affected list entries from existing local progress, with no extra per-card network work.
- Following server issue #443, auto paging stops after **three consecutive pages with no new visible videos**, including when a completely filtered first page has no tile to trigger loading. Manual **Load more** remains available. The initial Siri Remote focus stays on the first video; Up accesses the header controls and Down returns to the same card.
- The Web frontend also exposes this preference in Settings, but tvOS intentionally keeps it only on the feed. The current Go server is required. Performance and Siri Remote behavior require a device-level check.

## Implemented tvOS features

| Area | User-visible behavior / source | State and important caveat |
| --- | --- | --- |
| Home | Recommendations; **Ansehen fortsetzen** as a single horizontal shelf; paged history/recommendations (bounded lookahead across empty, duplicate or filtered pages; native focus-tail fallback; manual continuation and memory feedback); resume focus/scroll restoration | Implemented. Only started, incomplete VOD with known duration; full History remains separate. Server setting may hide either shelf |
| Navigation | Collapsible global sidebar, synchronised resize animation; native focus sections/entry and return-to-card focus | Implemented, device feedback positive. No timer-driven corrective move in the main sidebar; some specialised SponsorBlock controls still have a bounded focus correction |
| Cards and menus | Seen/unseen and watch-progress, Shorts, live and members-only indicators; playlist/Watch Later/favorite badges; per-video context actions | Implemented. Focus-only motion avoids broad data re-fetches; mutation journal updates only affected rows |
| Search | Server filters and sort/group controls, suggestions/corrections, channels/public playlists, pagination, server-backed recent terms and clear-history | Implemented; provider results may not contain every content type |
| Channels / subscriptions | Subscribe/unsubscribe, Videos/Shorts tabs, VOD sort, channel banners/avatars; playlist, Community, podcast and course subpages | Implemented with provider-conditional data; Community is read-only |
| Library | Watch Later, favorites, watched/history, own playlists; history pagination; playlist play-all and skip of permanently unavailable items | Implemented. No full general-purpose persistent queue/repeat/shuffle controller |
| Video details | Playback, creator/channel links, related videos, description with full-text popup, comments/replies/images/voice playback | Implemented; comments are read-only, requested only when comments pane is opened |
| Player | SABR VOD H.264/AAC on Apple renderers; Play/Pause and Siri Remote seek; independently chosen codec/resolution, audio tracks, experimental subtitles; manual failure fallback | Core H.264/AAC and fast seek device-confirmed. VP9/AV1/HEVC, 4K60, HDR, subtitles and multi-device stability not certified |
| Seek and recovery | Up-to-5-second compressed keyframe preroll, fast correct-frame seek; session re-creation, bounded transport retries, optional early prewarm and cache handoff | Implemented, but seamless outage handoff is **not guaranteed**. No server-specific HLS patch |
| Buffering | Configurable forward/back buffer and disk limit; bounded two-stage producer/decoder pipeline and cache-aware reporting | Implemented. Default local VOD target 600 s forward / 120 s back / 1024 MiB disk; actual contiguous coverage is not guaranteed |
| Overlays | Startup poster fades only after display-ready and running clock; image reference released after fade; SponsorBlock notices/manual and automatic actions; creator end-screen cards | Implemented. End screens support supported YouTube video/channel/playlist links, not arbitrary websites |
| Language / security | German default; English/French/Spanish localization; HTTPS and explicit private-host HTTP; per-origin certificate fingerprint trust; Keychain credentials | Implemented; security and UI checks remain required across devices |
| Diagnostics | Hardware codec probe, native transport/renderer diagnostics, safe HTTP error classification, bitrates in audio-track picker | Implemented; Go SABR audio bitrate is supplied in kbit/s; invalid values are hidden |

### Watched threshold: current Go server

The Go server settings contract exposes `watchedThresholdPercent` through `GET/PUT /api/settings`. The tvOS Content picker supports `0` and `50…100`. `0` means **last minute for VOD longer than 60 seconds**, or **90% for videos up to 60 seconds**. An explicit percentage follows that percentage. When settings are not loaded, the client uses the Go default `0`. The shared client policy drives card badges, Continue Watching eligibility, resume from zero on completed VOD, and watched actions; Shorts restart from zero and live streams are excluded from VOD watched/progress badges. Writes serialize and verify the persisted value in the PUT response; no follow-up GET is needed.

The **main TypeType monorepo tag alone is not sufficient to identify submodule source revisions**. In the audited v1.19.1 tag, submodule gitlinks may point to older source while each component (Server/Frontend/Token/Downloader) has its own `v1.19.1` release tag. Operators building a unified self-hosted stack should verify the **component checkout/installed binary**, not just the parent tag or a stamped version label. This is deployment guidance; the tvOS client does not manage the server's build/update script.

### Server-backed account settings actually applied by tvOS

- The nine Content visibility/history switches: `hideHomeRecommendations`, `hideContinueWatching`, `hideRelatedVideos`, `hideEndScreens`, `hideSubscriptionLiveStreams`, `hideMembersOnlyContent`, `hideShorts`, `hideComments`, `disableWatchHistory`.
- `watchedThresholdPercent` as above. `subtitlesEnabled`, subtitle/audio language and `preferOriginalLanguage` are read where the player applies them; do not assume every server playback setting is exposed in tvOS.
- SponsorBlock global mode, per-category actions, minimum duration, current-segment and chapter visibility, full-video behavior, music filtering, mute/skip flags. The app reads/writes these through server settings; actual skip policy is local to the player.
- **Apple-TV-local settings:** the Apple TV category now contains the Video Quality card below playback diagnostics (no separate Playback category); software-allowed flag, max resolution, directional skip (5/10/15/20 s), notice timeout, forward/back buffer, disk cache size, navigation animations, thumbnail memory, UI language and hardware diagnostics.
- Server settings such as web `playerEngine`, `miniPlayerEnabled`, ambient-light, default landing page and web-grid geometry are **not evidence of matching native tvOS controls**. The tvOS client has its own native player and layout. DeArrow title, artwork and trust settings are integrated natively as of 2026-11-25; web-only settings remain independent.

## Performance and stability decisions

- Native SwiftUI focus/defaultFocus with screen-local focus restoration, avoiding network requests triggered by every focus move; `TVVideoCardStatusCenter` and `TVVideoMutationCenter` make targeted status updates instead of invalidating whole grids.
- `TVStreamMetadataCache` coalesces/bounds metadata fetches; Home resume metadata is deferred/batched and merges without overwriting account progress. Paginated feeds/history load on approach rather than eagerly fetching everything.
- Home and subscription context menus offer hiding for signed-in accounts without waiting for favorites/dislikes, Watch Later or stream metadata. On the Go server the hide write is independent (`PUT /api/hidden-videos`). Watch Later membership uses one account-scoped URL-only decode of the existing list response with a short request timeout and explicit retry on failure; no per-card requests. Home reuses recommendation metadata before the progress batch finishes.
- SABR network producer and renderer consumer are separated by a bounded ordered mailbox. Disk cache has a configured cap; reported coverage uses contiguous **both-track** availability. Parallel segment work is bounded. Early recovery cannot promise a gapless handoff.
- No extra network or media work is introduced by the v1.19.1 audio-bitrate display fix (`main` `e4d44d46`).

## Explicitly not shipped / open work

- **SABR playback HUD:** Apple TV settings include a Siri Remote press/swipe guide, local auto-hide duration (3–30 seconds, default 5), and a local diagnostic-text toggle (default on). The timeline highlights actual overlapping cached audio/video ranges before and after the playhead, preserving gaps and tinting SponsorBlock category colors instead of replacing them. Coverage reuses existing cache snapshots; no additional network request or polling timer. Live timeline and native system player behavior remain unchanged. The hamburger, reactions, direct chapter/video/audio/subtitle selectors and playlist actions occupy the existing bottom inset below the unchanged timeline position; the menu remains available to guests; the menu lists chapters, content actions and the three track selectors before scrollable local settings (OSD duration, skip, notification duration, diagnostics). Player notification duration uses the same device preference in Settings → Apple TV and the menu (default 10 seconds, 10–60 seconds in the standard choices; independent of SponsorBlock). Track selectors share bounded, scrollable glass popups, anchored to their own icon or reached as a submenu of the hamburger. The former full options window is removed. Press Up opens the same chapter rail as the chapter icon and hamburger entry. Without playable chapters both entries remain visible but disabled, and pressing Up does nothing. Down and timeline seek remain unchanged for VOD. Opening the menus does not initiate a new media request. Local OSD/skip/notice/debug settings update without restarting playback. Signed-in users can change Watch Later and playlists via shared membership helpers. Full description and playlist overlays keep playback mounted; the channel route stops and replaces the player/queue in the existing navigation destination. The codec/format summary is also subject to the debug switch.
- **Creator chapters (SABR VOD):** existing stream metadata supplies `streamSegments` (title, whole-second start, optional dedicated `previewUrl`); invalid/duplicate starts are discarded. The normal HUD shows neutral chapter ticks above the SponsorBlock/buffer bar and the current chapter in the status row; the seek preview adds the target chapter title. When chapters exist, the first hamburger entry opens a native horizontal chapter rail with focus on the playing chapter, no automatic seek/pause on navigation, and explicit confirmation through the existing absolute SABR seek. Chapter images are requested only for visible cards, via the TypeType proxy with storyboard-cell fallback, bounded shared thumbnail work and a separate small sprite cache. Live streams and videos without chapters show disabled chapter controls with no chapter timeline or rail; no extra metadata request or changes to playback buffering. Device layout/focus and live behavior require hardware QA.
- **Liquid Glass player OSD Concept B** remains [draft PR #18](https://github.com/bernhy/TypeType-tvOS/pull/18), not merged into `main`. Existing Glass popups/settings are **not** that player OSD overhaul.
- **Native Top Shelf Continue Watching** was merged into `main` via [PR #33](https://github.com/bernhy/TypeType-tvOS/pull/33) on 25 November 2026. `UserDefaults(suiteName:)` shares account-scoped snapshots with the extension; no shared JPEG folder is used.
- No full live-SABR renderer, interactive live-chat overlay, persistent queue/shuffle/repeat parity, general-purpose webview for website end-screen cards, ambient-light/web-player setting parity, or all server account/profile/import tools. **DeArrow integration:** `/api/dearrow` with synced settings, lists/details/Top Shelf artwork and title replacement, original/proxy/YouTube fallback and bundled branding are included in `main` as of 2026-11-25; SABR player-OSD DeArrow titles are integrated (HLS system OSD unchanged) (see [DEARROW_TVOS.md](DEARROW_TVOS.md)).
- Additional real-device QA: first-generation/other Apple TV models, 4K/HDR/frame rate, VP9/AV1/HEVC, audio/subtitle variants, long sessions, remote touch gestures, server restarts/attestation and memory/thermal measurements.

## Verification checkpoint (2026-11-24)

At client `e4d44d462620`, [CI run #45062229700](https://github.com/bernhy/TypeType-tvOS/actions/runs/45062229700) passed localization validation, unsigned simulator build, unsigned Apple TV Debug **and** Release builds and **350 native unit/contract tests** (6 skipped, 0 failures). **56 of 57 tvOS UI tests passed**. The single UI failure involved focus-entry expectations when returning to Settings from the global rail (`testContentSettingsLeftFromSubnavigationRevealsMainSettings`). A paired experimental branch reproduced the same one-test failure; this did not demonstrate a SABR/codec regression. A documentation/test follow-up must be checked against its own CI before being called fully green.

Hardware feedback after the v1.19.1 server update confirmed persistence of `watchedThresholdPercent` and resumed video playback after service restart. This is an observation from one deployment, not an automated server/client end-to-end certification.

## Relevant upstream and client code

- Server: [SettingsItem](https://github.com/TypeType-Video/TypeType-Server/blob/v1.19.1/server-core/src/main/kotlin/dev/typetype/server/models/SettingsItem.kt), [SettingsRoutes](https://github.com/TypeType-Video/TypeType-Server/blob/v1.19.1/server-http/src/main/kotlin/dev/typetype/server/routes/SettingsRoutes.kt), [SabrPlaybackHandler](https://github.com/TypeType-Video/TypeType-Server/blob/v1.19.1/server-http/src/main/kotlin/dev/typetype/server/routes/SabrPlaybackHandler.kt).
- tvOS: `TypeTypeTV/TypeTypeAPI.swift`, `SabrAPI.swift`, `SabrPlayer.swift`, `SabrDirect/`, `TVHLSPlayback.swift`, `PreferencesView.swift`, `TVServerSettings.swift`, `TVPlaybackProgress.swift`, `BrowseView.swift`.


## TypeType 1.22.0 compatibility (2026-12-08)

- SponsorBlock wire timestamps are milliseconds, converted once on decoding. When bootstrap does not include segments, the client calls the authenticated Go `/api/sponsorblock/segments` endpoint; the current server returns skip and POI actions, not the additional actions formerly requested directly from SponsorBlock. The long-video regression has a dedicated unit test.
- Optional `hideSubscriptionUpcomingStreams` separates upcoming streams/premieres from running lives in the existing global list policy. Old servers omitting the field retain the previous filter and do not display the new switch. Upcoming rows have their own badge; existing live transport routing remains intact.
- Guest JWT subjects suppress history, progress and search-history calls without extra identity requests. Signed-in account behavior is retained. Top Shelf remains account-only.
- Typed YouTube restrictions retain the reason, a canonical matching YouTube watch QR, and an optional TypeType account connection QR to `/youtube-session` only when explicitly available. QR codes are local and contain no token. A failed resume offers an explicit start at zero; bounded retries remain in place.
- Reselecting the active automatic/manual quality, audio representation/language or working subtitle (including Off) is idempotent: no restart, handover, cache reset or caption fetch. A real choice change, failed-caption retry or caption restoration after playback restart keeps its existing behavior.
- Video/audio option rows display the optional positive `contentLength` for the individual representation; missing values are omitted. No bandwidth estimator, speed test, auto-quality or codec-selection change was introduced.
- Account deletion is a separate, explicit Settings action. Discovery requires 1.22+, a read-only 405 response at `/account`, and valid account/profile responses; this is a compatibility heuristic, not a standardized capability advertisement. No destructive probe, automatic DELETE retry, or deletion of other household accounts. Password or managed-account email and a second destructive confirmation are required. Only HTTP 204 is success; profile IDs from the server constrain local cleanup.
- The current Go contracts are verified from source; actual Apple TV behavior still requires device verification. Server code is unchanged.
- Code commits: `2fa2d7b`, `0e7269a`, `28607e9`, `4510b75`, `d9eef96`. CI and device tests are not assumed successful until observed.
