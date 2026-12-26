# Temporary VP9/audio dropout diagnostic branch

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

    ./scripts/build-tvos.sh Debug install console

No extra launch arguments or app settings are required. The diagnostic
branch automatically enables the existing 100 ms renderer probe
(two-second summaries) for both native and integrated libvpx video.
The high-frequency startup display probe remains opt-in.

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
No stream, renderer, sample, clock, buffer, recovery or decoder policies are
changed. The new measurements are compiled out of Release; Debug adds
modest clock/PTS observations per audio batch, the existing polling task
and bounded logs. Do not retain diagnostic defaults in main without review.
