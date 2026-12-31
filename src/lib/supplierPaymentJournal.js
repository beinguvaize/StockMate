/**
 * The supplier payments this computer put in its queue, until the server is seen to have them.
 *
 * The queue forgets a payment the moment the server says yes. The saved lists may not have it yet, and then the bill
 * was due again on the next page or after a restart, and was paid twice. So each payment is noted here before it is
 * queued, and the note goes only when this device's own copy, read from the server, has the payment
 * (hooks/useWaitingSupplierPayments), or when the person says so. No timer, and not when a page closes.
 *
 * A database of its own, beside the queue's: the queue's is not ours to change, its `meta` store is emptied at a
 * sign-out, and localStorage is emptied by the error screen.
 *
 * One note: { id, tenantId, whole, supplierId, purchaseId, amount, method, date, at, queued, checked, dropped }
 *   queued   false until the queue has it
 *   checked  what the server said when asked for the id: { is: 'there' | 'deleted' | 'absent', of }.
 *            of: the try of the queue entry it was asked after, or 'left' once the entry had left the queue
 *   dropped  the person took it back. Kept for a while, so that a page open in another tab hears of it
 */
import { openDB } from 'idb';

const STORE = 'payments';
export const JOURNAL_CHANNEL = 'sm-supplier-payments';
const FORGET_DROPPED_MS = 30 * 24 * 3600_000;

let handle = null;
const open = () => {
  handle ||= openDB('stockmate-supplier-payments', 1, {
    upgrade(db) { db.createObjectStore(STORE, { keyPath: 'id' }).createIndex('by_tenant', 'tenantId'); },
    terminated() { handle = null; },
  }).catch((err) => { handle = null; throw err; });
  return handle;
};

function tellTabs() {
  try {
    const ch = new BroadcastChannel(JOURNAL_CHANNEL);
    ch.postMessage(1);
    ch.close();
  } catch (err) {
    console.warn('[supplier payment] other tabs could not be told:', err?.message || err);
  }
}

/** The note of a queue entry's payload. */
export const noteOf = (table, p, more) => ({
  id: p.p_id, tenantId: p.p_tenant_id, whole: table === 'settle_supplier_payment', supplierId: p.p_supplier_id,
  purchaseId: p.p_purchase_id || null, amount: Number(p.p_amount) || 0, method: p.p_method || null, date: p.p_date || null,
  at: Date.now(), queued: false, checked: null, ...more,
});

/** These throw when the device cannot store or read it. */
export async function writeNote(note) {
  await (await open()).put(STORE, note);
  tellTabs();
}

/** Only changes a note that is there. */
export async function changeNote(id, change) {
  const tx = (await open()).transaction(STORE, 'readwrite');
  const was = await tx.store.get(id);
  if (was) await tx.store.put({ ...was, ...change });
  await tx.done;
  if (was) tellTabs();
}

export async function forgetNote(id) {
  await (await open()).delete(STORE, id);
  tellTabs();
}

/** This shop's, oldest first. */
export async function readNotes(tenantId) {
  const db = await open();
  const all = await db.getAllFromIndex(STORE, 'by_tenant', tenantId);
  const old = all.filter((n) => (n.dropped || n.checked?.is === 'deleted') && Date.now() - n.at > FORGET_DROPPED_MS);
  for (const n of old) await db.delete(STORE, n.id);
  return all.filter((n) => !old.includes(n)).sort((a, b) => a.at - b.at);
}
