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

## Correlated HTTP and server trace (TypeType Server 1.20.x)

No server patch, restart, or Go migration is necessary. Kotlin TypeType Server 1.20.0
already supports the \`X-Playback-Trace-ID\` request header and logs relevant events.

The **Debug** client attaches a fresh random UUID to each confirmed playback
session POST and emits:

- \`TypeType SABR SESSION POST phase=begin traceId=... positionMs=...\`
- \`TypeType SABR SESSION HTTP traceId=... attempt=1 status=200 durationMs=...\`
- \`TypeType SABR SESSION POST phase=done traceId=... elapsedMs=... ready=...\`

Failures are logged as \`phase=failed\` without error messages or response
bodies. A transport retry or authentication refresh is shown as a new HTTP
attempt with the same trace ID. An *outer* retry by the controller invokes
a fresh session POST, with its own trace ID. Compare timestamps of
\`phase=failed\` and the next \`phase=begin\` to find retry gaps.

The server uses the same ID in \`playback_trace\` events:

| Event | Meaning |
| --- | --- |
| \`sabr_info\` | Internal SABR information resolution, including upstream waits |
| \`sabr_session_prepare\` | Session preparation, including initialization preloading |
| \`http_complete\` | Entire server-side request duration and HTTP status |

Collect the **server** journal, not the tvOS app journal. For example, inside
the Debian/systemd-nspawn TypeType server container, if its service logs to
journald:

\`\`\`sh
journalctl --no-pager -o cat --since "2026-11-30 17:00:00" | grep 'playback_trace'
\`\`\`

Replace the timestamp with the actual test start, or narrow with
\`journalctl -u YOUR_TYPETYPE_SERVER_UNIT\` if known. If the deployment
logs elsewhere, read that log source. If no trace appears, check the deployed
server version, INFO logging and whether the reverse proxy passes the header.

For diagnosis, compare **durations for matching trace IDs**, not server/client
wall-clock timestamps. The server stage times are only part of its total HTTP
duration; the client's HTTP duration additionally includes network/proxy and
device scheduling. No credentials, video URLs or SABR session tokens are
recorded in these new client logs.

**Test only four starts**: two unplayed VODs, then two partly watched VOD
resumes, keeping codec, server and account unchanged. Send both the complete
tvOS console log and the matching server \`playback_trace\` lines.

Performance: all new client logging is Debug-only, runs only for confirmed
session POSTs, sends one correlation header and makes no additional HTTP
requests. Ordinary playback, retries, focus and renderer behavior are unchanged.