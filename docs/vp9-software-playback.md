# Experimental libvpx playback on Apple TV

This branch is based on the native WebM demuxer in main, not the standalone
benchmark branch. The app builds the same pinned libvpx 1.17.0 revision and
arm64 NEON decoder configuration used by the on-device benchmark. No FFmpeg,
Homebrew, extra executable or transcoder is included. XcodeGen invokes the
build script and reuses the verified static archive on subsequent runs.
The upstream BSD license and patent grant are bundled with the app.

## Playback design

- Hardware VP9 and all existing native paths remain preferred and unchanged.
- Enable the existing software-decode setting to expose compatible software VP9
  representations on devices whose VideoToolbox probe reports no VP9 hardware
  decoder. Select VP9 manually in the quality menu. Normal automatic selection
  still tries hardware first.
- Initially: profile 0, SDR 8-bit 4:2:0 WebM, at most 3840x2160 at 30 fps,
  or up to 2560x1440 at 60 fps; fixed 1/2 libvpx threads according to size/rate.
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

1. Verify native H.264 playback with software decode disabled.
2. Enable software decode; ensure the local maximum resolution is 2160p.
3. On the first-generation 4K, manually select VP9 at 720p30, 1080p30,
   1440p30, 1440p60, and finally 2160p30 (or 3840x1920p25).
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
