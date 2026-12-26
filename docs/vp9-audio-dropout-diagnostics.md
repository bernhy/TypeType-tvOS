# VP9/audio dropout diagnosis and regression testing

On the oldest supported Apple TV 4K, AAC dropouts were reported during
1440p25 VP9/libvpx playback on 2026-12-26. Video decode averaged roughly
10.5 ms per 40 ms frame, no pool waits or sustained overload were logged,
and the later dropouts occurred after downloading the whole stream.
All three noted wall-clock seconds matched approximate 5.12-second video
fragment boundaries (media time 15.36, 35.84 and 81.92 seconds).
That is a hypothesis, not proof of an audio underrun.

The former AVAssetReader/VideoToolbox pipeline had a separate AAC
file-start priming/trim issue (a9e9d2e); native direct sample feeding was
merged in 4b76ca9, and the obsolete path was removed in 4470ff7.
The current libvpx path still uses the shared native AAC renderer; video
is decoded off-main into NV12/P010 buffers before native presentation.

## Reproduce

Build **Debug**, not Release, and use the normal device console:

    ./scripts/build-tvos.sh Debug install console verbose

The detailed console trace (including the 100 ms renderer probe) is opt-in
in Debug. Omit `verbose` for the regular Debug console. Xcode users can set
`TYPETYPE_SABR_VERBOSE_DIAGNOSTICS=1` in the Debug launch environment.
Release contains no app playback diagnostic logs or corresponding probe tasks.

The existing optional OSD diagnostics now show `Cache A/V` in seconds,
`Renderer A/V` in signed milliseconds (submitted media minus the playback
clock), and `Late A/V`: audio batches and visible video frames submitted
after their PTS while the clock is running. Video deadlines are checked
after decoding/renderer waits, immediately before enqueue. Hidden frames
and seek preroll are excluded. Both counters reset on playback/seek/recovery
and when OSD diagnostics are toggled. Neither counts actual audible glitches
or frames dropped internally by the Apple renderer. With
OSD diagnostics disabled no additional sample clock reads are needed
(except when verbose Debug tracing is explicitly enabled).

Play the same video from the beginning with VP9/libvpx and then with
H.264 if offered. Keep the same audio track/itag; keep the volume and audio
output route unchanged, and do not seek during the initial run. Note
wall-clock seconds of audible glitches and whether video visibly stutters.
A second run with a lower VP9 resolution helps distinguish decode cost
from media-boundary effects. Capture the full console from start to stop.

## Evidence

- AUDIO-DIAGNOSTICS: actual selected video/audio itags and decoder.
- PREFIX-BOUNDARY: common A/V end, compressed audio still withheld
  (nextHeldAudioMs), first/last released AAC times, prefix start,
  completion of each independent feeder, and whole-prefix completion.
- AUDIO-LOW-HEADROOM / RENDER-UNDERFLOW: short queue-headroom observations
  against the running synchronizer clock.
- AUDIO-SUMMARY: two-second minima/maxima, submission lead, ready callback
  wait, timestamp discontinuity counts, status/mute and probe wake-up delay.
  minSubmitLeadMs is unavailable when clockValidBatches=0.
- AUDIO-ENQUEUE-LATE / AUDIO-WAIT: submission within 120 ms of its PTS;
  late=1 means the first packet's PTS is already in the past.
  Long waits with ample lead are normal renderer backpressure.
- AUDIO-PTS-GAP: signed actual submitted batch timestamp delta, in
  fractional milliseconds; positive means gap, negative overlap.
  Threshold 4 ms. AAC fragment inspection also reports gaps >=4 ms.
- AUDIO-FRAGMENT / AUDIO-BOUNDARY / DEMUX: compare raw/normalized media
  timestamps, packet counts and extraction duration with the clock.
- AUDIO-FLUSH / AUDIO-ERROR / AUDIO-MUTE: explicit/automatic flushes,
  safe status/error details and mute transitions (including SponsorBlock).

