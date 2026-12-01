# Continuing across pages while Apple Music is playing

Builds 58/47 group writes within the current page. The next page still starts at the end of the current batch and requires the original page in the foreground. This document proposes the work needed to let Apple Music cross a page boundary after the app is suspended.

## What can be proved

Today `MusicSession.appendTail` saves the intended range, calls the system player, checks the current occurrence and saves how many songs it submitted. Apple Music does not expose the full upcoming queue or an append receipt to this app. If the process dies between the append call and the final save, the same current song, index and playback position are possible whether or not Apple Music received the append. Trying the append again can duplicate an entire page. Treat that state as uncertain until a later observation proves progress or the listener explicitly restores the queue.

The current journal holds a playing batch and an optional replacement. A replacement can fail and leave the playing batch intact. A successor already appended to the same native queue needs a separate record because replacing the current batch would lose the index and ownership evidence for the song still playing.

## What an append return can tell us

The system player’s `append` call returns without a delivery receipt. The shared lock orders the two apps’ requests, and a stable current song identifies the part of the queue that is already playing. Neither observation proves when Apple Music applies an appended tail. In a simulated delayed delivery, the app recorded four submitted songs and released the writer while only one song was visible and three were still pending. A later matching recording at its expected native index can prove progress to that occurrence. Retrying the append from the same observation could duplicate songs.

## Proposed journal and write sequence

1. Migrate the validated version 2 journal on its next successful atomic save. Map its current checkpoint to the first page with the existing native offset. Preserve pending replacement, uncertain append, Clear intent, ownership and all cursor and retry fields. Preserve the existing legacy import path. A failed migration must leave the original file usable.
2. Keep the current page and at most one staged successor. Give each page its own revision, collection anchor, selected occurrence, submitted range, source ordinals and retry map. Keep the native queue owner and its generation across both pages. Check the existing limit of 50 captured rows plus up to 10 valid retries independently for each page. Keep the 512 KiB journal limit. If the staged page cannot be persisted, finish the current page using its existing end behavior.
3. With at least two submitted songs still to play, capture the next page from the original foreground document. Verify the anchor and captured order, warm the first five to ten rows, and stop speculative work on throttle, navigation or a new selection. Keep album edition evidence for the whole captured page. Prepare the first contiguous resolved prefix in source order, including recorded skips. Verify shared ownership, generation, visit and current native occurrence immediately before changing Apple Music. Private signing keeps explicit Continue.
4. Serialize the intended native range and its absolute starting index before appending. Let the existing single writer append it once. Record a successful return and stable reading. Apple Music can play the submitted prefix after suspension. Record the successor as current only once the native index and recording ID identify an occurrence in that range. An ID shared by both pages cannot identify the boundary alone.
5. After restart, reconcile the absolute native index with the recorded ranges. When an append is uncertain, a later unambiguous occurrence inside it can prove which part played. An ambiguous reading cannot authorize another append. Keep enough bounded identity for Previous and Clear while an older range is addressable. A jump outside the retained window must give the listener an explicit Restore choice. Restore rebuilds a bounded queue from the confirmed page and occurrence and records a fresh offset.
6. Clear cancels page matching and freezes ownership evidence for the current range, successor and any pending replacement. Change the current Clear validator deliberately before allowing that extra state. It currently permits at most two identities of at most 60 IDs. Use bounded per-page identities with their native offsets and recheck the owner at the final native write. A foreign queue or an unprovable range must survive Clear. A new user selection invalidates outstanding work before its replacement begins.

## Recovery at a page boundary

On restart, read the shared owner and operation fence before promoting either page. The first stable report may already identify a successor song. Check its absolute queue index and catalogue ID against the staged range under the same owner and fence. A confirmed occurrence there can settle the interrupted append and advance the journal without reissuing it. A different owner, a conflicting index or an outstanding native callback leaves the range uncertain. Explicit Restore remains available under the existing takeover rules.

After promotion, retain the preceding page’s absolute range and ordered recording IDs alongside the current page so Previous can cross back, including when both pages contain the same recording. Before staging a third page, reserve space for these identities within the journal limit. If a previous range must be evicted, movement into it disables automatic writes until the user restores a known occurrence.

At suspension, save how far matching and native submission actually reached. Apple Music can finish a confirmed prefix. If the successor is only partly resolved, keep the unresolved source ordinals for a foreground resume after rechecking ownership and the collection. If nothing was submitted, let the current queue finish. If submission was interrupted, wait for evidence or explicit Restore before issuing another append.

Private signing provides no common ownership fence. Two apps can queue the same recording at the same native index and playback position. Those observations alone leave ownership ambiguous even when stable. Preserve playback in that case and require the listener to explicitly take over before a destructive Clear.

## Acceptance on an iPhone

| Scenario | Required observation |
|---|---|
| Append before end | Start an album or playlist longer than 50 rows. Include a repeated recording at the boundary and an unreadable first successor row. While at least two submitted songs remain, record the native append and both page ranges. Lock the phone after the append. The last old song and first playable new song must finish and start in order without a restart or duplicate. |
| Restart mid-chain | Terminate and relaunch before the append call, after the call but before its durable acknowledgement, and after promotion. Verify the persisted page, native index and next occurrence. An uncertain call must never be issued twice. Make the first post-crash reading a successor occurrence. Exercise Previous across the retained boundary and then outside it. |
| Restore | Relaunch partway through the successor. Restore from the confirmed occurrence, including when both pages contain the same recording. Verify the first ID, ordinal, native offset and following order. Repeat with an old version 2 journal and a pending suffix. |
| Clear | Clear while preparing, during an uncertain append and after promotion. Repeat after the companion app starts a different queue in both shared and private signing modes. Give the companion the same recording, native index and position. Verify playback survives ambiguous ownership. |
| New selection | Select a new song while preparing the successor, while waiting for the writer, and just before the native append. Repeat with a same-page reload and a route change followed by Back. Verify the old task never mutates the new queue. |
| Throttle | Return HTTP 429 or a 503 with Retry-After before the first match and again after a prefix is ready. Verify the embargo across both selection and warm-up, a visible wait, and correct playback of songs already submitted. Suspend with only a partial prefix submitted. Resume once and verify the remaining ordinals. |

For the delayed-append device check, use two queues with distinct songs. Switch to the companion app and replace the queue immediately after the first app logs `append_returned`, while its original song is still current. Inspect Music’s Up Next and play through the second queue. An old-only song appearing there is a failure. Repeat in both directions, with the first queue playing and paused, and with the first app backgrounded after submission. Record the native queue and timestamps. This measures device behavior under those conditions.

Measure time to first play, time between the last old and first new song, and how far ahead of the boundary Apple Music received the prefix. Repeat with the phone locked and after the app is terminated. The available background playback is bounded by the songs Apple Music actually received. Capturing another page still requires access to that provider's WebView.
