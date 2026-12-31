/**
 * A payment that names a bill waits until that bill has left this device's
 * outbox (lib/returnWaitsForBill): the EXISTING sync is asked to send it, and
 * the payment goes after. Nothing here changes the queue, the sync or what is
 * queued.
 *
 * The desktop does not wait: usePeople.recordClientPayment puts the payment in
 * the same outbox, behind the bill. A shop that does not bill on the device
 * has nothing waiting.
 *
 * Resolves null (send it), or the plain "still being saved" error.
 */
import { localFirstEnabled, isElectron } from './offline/mode';
import { allOps } from './offline/outbox';
import { waitForQueuedSale, isBillInOutbox, billWaitingError } from './returnWaitsForBill';

export async function billSentFirst(saleId) {
  if (isElectron() || !localFirstEnabled()) return null;
  const wait = await waitForQueuedSale(saleId, {
    readOps: allOps,
    flush: async () => (await import('./offline/syncEngine.js')).syncNow(),
    online: () => !(typeof navigator !== 'undefined' && navigator.onLine === false),
  }, { queued: isBillInOutbox, label: 'payment in' });
  return wait.ok ? null : billWaitingError(null, wait.reason);
}
