# Experimental libvpx playback on Apple TV

This branch is based on the native WebM demuxer in main, not the standalone
benchmark branch. The app builds the same pinned libvpx 1.17.0 revision and
arm64 NEON decoder configuration used by the on-device benchmark. No FFmpeg,
Homebrew, extra executable or transcoder is included. XcodeGen invokes the
build script and reuses the verified static archive on subsequent runs.
The upstream BSD license and patent grant are bundled with the app.

## Playback design

- Automatic is the default. A stored explicit opt-out keeps hardware-only
  playback. A previous opt-in maps to Automatic. Experimental additionally
  permits manual attempts with tvOS software codecs. Software AV1 is never
  an automatic candidate.
- Automatic prefers the highest eligible representation within the account
  preference, with hardware winning equal heights. The device maximum and
  temporary overload ceiling are hard limits. Apple TV HD auto caps at 1080p.
  Manual quality selection remains available independently of a temporary cap.
- Profile 0 SDR 8-bit 4:2:0 WebM up to 3840x2160 at 30 fps, or up to
  2560x1440 at 60 fps. Use at most three libvpx threads for 4K, two for
  high-rate/unknown-rate 1440p, one otherwise, capped by active CPU count.
  Missing/zero bootstrap FPS (or width) admits a provisional candidate. Real
  WebM DefaultDuration or inferred visible-frame durations and keyframe
  dimensions are validated before decoding; 4K50/60 is still rejected.
  Native hardware decoding is not subject to these experimental restrictions.
- Compressed WebM packets retain block order and timestamps. A serial libvpx
  queue decodes them, including invisible reference/preroll packets. Visible
  I420 frames are copied to IOSurface-backed NV12 with a NEON UV interleave,
  then submitted to the existing Apple video renderer. AAC goes to the existing
  audio renderer, both on the same AVSampleBufferRenderSynchronizer.
- The disk-backed compressed SABR cache and producer stay independent of decoding.
  A threshold-limited CVPixelBufferPool holds at most 12 4K or 16 smaller output
  surfaces per selected video format, shared across decoder generations on
  local seeks/recovery. Allocation occurs before input consumption; a full pool
  retries the same compressed packet rather than dropping a reference. The pool
  is released on stop/format change; decoder-internal memory and renderer memory
  are additional.
- A new decoder is created after seek/recovery. Choose the most recent verified
  VP9 keyframe at/before the exact target in the pending prefix, and submit
  hidden preroll in batches of at most four packets directly to the decoder.
  Every required reference is decoded; hidden packets never wait for the renderer
  or allocate output surfaces. The selected presentation timestamp is unchanged.
  The experiment does not reuse libvpx references across seamless session
  splices; normal recovery and metadata prewarm remain available.
- Cache validated format and colour metadata, and compile the C NV12 bridge
  with optimization even in Debug. Native splicing and the Swift Debug mode
  remain unchanged.
- Simulator builds use a stub and cannot select software VP9. The physical-device
  tests validate NV12 output, timestamps, preroll and pool backpressure.

## First test on Apple TV

Regenerate once after switching branches (retain your local signing/project
configuration as usual):

```sh
git switch test/vp9-libvpx-playback
git pull --ff-only
git rev-parse --short HEAD
xcodegen generate && bash scripts/build-tvos.sh Debug clean install console
```

1. Select Hardware only and verify native H.264 playback.
2. Select Automatic, set the device maximum to 4K and check the account quality
   preference. Play a 4K25 VP9 video with no manual selection. Check automatic
   quality and the upper HUD diagnostics for source fps. Missing bootstrap
   rates use a resolution hint if present, then measured WebM or fMP4 timing.
   These values describe video cadence, not rendered frames per second.
3. Exercise 4K30 and 1440p60 on a real device before merging. There is no
   benchmark or unlock procedure for end users. 4K50/60 stays excluded.
4. Observe smooth playback, lip sync, colours, and the large compressed buffer.
   Play at least several minutes including complex scenes; pause/resume, seek
   forward/back inside and outside the cache, switch quality and audio, then
   stop and reopen a video. Try a temporary network interruption.
5. Collect Debug console messages containing `SABR SELECT`, `SABR PIPELINE`,
   `VP9 LIBVPX`, `SABR BUFFER` and renderer/headroom/error/recovery diagnostics.
   The software path reports `decoder=libvpx` and its thread/pool configuration.
   A 4K30 frame budget is about 33.3ms; decoded-copy timing excludes queue waits.
   Compare `clock-start mode=fast-seek elapsedMs=...` on identical quality/target
   seeks; `preroll packets=... decodeMs=...` measures the batched reference work,
   `seek-skip packets=...` reports superseded GOPs, and `pool-created` should
   appear only once per selection/surface format on local seeks. Long GOPs
   still require their reference frames to be decoded; speedup is device-dependent.

The standalone benchmark measured decoder throughput only. This experiment
adds copying, rendering, audio, SABR, UI and real-variable-complexity media;
4K60 is therefore not enabled for software decode yet. Performance, memory,
long-run stability, colour fidelity and Apple TV playback need device validation.

## Automatic overload protection

For on-demand automatic playback, three consecutive two-second media windows
must exceed 102% of the decode budget, with at most 120 ms of video queued,
at least 250 ms of audio and at least three seconds of cached media. Individual
samples are limited to four frame budgets for scoring. Preroll and renderer
waits are excluded. The next lower eligible height restarts from the playhead
using the current bootstrap and a new SABR session/cache. There is no automatic
upshift in that playback. Manual selection and live playback are exempt.
Check `SABR SOURCE-FPS`, `VP9 LOAD`, `SABR SELECT` and `VP9 LIBVPX` in Debug.
