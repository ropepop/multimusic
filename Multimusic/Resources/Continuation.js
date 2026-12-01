// Runs in the same isolated WebKit world as the provider adapter.
window.MultimusicBatches = function (trackFromRow, rowID, send, requestID, onCapture) {
  let cursor = null, pageVisit = null, tap = null, awaitingVisit = false;
  const depart = () => { cursor = null; tap = null; awaitingVisit = true; };
  const clear = () => { cursor = null; };
  for (const event of ["popstate", "hashchange", "pagehide", "multimusic-history-change"]) window.addEventListener(event, depart);
  window.navigation?.addEventListener("currententrychange", event => {
    if (event.from?.url !== location.href) depart();
  });

  function select(commandId) {
    tap = { commandId, href: location.href, visit: pageVisit, awaitingVisit, entry: window.navigation?.currentEntry?.id };
    return pageVisit;
  }

  function confirmSelection(commandId, href, visit) {
    if (!tap || tap.commandId !== commandId || tap.href !== href || href !== location.href ||
        tap.entry !== window.navigation?.currentEntry?.id || (tap.visit !== visit && !tap.awaitingVisit)) return false;
    tap.visit = visit;
    if (visit !== pageVisit || !awaitingVisit) tap.awaitingVisit = false;
    if (cursor?.batchID === commandId) cursor.pageVisit = visit;
    return true;
  }

  function capture(rows, start, belongs = () => true) {
    const tracks = [], indices = [];
    let omitted = 0;
    for (let i = start; i < rows.length && i < start + 50; i++) {
      if (!belongs(rows[i])) break;
      const track = trackFromRow(rows[i]);
      if (track) {
        tracks.push(track);
        indices.push(i);
      } else omitted++;
    }
    return { tracks, indices, omitted };
  }

  function remember(batchID, context, batch, rows, readRows, belongs, declaredCount, prior) {
    const index = batch.indices.at(-1);
    const first = prior?.first ?? batch.indices[0];
    const history = prior?.history || [];
    const ids = new Map(batch.indices.map((index, offset) => [index, batch.tracks[offset].id]));
    for (let i = first + history.length; i <= index; i++) {
      history.push({ id: ids.get(i) ?? rowID(rows[i]), node: new WeakRef(rows[i]) });
    }
    cursor = { batchID, pageVisit, pageURL: location.href, context, first, history, next: index + 1, index, afterID: batch.tracks.at(-1).id,
      readRows, belongs, declaredCount, attempts: 0, retryAt: 0 };
    onCapture?.(batchID, batch.indices.map((i, offset) => ({ row: rows[i], index: i, id: batch.tracks[offset].id })));
  }

  function offer(snapshot) {
    if (snapshot.pageURL && snapshot.pageURL !== location.href) return;
    if (typeof snapshot.pageVisit === "string" && snapshot.pageVisit !== pageVisit) {
      // A fresh tap may reach native before its visit reaches this document.
      if (cursor && tap?.commandId === cursor.batchID && tap.awaitingVisit) cursor.pageVisit = snapshot.pageVisit;
      else if (cursor?.pageVisit !== snapshot.pageVisit) clear();
      pageVisit = snapshot.pageVisit;
      awaitingVisit = false;
    }
    const c = cursor;
    if (c && c.pageURL !== location.href) { clear(); return; }
    if (!c || c.batchID !== snapshot.continuationBatch || c.afterID !== snapshot.continueAfter ||
        document.visibilityState === "hidden" || performance.now() < c.retryAt) return;
    const rows = c.readRows();
    if (!rows?.length) return;
    if (!rows[c.index]) return;
    const start = c.next;
    if (start >= 10000) return;
    const batch = capture(rows, start, c.belongs);
    if (!batch.tracks.length) {
      c.retryAt = performance.now() + 750;
      if (batch.omitted === 50 && start + 50 < rows.length) {
        c.next += 50;
        return;
      }
      const tail = rows.at(-1);
      if (c.belongs && !c.belongs(tail)) return;
      const rect = tail.getBoundingClientRect();
      if (c.declaredCount && rows.length >= c.declaredCount || c.attempts >= 4) {
        c.retryAt = performance.now() + 5000;
        c.next = c.index + 1;
      }
      else if (start + batch.omitted === rows.length && rect.bottom > 0 && rect.top < window.innerHeight) {
        tail.scrollIntoView?.({ block: "nearest" });
        c.attempts++;
      }
      return;
    }
    // A stationary anchor alone cannot detect exchanges across the boundary.
    if (!rows[c.index] || c.history.some(({ id, node }, offset) => {
      const row = rows[c.first + offset], original = node.deref();
      return (original?.isConnected && original !== row) || rowID(row) !== id || (c.belongs && !c.belongs(row));
    }) || trackFromRow(rows[c.index])?.id !== c.afterID) return;
    // Recheck skipped windows before delivery in case a placeholder changed while the page was loading.
    for (let i = c.index + 1; i < start; i++) {
      if (c.belongs && !c.belongs(rows[i])) return;
      if (trackFromRow(rows[i])) { c.next = i; return offer(snapshot); }
    }
    const ordinal = batch.indices[0];
    if (ordinal >= 10000) return;
    const context = { ...c.context, selectedSourceID: batch.tracks[0].id, selectedOrdinal: ordinal };
    const commandId = requestID();
    const capped = rows.length - start > 50 || (c.declaredCount > rows.length && batch.tracks.length + batch.omitted === 50);
    if (send({ type: "continuation", pageURL: location.href, pageVisit: c.pageVisit, continuationBatch: c.batchID, afterSourceID: c.afterID, commandId,
      tracks: batch.tracks, omitted: batch.omitted, context, capped }) === false) return;
    remember(commandId, context, batch, rows, c.readRows, c.belongs, c.declaredCount, c);
  }

  return { capture, remember, offer, clear, select, confirmSelection, get pageVisit() { return pageVisit; } };
};
