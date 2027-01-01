/**
 * "Discarded on this computer": what was taken out of the queue here, by whom and when. A note to read, never sent.
 * Kept on the device for each shop, the newest 20.
 */
const MOST = 20;
const keyOf = (tenantId) => `sm:discarded:${tenantId}`;

/** The newest first. */
export function discardNotes(tenantId) {
  if (!tenantId) return [];
  try {
    const kept = JSON.parse(localStorage.getItem(keyOf(tenantId)));
    return Array.isArray(kept) ? kept.filter((n) => n?.id && n.at) : [];
  } catch (err) {
    console.error('[discard] the notes could not be read:', err);
    return [];
  }
}

/** { opId, what: 'bill' | 'payment' | 'expense' | 'product' | 'change', id, name, amount, number, customer, code, by, at }. False when the device would not keep it. */
export function keepDiscardNote(tenantId, note) {
  try {
    localStorage.setItem(keyOf(tenantId), JSON.stringify([note, ...discardNotes(tenantId)].slice(0, MOST)));
    return true;
  } catch (err) {
    console.error('[discard] the note could not be kept:', err);
    return false;
  }
}
