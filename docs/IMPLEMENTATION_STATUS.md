# TypeType tvOS – implementation status

> Maintain this list with feature changes. Every item has two checkboxes:
> **Code** is checked when implementation is committed; **Verified** is checked
> only after the corresponding build and automated contract/UI tests succeed.
> Record implementing commit SHAs, and update status in a follow-up documentation
> commit once CI verifies the code (a commit cannot reference its own SHA).
> Partial implementations stay open, with progress noted separately.

## v1.25.0 development — 2026-12-24

- App and Top Shelf version 1.25.0; no release or tag created. Compatibility review covers Go v1.25.0-rc.6 at `3e4dfdba74c2ad02e4708ca73a17ea970ee2f849`. See [the full 40-commit decision log](CAPABILITIES.md#typetype-v1250-rc6--development-checkpoint-2026-12-24). At the final release compare from that exact SHA, not from v1.24.1. The advisory server feature level remains v1.24.1; the reviewed rc.6 optimizations have no required newer server endpoint or response contract.
- Native history search, count-aware pagination for both History and Continue Watching, AVC availability early-warmup hint and bounded SABR HTTP 499 recovery implemented. Existing startup, navigation, provider and history mutation policies remain authoritative.
- German, English, French and Spanish resource coverage checked. Wire/paging/recovery tests added; tvOS build, simulator and physical hardware verification remain required. Live streams are still not certified.

## v1.24.2 development — 2026-12-21

- The app and Top Shelf extension share version 1.24.2. The server compatibility checkpoint remains Go v1.24.1.
- Focused tiles use UIKit layer ordering to stay above adjacent cards (ccbcb78).
- The chapter browser highlights the focused interval above the timeline, keeps the selection stable during fast navigation, and lifts the entire card with rounded outer corners (b3e0969, 5e2b909, e2f65e5, 6a2b1fe).

## v1.24.1 release checkpoint — 2026-12-20

- Server target: official TypeType Go v1.24.1; see [route audit and capabilities](CAPABILITIES.md#typetype-v1241). The app and Top Shelf extension both used version 1.24.1.
- Present in main: account-backed Library layout, deletion of all history viewings for the exact URL, focus-preserving removal, recommendation pagination, offline/retry display, remote open/playlist/queue/play/pause/seek, native Top Shelf, chapter browser and seek labels, direct track selection, badges and in-player help, buffered-range timeline and device-local OSD preferences.
- Developer-confirmed on physical Apple TV: normal VOD playback/seek, offline and focus fixes, remote API commands, OSD/chapter/track menus and help; basic history deletion, Web UI removal and Continue Watching removal. Full repeated-history, deep pagination, progress/Top Shelf and server-error scenarios still need representative validation.
- Latest completed pre-release CI: [run 50661232220](https://github.com/bernhy/TypeType-tvOS/actions/runs/50661232220), commit `23d7bbd`. Localization, unsigned simulator/device Debug and Release builds, 499 native tests (seven skipped, zero failures), and all 62 regular UI tests passed, including the updated device-settings screenshot test. Two of three isolated focus regressions passed. The channel regression returned to the secondary rail rather than the saved video after a single Right from the main rail. The follow-up isolates native focus eligibility during this handoff and checks that the secondary rail is usable afterwards; its own CI must pass before publishing.
- Release distribution: unsigned physical-device IPA with SHA-256 checksum; publication requires the current commit's green CI. See [signing guide](SIGNING.md).

## Experimental live playback

The native SABR live path is present in main, but successful live playback, DVR and HLS fallback remain **unverified on physical Apple TV**. The Go server may only advertise the live SABR path for broadcasts with a selectable video representation above 1080p (see the [current server implementation](https://github.com/TypeType-Video/TypeType-Server/blob/e987b435a7c3703354637ecffab94e41c17b4246/internal/api/live_sabr.go)). Such a stream may also offer a lower hardware-compatible representation. Keep native HLS fallback for broadcasts with no usable live SABR selection.

- Probe SABR only for confirmed live playback, pass the fetched bootstrap into the existing player and use HLS if no suitable selection exists.
- Live session requests set `isLive`, use the actual `startTimeMs` and live window coordinates for bounded seeks; do not query VOD history, SponsorBlock or end screens.
- Existing native renderer, hardware-aware selection and recovery/buffer policies remain. Validate live edge, timestamp alignment, uninterrupted A/V, moving DVR range, seek, pause/resume, outage and end-of-live on actual hardware.
- Compare a currently running 1440p/2160p broadcast (with the device's hardware limit unchanged) and a 1080p-only broadcast. Test several minutes, seek backward, pause/resume and seek forward. Collect LIVE probe/start and SABR errors without sharing signed media URLs or tokens.

### Live validation blocker and diagnostics

During development, a stream playable on YouTube could not be played through TypeType; an HLS request returned HTTP 200 with `text/html`. The initial HLS API-prefix correction is retained. The server can emit root-relative signed child manifest paths such as `/streams/hls-manifest?token=…`, while the initial request uses `/api`. A reverse-proxy/frontend fallback may return HTML rather than a playlist. Verify request path, redirects, content type and the `#EXTM3U` response before attributing failure to decoding. Fix any confirmed server/reverse-proxy path issue upstream rather than rewriting signed tokens or adding a tvOS-only playlist proxy. No server changes are included here.

The HLS startup poster is non-interactive, displays loading, and checks actual playback-clock advancement on the current item, including refreshed URLs. It reports failure after 25 seconds without playback once an item is installed; retry obtains a fresh manifest. Initial live HLS skips VOD settings/resume/history/SponsorBlock work. Live hardware testing remains outstanding.

## Playback diagnostics

Debug startup logs (`TypeType SABR STARTUP`) report bootstrap, session, audio/video queued, clock-start and display-readiness milestones; `-1` denotes a milestone not reached. Queued audio and display readiness are not guaranteed audible/visible output. Routine probes remain Debug-only, and high-frequency diagnostics are opt-in (`typetype.sabrVerboseDiagnostics`, default off). Playback diagnostic logs, including repair/recovery traces and polling tasks, are compiled out of Release. Optional HUD diagnostics remain available in both builds and are independent of console logging. The 600/120 second VOD targets are bounded by server windows, combined track bitrate and the configured disk-cache cap; report contiguous overlapping audio/video availability, not merely requested buffer length.

### WebM/VP9 playback

YouTube VP9 SABR initialization/fragment bytes are EBML/WebM, unlike the fMP4 AVC/HEVC/AV1 and AAC tracks. Detect the initialization signature and route only the VP9 video track to the WebM demuxer. Use VideoToolbox where available or integrated libvpx on compatible physical devices. No transcoding or extra server-side conversion is required. Matroska Segment/Cluster parsing supplies exact native block timecodes (including signed relative timestamps), SimpleBlock/BlockGroup, sync/invisible flags, Xiph/fixed/EBML lacing and byte ranges of VP9 packets. VP9 superframes remain intact. The optional DefaultDuration/BlockDuration are used first, otherwise visible PTS deltas are used to estimate frame duration without changing PTS; an isolated undated frame assumes 30 fps duration. The original window native start is passed to the existing SABR timeline, recovery and seek pruning. VP9 is submitted in block order as one compressed CMSampleBuffer per frame, with PTS and no invented DTS; pre-seek/invisible samples are marked DoNotDisplay. AAC continues through the existing independent fMP4 path and both Apple renderers share the same playback clock.

The first stream keyframe provides actual profile, depth, range, chroma and coded dimensions for vpcC; init metadata and successful CoreMedia descriptions are content-cached. Missing CodecPrivate level uses ISO undefined (0) plus an explicit resolution-based diagnostic candidate (not a measured level assertion). Debug logs report `WEBM TRACK`, `FRAGMENT`, `FORMAT`, `CODEC PROBE` (hardware-required, software-only, automatic), decoded keyframe pixel-buffer presence/dimensions, and `WEBM PLAYBACK prepared=1` when preflight succeeds. Debug tests both missing-level candidates; Release can stop at the first viable format. Both builds reject an unavailable actual-format VP9/AV1 VideoToolbox decoder before native playback starts. Unknown software-only AV1 is excluded from automatic/fallback selection; manual software AV1 remains selectable in Experimental mode and must pass format preflight. Existing H.264/HEVC/AAC fMP4 semantics and SABR cache targets are unchanged.

Scope: VP9 video in ordinary unencrypted WebM (no custom per-track timestamp scale, CodecDelay, changing CodecState or non-VP9 WebM / Opus audio). Initial VP9 playback needs a keyframe to initialize the native format. On the Apple TV 4K (2017), physical device tests confirmed WebM extraction and CoreMedia format construction at 1080/1440/2160p. Every native decoder mode returned -12906 at level 0; explicit 4.1/5.0 also failed at 1080/1440p. Manual VP9/AV1 failure correctly recovered to H.264 playback instead of a black screen. The official YouTube app playing VP9 at 3840 × 1920/25fps on the same device does not establish that its decoder is exposed to our app. Successful demux/format creation does not prove a system decoder exists. This native decoder result is independent of the integrated decoder.

The integrated libvpx path played SDR WebM VP9 on Apple TV 4K (2017), including 3840×2160 at 23.976, 25 and 29.97 fps, using separate synchronized AAC. Non-native VP9 is a regular Automatic choice. The integrated decoder now accepts 4K50 and 10-bit profile 2. Device validation for these is pending. UHD 59.94/60 remains excluded on the software path. See [device results and remaining checks](vp9-software-playback.md).

## Scope and conventions

- Historical reference: TypeType Server, Android, and Frontend **main** branches (2026-11-16). The current compatibility checkpoint is listed above; the older sections are historical.
- **Code**: `[x]` means feature implementation is committed; `[ ]` means open or partial.
- **Verified**: `[x]` means the combined CI build/tests passed; `[ ]` means still unverified.
- `CI pending` in Notes means code exists but validation is outstanding.
- Record relevant SHAs even before verification; retain unimplemented features as open tasks.
- Link source changes via commit SHA, not a date-only note. Put dependencies and
  known API-version limitations in the Notes column.
- Distinguish a setting stored via `/settings` from an effect actually applied to tvOS.

## Historical checkpoint — 2026-11-24

- **Server:** Official TypeType Server v1.19.1 exposes and persists `watchedThresholdPercent`. A monorepo `v1.19.1` checkout can have **older component gitlinks**; build/install the actual matching component tag and verify the API response. The live v1.19.1 test returned `0`; GET/PUT tests with `52` and `0` succeeded on physical Apple TV.
- **Watch threshold / progress:** `0` means last minute for videos longer than 60 s, otherwise 90%; explicit 50–100% supported. Shared policy applies to badges, resume and complete restart; Shorts restart from zero, live excludes VOD progress badges. Missing server field uses a 90% compatibility fallback. `main` fixes include `878c4fe9` and `72ac9231` (settings navigation/write correction), `e4d44d46` (audio-bitrate display; no streaming-path changes).
- **Home and lists:** One horizontal Continue Watching rail, paginated history/recommendations, stable native focus re-entry, on-demand metadata enrichment and targeted card mutation updates. No per-focus network request or global list reload on a single playlist/Watch Later mutation.
- **Audio/playback:** Native direct compressed-sample fMP4 pipeline retained. Server may send SABR audio bitrate in raw bit/s; the client normalizes **labels/logs only**, not the chosen stream or samples (`e4d44d46`). Successful playback after server restart; isolated earlier HTTP 422/attestation logs did **not** reproduce after restart.
- **Current CI:** [main run #45062229700](https://github.com/bernhy/TypeType-tvOS/actions/runs/45062229700) successfully built unsigned simulator and Apple TV Debug/Release; **350 unit/contract tests passed**, six skipped. Of 57 UI tests **one failed** (Settings category re-entry expectation). Identical failure on [experimental branch run #45062245645](https://github.com/bernhy/TypeType-tvOS/actions/runs/45062245645). Any follow-up adjustment requires its own passing CI; do not count this checkpoint as fully green.
- **Experiments:** Player OSD [draft PR #18](https://github.com/bernhy/TypeType-tvOS/pull/18) remains separate. Native Top Shelf [PR #33](https://github.com/bernhy/TypeType-tvOS/pull/33) is now merged into `main`. DeArrow was developed on `feature/dearrow-tvos-20261125` without a PR and integrated into `main` on 2026-11-25; see [DEARROW_TVOS.md](DEARROW_TVOS.md).

For the complete supported/partial/not-shipped matrix and performance rationale, see **[CAPABILITIES.md](CAPABILITIES.md)**. The legacy 2026-11-17 tables below are retained as a chronology; an unchecked older QA row should not be mistaken for a statement that the feature is missing from today's code.

## Historical implementation tracker

| ID | Code | Verified | Feature | Implementation commits | Notes |
| --- | --- | --- | --- | --- | --- |
| API-01 | [x] | [x] | Robust API errors: optional codes, request IDs, Retry-After, stable classifications | `10662f66, af7e3158, fdc8baa9, 474e2d9c, d02dbef1, 9fa5184b` | Corrected device-code error assertion and preserved SABR bootstrap-vs-session classification. |
| SEARCH-01 | [x] | [x] | `/search/filters`: content filters, grouped filters, sort | `e8400793, e634a0f2` | Server-advertised filters and Siri Remote controls. |
| SEARCH-02 | [x] | [x] | Paginate search with `nextpage`; corrected search hints | `e8400793, e634a0f2` | Opaque nextpage, correction and suggestion. |
| SEARCH-03 | [x] | [x] | Display/search channel and public playlist results | `e634a0f2` | Channels and public playlists have navigable cards. |
| CHANNEL-01 | [x] | [x] | Channel video sorting: latest / popular / oldest | `36c1b554, a7219f6b` | Sort not applied to Shorts tab. |
| CHANNEL-02 | [x] | [x] | Channel playlists and public playlist playback | `36c1b554, f5feb683, a7219f6b` | Public playlists distinct from own /playlists. |
| CHANNEL-03 | [x] | [x] | Channel Community posts (text/images/polls/videos) | `36c1b554, f5feb683, a7219f6b` | Read-only posts incl. images, poll choices and video links. |
| CHANNEL-04 | [x] | [x] | Channel podcasts and courses | `36c1b554, f5feb683, a7219f6b` | Courses shown when hasCourses is true. |
| BLOCK-01 | [x] | [x] | View and remove blocked channels/videos in Settings | `db9f5e79, a04f4937` | Encoded URL-tail routes tested; global blocks intentionally read-only. |
| BLOCK-02 | [x] | [x] | Manage blocked title keywords in Settings | `db9f5e79` | Adds, lists and removes user keywords. |
| DETAIL-01 | [x] | [x] | Related videos from `relatedStreams` on detail page | `7315e7f9, 4882e4c3` | Honors hideRelatedVideos and filter preferences. |
| CONTENT-01 | [x] | [x] | Honor hideContinueWatching and hideHomeRecommendations | `443554bf, 744bf946` | Existing saved history still visible in Library. Hiding Home resume does not erase history. |
| HOME-RESUME-01 | [x] | [ ] | "Ansehen fortsetzen": only started/uncompleted VODs, four-language labels and specific empty state | `6be64f7, c02d0fb` | Positive saved position, known duration and below account-configured watched threshold (0 = last minute/90% for ≤60 s; fallback 90% if missing). Full History stays in Library; current CI has one unrelated UI failure. |
| HOME-RESUME-02 | [x] | [ ] | One horizontal Continue Watching shelf with four visible cards and remote-controlled pagination | `a7e08d1` | Native focus scrolls Right into card five and later results; no eight-card limit, fetches older history pages on approach, and restores a deep horizontal card after details. CI/device test pending. |
| CONTENT-02 | [x] | [x] | Honor hideShorts, hideSubscriptionLiveStreams, hideMembersOnlyContent | `443554bf, 0931b730, 4882e4c3` | Visibility metadata may be unavailable for some provider rows. |
| CONTENT-03 | [x] | [ ] | Honor hideRelatedVideos, hideEndScreens, hideComments | `7315e7f9, 4882e4c3, fbc8450a` | Creator-placed YouTube end-screen cards now display over SABR VOD video with remote focus. hideEndScreens is respected; physical Apple TV confirmation pending. |
| CONTENT-04 | [x] | [x] | Visibly explain disabled watch-history recording at playback start | `7315e7f9` | HLS/SABR notices; existing positions remain readable, but no new progress/history is recorded. |
| SUBS-FEED-01 | [x] | [ ] | TypeType 1.20.0 watched filter on the subscription feed, native newest/oldest and date pickers, sync error handling, capped auto-pagination | 2026-11-26 `main` | One saved account toggle, no duplicate Settings switch; local day/week/month filtering, batch progress, max 3 empty auto-pages, manual Load More, native Up/Down focus. Automated and physical device validation pending. |
| CONTENT-05 | [~] | [~] | DeArrow native content settings; remaining landing and other web settings open | Integrated 2026-11-25; [DEARROW_TVOS.md](DEARROW_TVOS.md) | Server-synced DeArrow title/thumbnail/trust, cached lists/detail/Top Shelf, local logo and fallbacks delivered. SABR player OSD now uses account-scoped cached DeArrow title (HLS system OSD unchanged); not all modes/hardware conditions verified. |
| SETTINGS-02 | [x] | [x] | Explain each of the nine content settings in German, English, French and Spanish | `9fa5184b, 04482478` | Each setting has an inline explanation of its actual behavior, including unchanged old history and positions when recording is disabled. |
| SETTINGS-01 | [ ] | [ ] | Other account playback settings (autoplay, speed, audio only etc.) | — | Avoid destabilizing SABR |
| PROFILE-01 | [ ] | [ ] | Integrate server account profiles under locally saved accounts | — | `/profiles` is user-scoped, not admin |
| COMMENTS-01 | [x] | [x] | Switch description / comments on video detail; read comments, replies, images and voice replies | `e1c00a4e, ef2c8b15, fbc8450a, 3b2a4fba` | Read-only view; replies paginated, voice audio fetched via authenticated TypeType endpoint. CI green; live-server/device QA useful. |
| ACCOUNT-01 | [ ] | [ ] | Notification and recommender features, backup/imports | — | Lower priority |
| API-02 | [ ] | [ ] | Capability gating via `/instance` and audit unused fields | — | OpenAPI is manually maintained |

## Physical Apple TV feedback – 2026-11-16 / 2026-11-17

The original November 16 items retain their historical verification state.
On November 17 the user confirmed that blocked-content Unblock focus and row
highlight, channel/public-playlist tile styling and the navigation/focus
regressions were resolved on an Apple TV. Combined Xcode 26.2 CI for that
checkpoint also passed at `6c1256b`; newer Home resume-only filtering needs
separate validation.

| ID | Code | Verified | User-visible correction | Implementation commits | Notes |
| --- | --- | --- | --- | --- | --- |
| QA-SEARCH-01 | [x] | [ ] | Group headings, four-language search filter labels, one unambiguous sort/default picker | `629c9a30`, `4da81150`, `20a043d4` | Preserve opaque server filter values and selectable default content types |
| QA-SEARCH-02 | [x] | [ ] | Remote navigation from Clear History to recent search terms | `629c9a30` | Await Apple TV focus confirmation |
| QA-CHANNEL-01 | [x] | [ ] | Correct Up focus through new channel actions, then Videos/Shorts and Subscribe | `6b666416`, `f46642c1` | UI regression updated for the new action row |
| QA-CHANNEL-02 | [x] | [x] | Explicit Back and visible thumbnail focus in channel extra and public playlist pages | `1db3a6b6, 49b91dc` | Channel and playlist return focus was hardware-confirmed November 17; CI green at `6c1256b`. |
| QA-CHANNEL-03 | [x] | [ ] | Friendly Community 404/501 explanation | `1db3a6b6`, `1de2d71d` | **Server diagnostic open**: `/channel/posts` is in upstream `v1.17.1`; deployed endpoint or reverse proxy should be checked |
| QA-DETAIL-01 | [x] | [ ] | Description excerpt opens full text in a Liquid Glass popup | `f79642d1`, `f46642c1` | Prevent outer scrolling from skipping to related videos; focus and Back regression tests |
| QA-COMMENTS-01 | [x] | [ ] | Preserve pagination button focus while loading comments/replies | `f79642d1` | Confirm on hardware, particularly last page |
| QA-CONTENT-01 | [x] | [ ] | Enable End Screens setting once implemented | `934fbcf7` | Setting now controls visible end-screen cards; hardware validation pending. |
| QA-BLOCK-01 | [x] | [ ] | Visible video/channel name in blocking confirmation | `75f65f2e`, `63ec7695` | System confirmation title explicitly visible |
| QA-BLOCK-02 | [x] | [ ] | Blocked name and short ID instead of full URL | `75f65f2e`, `1c1833c6` | TypeType 1.17.1 does not persist video titles; locally remembered for new Apple TV blocks, ID fallback for old/remote blocks |
| QA-BLOCK-03 | [x] | [x] | Glass unblock acknowledgement on the row before delayed removal | `1c1833c6` | Entry remains visible ~1.8s before disappearing; hardware user feedback confirmed. |
| QA-BLOCK-04 | [x] | [ ] | Explain keyword rules in Settings | `1c1833c6` | Case-insensitive matches in **video titles**, not channel names |
| QA-PLAYER-01 | [x] | [ ] | Short playback history-off notice in four languages | `934fbcf7` | Existing resume/progress semantics unchanged |
| QA-BLOCK-05 | [x] | [x] | Highlight full blocked-content row and reach keyword Unblock with remote | `195ffa5, 6140f16, 6c1256b` | Focus stays on Unblock; channel → keyword Down and keyword → input Up tested on hardware; CI #44111404428 passed. |
| QA-CHANNEL-04 | [x] | [x] | Remove playlist-card white halos; use Home zoom and brighter info pane | `195ffa5, 49b91dc` | Channel extras and public playlists; hardware user feedback confirmed; CI passed. |
| QA-NAV-01 | [x] | [x] | Prevent unexpected sidebar/first-card jumps and detail-return focus theft | `195ffa5, 943c5a6, 49b91dc, 6c1256b` | Stable tile IDs, consumed focus requests and avoided redundant detail-return reloads; hardware user feedback confirmed and CI passed. |
| QA-SABR-STARTUP | [x] | [x] | Keep startup-thumbnail surface stable and release image after fade | `86f0853, 3f3ad7d` | User tested startup thumbnail, immediate seek and post-fade release build on Apple TV; no black seek frame. |

**Still awaiting representative live-server samples:** public playlist search hits,
podcasts, courses, comment images and voice replies, and global blocked entries.
CI covers contracts, but does not prove the presence of these upstream data.

**Historical passing combined checkpoint:** `6c1256b` —
[GitHub Actions #44111404428](https://github.com/bernhy/TypeType-tvOS/actions/runs/44111404428)
(2026-11-17). The user also confirmed those blocked-content, channel-tile
and navigation fixes on physical Apple TV. New Home resume-only behavior and
localized empty state (`6be64f7`, `c02d0fb`) await their own CI/hardware
checks. The separate Liquid Glass OSD [draft PR #18](https://github.com/bernhy/TypeType-tvOS/pull/18)
remains **open, unmerged and under review**.

## Automated verification

- **Confirmed passing:** [tvOS workflow #44111404428](https://github.com/bernhy/TypeType-tvOS/actions/runs/44111404428) on code commit `6c1256bef52fd4f67d1f8e4e7399cb8730a6119d` (2026-11-17).
- Xcode 26.2 combined workflow succeeded on that checkpoint, covering builds and unit/UI tests. It predates the new resume-only Home code, whose validation must be tracked separately.
- CI passing means simulator/API test verification; authentication, audio routing
  and comment-image behavior should additionally be checked against a real
  TypeType instance on physical Apple TV.
- No player media path changes were needed to render comments. The comments
  area is read-only, and voice audio is downloaded from the server with the
  existing account credential rather than leaking tokens to external URLs.

## Prior completed baseline work

- Compact playlist and favorite badges in thumbnail metadata: `13b21db8` (follow-up `dad2969d`).
- Playlist picker shown over existing video UI: `0e6a4f0`.

## Historical CI test regression — 2026-11-22

- The **350 unit/contract tests are passing**. The failing UI assertion is `testContentSettingsLeftFromSubnavigationRevealsMainSettings` at line 314 (2026-11-22 baseline): after Left to the global Settings icon, it required Right to focus the Settings category, whereas native focus can enter the first setting control directly. The follow-up test accepts either native entry *only when it can subsequently navigate between the category and first control*. This is not a blanket test skip.
- Do not infer from the one UI failure that SABR startup is broken. The same baseline built simulator and Apple TV Debug/Release and passed the transport tests.

## API audit notes

- The OpenAPI contract does **not** exhaustively reflect server `SettingsItem`.
  Cross-check Kotlin `SettingsItem` and actual handlers before assuming a field is unsupported.
- Do not equate local Apple TV saved accounts with server user profiles.
- Keep track of server responses with HTTP 202/409 and structured error codes;
  no silent conversion of transient playback problems to permanent video failure.

## Release automation

To publish a new version, update both bundle versions in `project.yml` and add a matching `docs/releases/<version>.md`. Push a commit with the explicit `[release]` marker to main, or dispatch the tvOS workflow on main with `publish_release` checked. The workflow packages only the tested, unsigned Release device build, checks app/extension versions, device platform, ARM64 architecture and absence of embedded signatures/profiles, and uploads an IPA plus SHA-256 checksum. A dependent publish job creates a new tag and GitHub release only after all required CI steps pass. It never replaces an existing version. Ordinary main/dev/PR builds do not publish releases.
