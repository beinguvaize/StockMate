/**
 * Supplier payments that were sent and have no plain yes yet: on one bill line (hooks/usePayCheck),
 * or to the whole supplier (hooks/useSupplierPayCheck).
 *
 * Kept on the device, one entry per shop and payment, and written BEFORE the
 * payment is sent: a reload, another tab, or the page opened again still knows of
 * it. Holds the payment's id, the bill line's id or, for a whole supplier, the supplier's id,
 * the amount, the time, a state, and by which method and date it was tried (`ways`); no names. Which of the two it is, is the field that holds it
 * (`line` or `supplier`, never both). lib/unsurePayments does the same for client payments.
 *
 * Unlike those, these stay when someone signs out: a shop computer is shared, and the
 * next person at it must find the payment held too. Another shop never reads them, and
 * they age out by themselves.
 *
 *   sent      on its way, or the page went away before the answer
 *   lost      the answer was lost
 *   refused   the server said no; kept until the bill was read again
 *   missing   lost, and looked up since: not there. It may still arrive. Looked up again before the next
 *             payment; not there more than a day after it was sent: it does not arrive any more, and is forgotten.
 */
const PREFIX = 'sm:bill-payment:';
const MINUTE = 60_000;
/** Sent so short a time ago that its answer may still come. */
export const ANSWER_MS = MINUTE / 2;
/** After this a note holds no bill any more. It is still looked up before a payment. */
export const HOLD_MS = 24 * 60 * MINUTE;
/** After this it is gone. */
const KEEP_MS = 30 * HOLD_MS;

const keyOf = (tenantId, id) => `${PREFIX}${tenantId}:${id}`;
// Only what the device refused to store (storage blocked or full): this tab still knows it.
const unstored = new Map();
// A clock set back must not make a note live for ever.
const ageOf = (note) => Math.abs(Date.now() - Number(note.at)) || 0;
export const isOldNote = (note) => ageOf(note) > HOLD_MS;
export const mayBeAnswered = (note) => note.state === 'sent' && ageOf(note) < ANSWER_MS;

export function keepNote(tenantId, note) {
  const key = keyOf(tenantId, note.id);
  const { id, line, supplier, amount, at, state, ways } = note;
  const kept = { id, ...(line ? { line } : { supplier }), amount, at, state, ...(ways?.length ? { ways } : {}) };
  try {
    window.localStorage.setItem(key, JSON.stringify(kept));
    unstored.delete(key);
  } catch (err) {
    console.error('[payments] a bill payment is remembered by this tab only:', err);
    unstored.set(key, kept);
  }
}

// Notices that say that a payment is still open: taken off the screen once it is settled.
const told = new Map();   // payment's key -> what takes its notices away
/** This notice speaks of these payments. */
export function noticeOf(tenantId, ids, takeAway) {
  for (const id of ids) {
    const key = keyOf(tenantId, id);
    told.set(key, [...(told.get(key) || []), takeAway]);
  }
}
const settled = (key) => {
  const list = told.get(key) || [];
  told.delete(key);
  for (const takeAway of list) takeAway();
};

export function dropNote(tenantId, id) {
  const key = keyOf(tenantId, id);
  settled(key);
  unstored.delete(key);
  try { window.localStorage.removeItem(key); }
  catch (err) { console.error('[payments] could not clear a bill payment:', err); }
}

function keysOf(prefix) {
  const store = window.localStorage;
  return Array.from({ length: store.length }, (_, i) => store.key(i)).filter((key) => key?.startsWith(prefix));
}

/** This shop's notes. Read from the device each time: another tab may have added or settled one. */
export function notesOf(tenantId) {
  const prefix = keyOf(tenantId, '');
  const found = new Map([...unstored].filter(([key]) => key.startsWith(prefix)));
  try {
    for (const key of keysOf(prefix)) {
      let note = null;
      try { note = JSON.parse(window.localStorage.getItem(key)); } catch { /* not ours to read: dropped below */ }
      if (!note?.id || !note.line === !note.supplier || ageOf(note) > KEEP_MS) window.localStorage.removeItem(key);
      else if (!found.has(key)) found.set(key, note);
    }
  } catch (err) { console.error('[payments] could not read the bill payments without an answer:', err); }
  return [...found.values()];
}

/** The state of a note that is still there. One that another tab settled does not come back. */
export function markNote(tenantId, id, state, more = {}) {
  const note = notesOf(tenantId).find((n) => n.id === id);
  if (note) keepNote(tenantId, { ...note, state, ...more });
}

/** Another tab wrote (note) or settled (null) one of this shop's notes. Returns the way to stop listening. */
export function onNote(tenantId, tell) {
  const heard = (e) => {
    if (!e.key?.startsWith(keyOf(tenantId, ''))) return;
    let note = null;
    try { note = e.newValue && JSON.parse(e.newValue); } catch { /* as settled */ }
    if (!note) settled(e.key);
    tell(note);
  };
  window.addEventListener?.('storage', heard);
  return () => window.removeEventListener?.('storage', heard);
}
