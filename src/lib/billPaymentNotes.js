/**
 * Payments on one supplier bill line that were sent and have no plain yes yet.
 *
 * Kept on the device, one entry per shop and payment, and written BEFORE the
 * payment is sent: a reload, another tab, or the page opened again still knows of
 * it (hooks/usePayCheck). Holds the payment's id, the bill line's id, the amount, the time
 * and a state; no names. lib/unsurePayments does the same for client payments.
 *
 *   sent      on its way, or the page went away before the answer
 *   lost      the answer was lost
 *   refused   the server said no; kept until the bill was read again
 *   missing   lost, and the bill was read since: not there. It may still arrive.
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
  const { id, line, amount, at, state } = note;
  const kept = { id, line, amount, at, state };
  try {
    window.localStorage.setItem(key, JSON.stringify(kept));
    unstored.delete(key);
  } catch (err) {
    console.error('[payments] a bill payment is remembered by this tab only:', err);
    unstored.set(key, kept);
  }
}

export function dropNote(tenantId, id) {
  const key = keyOf(tenantId, id);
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
      // A payment that was looked for and not there does not arrive a day later.
      if (!note?.id || !note.line || ageOf(note) > KEEP_MS || (note.state === 'missing' && isOldNote(note))) window.localStorage.removeItem(key);
      else if (!found.has(key)) found.set(key, note);
    }
  } catch (err) { console.error('[payments] could not read the bill payments without an answer:', err); }
  return [...found.values()];
}

/** The state of a note that is still there. One that another tab settled does not come back. */
export function markNote(tenantId, id, state) {
  const note = notesOf(tenantId).find((n) => n.id === id);
  if (note) keepNote(tenantId, { ...note, state });
}

/** Another tab wrote (note) or settled (null) one of this shop's notes. Returns the way to stop listening. */
export function onNote(tenantId, tell) {
  const heard = (e) => {
    if (!e.key?.startsWith(keyOf(tenantId, ''))) return;
    let note = null;
    try { note = e.newValue && JSON.parse(e.newValue); } catch { /* as settled */ }
    tell(note);
  };
  window.addEventListener?.('storage', heard);
  return () => window.removeEventListener?.('storage', heard);
}

/** Signing out: nothing of this login's payments stays on the device. */
export function clearAllNotes() {
  unstored.clear();
  try { for (const key of keysOf(PREFIX)) window.localStorage.removeItem(key); }
  catch (err) { console.error('[payments] could not clear the bill payments:', err); }
}
