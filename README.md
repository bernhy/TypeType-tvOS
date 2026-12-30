# TypeType tvOS

A native, open-source Apple TV client for [TypeType](https://github.com/TypeType-Video/TypeType), developed from the TypeType Android TV reference.

**Version 1.25.0** on `main` has been reviewed against TypeType **Go server v1.25.0**. Real-device verification of the final server release remains outstanding. The required server feature level is v1.24.1; a non-blocking advisory appears only for confirmed older versions. See [GitHub Releases](https://github.com/bernhy/TypeType-tvOS/releases) for published builds.

## Download and install

- [GitHub Releases](https://github.com/bernhy/TypeType-tvOS/releases) — unsigned ARM64 Apple TV IPA and SHA-256 checksum, when published by CI.
- Requires **Apple TV 4K (2017 or later)** running **tvOS 26.0 or later**, and a reachable TypeType Go instance. Apple TV HD and the legacy server are not supported.
- The IPA is a real device Release build, **not signed and not directly installable**. You must sign it for your own Apple developer account and registered device. No Apple certificate, private key or provisioning profile is distributed.
- See **[Signing and installation guide](docs/SIGNING.md)** for signing the release IPA or building and signing from source with Xcode.

This is not an App Store distribution. The simulator ZIP from [GitHub Actions](https://github.com/bernhy/TypeType-tvOS/actions) is separate and cannot be installed on a physical Apple TV.

## Features

- Native SwiftUI sidebar, focus navigation, full-card zoom/lighting, paginated recommendations, Continue Watching, search with filters and suggestions, subscriptions and subscription groups, channels, public playlists, details and comments.
- Account-synced Watch Later, likes/dislikes, playlists, history and progress, including removing videos from history; configurable Library layout, blocking, content visibility (including the server-side Home music filter), DeArrow and SponsorBlock.
- Native Top Shelf Continue Watching extension, account switching, guest login where supported and device-code pairing.
- **Native YouTube VOD playback via SABR:** hardware-aware codec selection, direct fMP4 and WebM demux, integrated VP9 decoding, Apple audio/video renderers, bounded disk cache, cache-aware seeking, subtitle and audio/video selection, playlists, chapters and seek thumbnails.
- Custom playback OSD with SponsorBlock segments and actual buffered-range display, chapter browser, direct video/audio/subtitle selectors, reactions, library/status badges, description, channel and playlist actions, configurable skip distance, OSD/notification duration and diagnostics. In-player help explains badges, remote gestures, DeArrow and SponsorBlock.
- Opt-in, authenticated foreground remote reception: open videos and entire playlists, queue items, play, pause, seek and skip via the TypeType remote API. Compatible with the TypeType v1.25 web player's Play on TV handoff and playback controls; the Apple TV app must be open. The system media remote also advertises appropriate playback/seek commands where available.
- German, English, French and Spanish interface via a single Xcode String Catalog; the System language option follows Apple TV.
- HTTPS by default, explicit local HTTP opt-in, per-origin Keychain token storage, explicit certificate approval for untrusted HTTPS instances, and visible offline/retry states.

## Playback and known limitations

YouTube VOD normally uses the TypeType SABR API directly without an HLS bridge or server-side transcoding. Audio and video use a shared clock. The default VOD forward/back targets are 600/120 seconds within a 1024 MiB compressed cache. Actual coverage depends on bitrate and available segments.

Automatic playback selects the highest suitable resolution within the local maximum, preferring native hardware at equal resolution. Under **Maximum video resolution**, select a fixed cap, **Display** for the highest mode reported by tvOS, or **Automatic** (the default) for the account’s preferred start quality, shown in parentheses and capped at the display resolution (manual overrides within that cap). On Apple TV 4K without native VP9 support, the bundled libvpx decoder accepts WebM VP9 in 8-bit and 10-bit 4:2:0 up to 3840×2160, excluding the 4K 59.94/60 fps tier. AAC stays on the native fMP4 path. Automatic playback can reduce quality on sustained decoder overload. **Hardware only** disables integrated decoding. **Experimental** adds manual tvOS software codec attempts, including AV1 where available. See [VP9 playback and device checks](docs/vp9-software-playback.md).

**Live YouTube playback is experimental and not verified on real hardware.** The app probes live SABR and falls back to native HLS if no usable SABR selection is offered. Compatible non-YouTube streams may use AVPlayer. An upstream/server or proxy issue blocked successful live testing in the development deployment. See [implementation status](docs/IMPLEMENTATION_STATUS.md#experimental-live-playback) for the diagnostic notes. 4K/HDR, decoder combinations and additional Apple TV generations also need broader hardware validation.

The client does not implement every web/Android feature, including live chat, background remote wake, persistent remote queues and all account administration tools. The [server compatibility matrix](docs/CAPABILITIES.md) details supported routes, scope and limitations.

## Build from source

On a Mac (or macOS VM) with Xcode 26.2 or newer and the matching tvOS SDK, install XcodeGen if missing. The first generation builds vendored libvpx for tvOS arm64 directly from the checkout, without downloading decoder sources. The regular build script also prepares libvpx automatically and reuses the verified archive. No separate decoder build or FFmpeg installation is needed.

```sh
command -v xcodegen >/dev/null || brew install xcodegen
git clone https://github.com/bernhy/TypeType-tvOS.git
cd TypeType-tvOS
xcodegen generate
open TypeTypeTV.xcodeproj
```

For physical devices, configure a unique bundle identifier for each target, a shared App Group, and your own development team. Follow the [signing guide](docs/SIGNING.md). The Xcode project, icon assets and embedded Git revision are generated; do not commit personal signing credentials or generated files.

## Build and verification

[GitHub Actions](https://github.com/bernhy/TypeType-tvOS/actions) has two verification tiers:

- **Standard** (pushes, pull requests and default manual runs): localization and revision checks, an unsigned simulator build, the unsigned Apple TV Release build, all native unit/contract tests, and three representative native focus regressions (Home video tiles, global navigation, and Library entry). No independent simulator sessions.
- **Full**: includes the Apple TV Debug build and stable UI tests, including six isolated focus regressions, additional navigation and layout checks, and language previews. In Actions, select the tvOS workflow, **Run workflow**, enable `full_tests`, and leave `publish_release` unchecked to run the full suite without publishing.

The simulator app and tests are compiled once using `build-for-testing`; all XCTest sessions reuse these products using `test-without-building`. The native device build runs in parallel. The simulator ZIP excludes embedded test bundles and testing frameworks without modifying the test build. The test selections are defined in [`scripts/test-tvos-ci.sh`](scripts/test-tvos-ci.sh); full mode includes new UI tests automatically unless explicitly assigned to an isolated session or listed as diagnostic-only. The channel-local watched-filter UI scenario is diagnostic-only because unrelated simulator focus transitions repeatedly failed while its underlying filter policy unit tests passed. Run it explicitly in Xcode, or use `bash scripts/test-tvos-ci.sh full diagnostic` with the prebuilt XCTest products and `RUNNER_TEMP` configured. Failed UI runs retain their diagnostics, and full runs also export their visual-review attachments.

An explicitly requested release always forces full verification, regardless of the `full_tests` checkbox. Publication requires both the simulator/test job and native device job to pass on the same commit. A full test run on its own does not create a release or tag. CI is not a substitute for real-device playback or integration testing.

- [Signing and installation](docs/SIGNING.md)
- [Server compatibility and capabilities](docs/CAPABILITIES.md)
- [Implementation status and live-playback diagnostics](docs/IMPLEMENTATION_STATUS.md)
- [Localization](LOCALIZATION.md)

## License and attribution

This application's own code is licensed under the GNU GPL v3 ([LICENSE](LICENSE)). The direct fMP4 parser and CoreMedia sample construction in [TypeTypeTV/SabrDirect](TypeTypeTV/SabrDirect/) were adapted from the upstream [TypeType-Video/TypeType-tvOS](https://github.com/TypeType-Video/TypeType-tvOS) (`TypeTypePlayerKit`) under the Mozilla Public License 2.0. Upstream-derived files retain their MPL-2.0 SPDX headers and attribution; see [LICENSES/MPL-2.0.txt](LICENSES/MPL-2.0.txt). The SABR session, track coordination, seeking and UI are developed in this project. Thanks to the TypeType developers.