Submitted end timestamps are not the actual number of queued or audible
samples. A renderer-internal dropout can happen despite healthy observed
headroom, and the 100 ms monitor cannot catch every shorter event.
The verbose measurements are compiled out of Release and disabled by
default in Debug; enabling them adds clock/PTS observations, polling and
bounded logs. The HUD uses existing queue positions and its existing
one-second update; its optional audio deadline counter requires only a
clock and first-PTS read per audio batch, no per-video-frame measurement.

## Confirmed on-device evidence and candidate fix

The second run reported audible glitches at 16:43:06, 16:43:37, 16:43:47,
16:44:08 and 16:44:13. At their associated prefix transitions, the next
already-demuxed AAC batch had 33.1 ms, 44.7 ms, and 75.3 ms of lateness
(first, second, fourth events), just 56.5 ms of lead (third), and 22.5 ms
of lateness (fifth). Readiness waits were only 0.2–0.3 ms. No timestamp
gaps/overlaps or unexpected flushes were logged.

The strict tail-based prefix held an entire 16-packet AAC batch even
though its first packet belonged to the common A/V interval. At 44.1 kHz
the batch spans 371.52 ms, while software VP9 normally only has about
250–320 ms of submitted video headroom. Waiting for the last video packet
of a prefix before submitting the held audio therefore missed its PTS.

Candidate fix: on the integrated VP9 software path only, allow the
first complete audio batch whose first timestamp lies strictly before
the common A/V end to cross that end. Admit at most one crossing batch,
with a maximum measured span of 1 second to avoid unbounded lookahead on
malformed timestamps. Do not copy, split or retime AAC. Leave strict
video and hardware audio boundaries, common coverage, cache, seek,
synchronizer and recovery policies unchanged. Regression tests exercise
the packet indices from all five timings and exact-boundary exclusion.
On-device verification is still required: all audible dropouts should
disappear and AUDIO-SUMMARY late=0, with no gaps or overlaps. Test seeking,
pause/resume and network recovery as before.

The follow-up on-device test reported no audible dropouts. The log showed
no late submitted AAC batches, gaps or overlaps. The fix is retained
unchanged while the diagnostics are made optional.


## Follow-up: bounded preparation ahead of the renderer

A different 360p VP9 video still produced audible glitches despite zero
late batches, gaps or overlaps. The five noted events coincided with AAC
fragment transitions; nearby submission lead was 132.6, 127.1, 142.9,
286.3 and 101.3 ms. Several hundred seconds were already cached; decoder
load was very low. A positive PTS lead does not establish sufficient
internal audio-renderer headroom.

The old independent feeders were concurrent *within* a common prefix,
but the parser awaited both of them before reading the next fragment.
For libvpx VOD only, retain synchronous startup/seek preroll and the
existing validated common A/V frontier, then hand prepared compressed
prefixes to independent FIFO audio and video feeders. Two prefixes may
be outstanding (active plus one lookahead); the parser may prepare one
additional prefix while waiting for capacity. No additional downloads,
decoded-frame allocation, polling timer, changes to timestamps, or
changes to the network-cache target are introduced. A recovery cursor
moves only when both feeders complete a prefix. Parser failures drain
already validated work; a decoder failure/seek/stop cancels the scoped
task group, including suspended queue operations. EOS waits for both
feeders before draining the presentation clock. Native hardware and live
playback retain serial preparation.

Verbose Debug adds PREFIX-PREPARED and PREFIX-FEED messages and distinguishes
the audio and video prefix counters. Check that the next audio feed can
begin before the previous video feed ends, and that minSubmitLeadMs and
minAudioAheadMs no longer repeatedly approach 100–150 ms at AAC boundaries.
Late A/V counts missed enqueue deadlines, not playback glitches. The verbose
`RENDER` summary includes `lateVideo` (late visible frames in the interval).
