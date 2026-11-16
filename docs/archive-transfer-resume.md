# Archive transfer and resume

The downloader uses an already unlocked ZIP link. It probes with `Range: bytes=0-0` and does not automatically unlock or purchase an archive again.

- A valid `206` with a strong ETag uses the existing checkpoint format. If there is no ETag header at all, canonical `Last-Modified` and `Date` values can qualify for date-based `If-Range`: the server date must not be in the future and must be at least 60 seconds after the modification date. A weak, malformed or duplicated ETag never enables the date fallback.
- Resuming requires the same final URL, total size, validator and configured segment layout. Range responses must match the expected offsets and size. A supplied validator must not contradict the probe. Date-based checkpoints use a separate key; old `.jdtemp` files are never read or changed.
- A `200` ZIP response is written from byte zero to separate temporary storage. Without a usable validator, a single response is downloaded from byte zero even if the server supports Range. In either case an interrupted single-stream download cannot reuse those bytes. Only a verified ZIP can be promoted to the final path.
- HTTP errors are not used for fallback. A rate-limited transfer pauses and keeps its usable checkpoint.

## Checking on a device

Use one thread and an already unlocked task. Start, let some bytes download, pause, restart the app and continue without changing the thread setting. In the download log, look for `Archive transfer: resumed` with `restoredBytes` greater than zero and a nonzero `firstRangeStart` for the one-thread case. Then confirm the ZIP unpacks and opens. For multiple segments, `restoredBytes` is the total saved across all segments, not a single HTTP offset; `streams` is the planned number of remaining segment requests, not proof of peak simultaneous connections.

`segmented` means range transfer without a reused checkpoint. `fullResponse`, `missingValidator`, `weakOrInvalidValidator` and `rangeNotHonored` mean a fresh single-stream transfer. `checkpointComplete` means the saved bytes are already complete and still need ZIP validation. `httpRejected` records an HTTP error status. The diagnostic logs only the decision, validator type, response status and numeric counters; do not share signed ZIP URLs or account cookies.
