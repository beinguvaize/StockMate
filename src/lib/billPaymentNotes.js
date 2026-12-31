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

// Notices that say that a payment is still open. Each speaks of some payments; once one of them is
// settled it is taken off the screen, and written again for those that are left.
let notices = [];   // { tenantId, about, ids, lines, held, seen, onList, supplier, bill, instead, takeAway, again }
const outOfDate = (list) => {
  notices = notices.filter((n) => !list.includes(n));
  for (const n of list) n.takeAway();
};
/**
 * This notice speaks of these payments. again(notes): write it for the ones left; it calls
 * noticeOf itself. `about`: what it is about (a bill, a supplier): one notice at a time for each.
 * `lines`: it says that these bill lines wait to be read. It goes once one of them was read, on any page
 * or tab. held(): the page that said it still holds them.
 * `bill`, instead(note): when it goes because of another tab, or a page that was left, something is said
 * in its place, once for each bill. note: the payment, or null when it is not known which.
 * `seen`: it only tells of these lines (or this supplier), and goes when one of them is read or paid, or is opened
 * while onList({ purchases, payments }) finds the payment on this tab's own list (hooks/useOpenedLines).
 * `supplier`: whose payment it was, for a page that shows all of that supplier's.
 */
export function noticeOf(tenantId, { ids = [], takeAway, about = null, again = null, lines = null, held = null, seen = null, onList = null, supplier = null, bill = null, instead = null }) {
  window.addEventListener?.('storage', elsewhere);   // also while no page with payments is open
  if (about) outOfDate(notices.filter((n) => n.tenantId === tenantId && n.about === about));
  notices = [...notices, { tenantId, about, ids, lines, held, seen, onList, supplier, bill, instead, takeAway, again }];
}
/** The notice that says that this bill line is being read again. It goes once the line was read (or its payment settled). */
export const beingRead = (line) => `read:${line}`;
export const wasRead = (tenantId, line) => outOfDate(notices.filter((n) => n.tenantId === tenantId && (n.lines || n.seen)?.includes(line)));
export const supplierKey = (supplierId) => `supplier:${supplierId}`;
/** The notices that only tell of these lines. One that says that a payment may still arrive is not among them. */
export const linesAbout = (tenantId, lines) => notices.filter((n) => n.tenantId === tenantId && !n.ids.length && n.seen?.some((id) => lines.includes(id)));
/** Those about this supplier, or about one of their bills. */
export const linesOfSupplier = (tenantId, supplierId) => notices.filter((n) => n.tenantId === tenantId && !n.ids.length && n.seen && n.supplier === supplierId);
/** The person paid these lines. */
export const wasSeen = (tenantId, lines) => outOfDate(linesAbout(tenantId, lines));
/** Of these notices, the ones whose payment is on the list now go. */
export const takeShown = (list, lists) => outOfDate(list.filter((n) => notices.includes(n) && n.onList?.(lists)));
/** The notices of lines that nothing holds any more: no page, and no payment that still has to be read (`without`: settled just now). */
function noLongerWaits(tenantId, without = null) {
  const waiting = notices.filter((n) => n.tenantId === tenantId && n.lines && !n.held?.());
  if (!waiting.length) return;
  const open = notesOf(tenantId).filter((note) => note.id !== without && note.state !== 'missing' && !isOldNote(note));
  outOfDate(waiting.filter((n) => !open.some((note) => n.lines.includes(note.line))));
}
/** change() takes notices away without a page that says what it read: say something in their place. */
const inTheirPlace = (change, note = null) => {
  const before = notices;
  change();
  const said = new Set();
  for (const n of before) {
    if (!n.instead || notices.includes(n) || said.has(n.bill)) continue;
    said.add(n.bill);
    n.instead(note && (n.ids.includes(note.id) || n.lines?.includes(note.line)) ? note : null);
  }
};
/** A page with payments opens: what was said on one that was left, and nothing holds any more. */
export const sweepNotices = (tenantId) => inTheirPlace(() => noLongerWaits(tenantId));
const parsed = (text) => { try { return JSON.parse(text) || null; } catch { return null; } };
const elsewhere = (e) => {
  for (const tenantId of new Set(notices.map((n) => n.tenantId))) {
    const prefix = keyOf(tenantId, '');
    if (!e.key?.startsWith(prefix)) continue;
    const note = parsed(e.newValue);
    if (note) inTheirPlace(() => noLongerWaits(tenantId), note);
    else inTheirPlace(() => settled(tenantId, e.key.slice(prefix.length)), { ...parsed(e.oldValue), id: e.key.slice(prefix.length), state: 'settled' });
  }
};
const settled = (tenantId, id) => {
  noLongerWaits(tenantId, id);
  const old = notices.filter((n) => n.tenantId === tenantId && n.ids.includes(id));
  if (!old.length) return;
  outOfDate(old);
  const open = notesOf(tenantId).filter((note) => note.id !== id);
  for (const n of old) {
    const left = open.filter((note) => n.ids.includes(note.id));
    if (left.length) n.again?.(left);
  }
};

export function dropNote(tenantId, id) {
  const key = keyOf(tenantId, id);
  settled(tenantId, id);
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
    elsewhere(e);
    tell(parsed(e.newValue));
  };
  window.addEventListener?.('storage', heard);
  return () => window.removeEventListener?.('storage', heard);
}
