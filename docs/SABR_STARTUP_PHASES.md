# SABR startup phase diagnostics (tvOS)

Branch: `diagnostics/sabr-startup-phases-20261130` (forked from `main`).

## Goal

Identify the dominant delay from **SABR bootstrap -> playback session -> first media -> native renderer**.
This branch does **not** contain the older Early SABR Bootstrap experiment. No playback,
transport, seek, codec, buffering or caching behavior has been changed.

## Short test

1. On Mac: `git fetch && git switch diagnostics/sabr-startup-phases-20261130 && git pull && xcodegen generate`.
2. Install Debug app and attach console: `./scripts/build-tvos.sh Debug clean install console`.
3. With the same server and quality, start **one new/unwatched YouTube VOD twice**
   and **one partially watched VOD twice**. Exit the player between trials.
4. Save the `TypeType SABR STARTUP` console lines and surrounding SABR entries.
   Keep the optional `typetype.sabrVerboseDiagnostics` diagnostics **off**.

## How to read the single Debug startup summary

Times are elapsed milliseconds from the player's controller start, **not**
the remote Play key or a guaranteed first visible frame. `-1` means missing.

- `positionMs`: requested/resolved playback position, allowing new versus resumed tests to be separated
- `bootstrapRequestMs` -> `bootstrapMs`: time waiting for bootstrap
- `sessionRequestMs` -> `sessionMs`: session POST round-trip, including retries
- `windowRequestMs` -> `windowReadyMs`: first window request with its polling/prefetch
- `windowDequeuedMs`: first window received by the decoder mailbox
- `audioInitMs` / `videoInitMs`: codec initialization segment available
- `audioBytesMs` / `videoBytesMs`: compressed bytes available to decoder
  (possibly from disk cache; **not** precise upstream network-arrival timestamps)
- `audioDecodedMs` / `videoDecodedMs`: first compressed sample buffers successfully parsed
- `audioFeedMs` / `videoFeedMs`: renderer enqueue attempt begins
- `audioQueuedMs` / `videoQueuedMs`: first samples enqueued, after readiness waiting
- `clockMs`: synchronized playback clock started; `displayReadyMs` requires optional probe

Do not sum stages that overlap through separate producer and consumer tasks.
A long `sessionMs-sessionRequestMs` points to the total HTTP round-trip, which
includes server-side processing and network time; it does not prove which is
responsible without TypeType server telemetry. A long `windowReadyMs-windowRequestMs`
points to SABR window preparation. A large media-bytes/decode gap suggests
fetch/cache, parsing or renderer bottlenecks.

There is one summary per completed Debug playback start. No additional network
requests, timers, high-frequency probes or frame polling. No URL, token or session ID
is written in the summary.
