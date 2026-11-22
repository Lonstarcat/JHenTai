# Archive transfer and resume

The downloader uses an already unlocked ZIP link. It starts with `Range: bytes=0-0`. If that returns a full ZIP, trusted EH/EX/H@H HTTPS endpoints can receive one upstream-style compatibility attempt: `HEAD` for the size and `Range: start-end` for the actual data. The legacy header is not forwarded to another host. The downloader does not automatically unlock or purchase an archive again.

- A valid `206` with a strong ETag uses the existing checkpoint format. If there is no ETag header at all, canonical `Last-Modified` and `Date` values can qualify for date-based `If-Range`: the server date must not be in the future and must be at least 60 seconds after the modification date. A weak, malformed or duplicated ETag never enables the date fallback.
- A strong ranged checkpoint requires the same final URL, total size and validator. Existing segment boundaries are reused if the worker count is adjusted. A supplied validator must not contradict the probe. Date-based checkpoints use a separate key; old `.jdtemp` files are never read or changed.
- The single-stream path, including a fresh `200` ZIP, saves partial data after a pause or interrupted connection. It can resume only from a matching `206` for the same task and URL with a matching total (when known) and matching overlap bytes. Without a strong validator, overlap comparison plus final ZIP validation reduces the risk of joining unrelated data; it is not cryptographic proof of identical files.
- A repeated `200` with a usable checkpoint pauses without appending or discarding it. Use Continue to retry or the notification's Re-Download action to explicitly start from zero. Only a validated ZIP is promoted to the final path.
- HTTP errors are not used for fallback. A rate-limited transfer pauses and keeps its usable checkpoint.

## Checking on a device

Use one thread and an already unlocked task. Start, let some bytes download, pause, restart the app and continue. In the download log, look for `Archive transfer: resumed` with `HTTP 206`, positive `restoredBytes` and nonzero `firstRangeStart`. Single-stream resume may request a small overlap for verification without writing it twice. Then confirm the ZIP unpacks and opens. For multiple segments, `restoredBytes` is the total saved across all segments, not a single HTTP offset.

`segmented` means a fresh range transfer, and `legacyRange` identifies a fresh single-stream transfer accepted with the upstream-style range header. `fullResponse`, `missingValidator`, `weakOrInvalidValidator` and `rangeNotHonored` identify other fresh single-stream transfers. `resumeBlocked` means saved bytes were not appended to. `checkpointComplete` still requires ZIP validation. `httpRejected` records an HTTP error. Diagnostics do not include signed URLs or header values.
