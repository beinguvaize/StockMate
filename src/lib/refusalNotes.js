import { allOps } from './offline/outbox';
import { onSyncCycle } from './offline/syncEngine';
import { localFirstEnabled, onLocalFirstChange } from './offline/mode';
import { refusedPayments } from './refusedPayments';

/**
 * Which queued payments have been warned about (lib/refusedPayments), on this
 * device. The queue keeps only what the last try said, so a busy server after a
 * refusal wiped the refusal, and the warning went away with the payment still
 * not recorded. Ids only; one is dropped when its payment has left the queue.
 */
const KEY = 'refused_payment_ids';
let noted = null;   // also held here: storage can be blocked or full

const stored = () => {
  try { return JSON.parse(localStorage.getItem(KEY)) || []; } catch { return []; }
};

/** Note what these queued entries (the whole queue) warn of now; returns every id noted. */
export function noteRefusals(ops) {
  const before = new Set([...(noted || []), ...stored()]);
  const now = [...refusedPayments(ops, before).values()].flat().map((p) => p.opId);
  // An unreadable queue comes back empty too: forget nothing on that.
  noted = new Set(ops.length ? now : before);
  if (noted.size !== before.size || now.some((id) => !before.has(id))) {
    try { localStorage.setItem(KEY, JSON.stringify([...noted])); } catch (err) { console.warn('[refusals] not kept past this page:', err); }
  }
  return noted;
}

/**
 * Note after every sync, whichever page is open; and once at the start, for a
 * refusal the app was closed on before it was noted: the first try after opening
 * can meet a busy server. The shop is known a moment after the page opens, and
 * only then is the queue in use, so that moment counts as a start too.
 * Returns the stop.
 */
export function watchRefusals() {
  const note = async () => { if (localFirstEnabled()) noteRefusals(await allOps()); };
  const stops = [onSyncCycle(note), onLocalFirstChange(note)];
  note();
  return () => stops.forEach((stop) => stop());
}
