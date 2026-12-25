# Integrated VP9 playback on Apple TV

The app builds pinned libvpx 1.17.0 with the
arm64 NEON decoder configuration used by the on-device benchmark. No FFmpeg,
Homebrew, extra executable or transcoder is included. XcodeGen invokes the
build script and reuses the verified static archive on subsequent runs.
The upstream BSD license and patent grant are bundled with the app.

## Playback design

- Automatic is the default. A stored explicit opt-out keeps hardware-only
  playback. A previous opt-in maps to Automatic. Experimental additionally
  permits manual attempts with tvOS software codecs. Software AV1 is never
  an automatic candidate.
- Automatic starts VOD at the highest eligible local resolution. Enable
  **Use account start quality** to prefer the account's default instead.
  Both the bootstrap quality hint and selection follow this policy, without
  any additional request. Hardware wins equal heights. The device maximum and
  temporary overload ceiling are hard limits. Apple TV HD auto caps at 1080p.
  Manual quality selection remains available independently of a temporary cap.
- Profile 0 SDR 8-bit 4:2:0 WebM up to 3840x2160 at 30 fps, or up to
  2560x1440 at 60 fps. Use at most three libvpx threads for 4K, two for
  high-rate/unknown-rate 1440p, one otherwise, capped by active CPU count.
  Missing/zero bootstrap FPS (or width) admits a provisional candidate. Real
  WebM DefaultDuration or inferred visible-frame durations and keyframe
  dimensions are validated before decoding; 4K50/60 is still rejected.
  Native hardware decoding is not subject to these libvpx limits.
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
  hidden preroll in batches of at most twelve packets directly to the decoder.
  Every required reference is decoded; hidden packets never wait for the renderer
  or allocate output surfaces. The selected presentation timestamp is unchanged.
  The player does not reuse libvpx references across seamless session
  splices; normal recovery and metadata prewarm remain available.
- Cache validated format and colour metadata, and compile the C NV12 bridge
  with optimization even in Debug. Native splicing and the Swift Debug mode
  remain unchanged.
- Simulator builds use a stub and cannot select software VP9. The physical-device
  tests validate NV12 output, timestamps, preroll and pool backpressure.

## Device verification

Regenerate once after switching branches (retain your local signing/project
configuration as usual):

```sh
git pull --ff-only
git rev-parse --short HEAD
xcodegen generate && bash scripts/build-tvos.sh Debug clean install console
```

1. Select Hardware only and verify native H.264 playback.
2. Select Automatic, set the device maximum to 4K and disable account start
   quality. Play a 4K25 VP9 video with no manual selection. Compare the
   `SABR AUTO` and `SABR SELECT` logs, then enable the account preference
   and check that a lower account default takes effect. Check automatic
   quality and the upper HUD diagnostics for source fps. Missing bootstrap
   rates use a resolution hint if present, then measured WebM or fMP4 timing.
   These values describe video cadence, not rendered frames per second.
3. Exercise 4K30 and 1440p60 on a real device. There is no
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

## Observations on Apple TV 4K (2017)

The December 25 device session on 3aeddc6 showed integrated 4K VP9 playback
at 23.976, 25 and 29.97 fps. The 29.97 fps run reported 2,040 frames at
12.06 ms mean decode/copy time. It recorded no pool waits or overload
downgrades. The measured load is decode time divided by media duration,
not total CPU usage or a count of presented frames. Previous 4K25 two-thread
and subsequent three-thread runs covered different scenes. Their weighted
means over completed 120-frame reporting intervals were 17.86 and 13.91 ms.
This is observational evidence, not an identical-input benchmark.

Outstanding device checks include the revised automatic 4K start,
1440p60, a genuine overload notice, sustained memory and thermal behavior
and native VP9 on a hardware-capable device.

## Automatic overload protection

For on-demand automatic playback, three consecutive two-second media windows
must exceed 102% of the decode budget, with at most 120 ms of video queued,
at least 250 ms of audio and at least three seconds of cached media. Individual
samples are limited to four frame budgets for scoring. Preroll and renderer
waits are excluded. The next lower eligible height restarts from the playhead
using the current bootstrap and a new SABR session/cache. There is no automatic
upshift in that playback. Manual selection and live playback are exempt.
After a successful switch, the upper-right notice shows the previous and new
formats and the reason. Check `SABR SOURCE-FPS`, `VP9 LOAD`, `SABR SELECT` and `VP9 LIBVPX` in Debug.
