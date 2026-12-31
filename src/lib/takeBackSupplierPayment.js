/**
 * Takes back a supplier payment that is not on the server: a refused one out of this computer's queue, or one that
 * left the queue and never arrived. Then its bill is due again and can be paid again.
 *
 * Never one that may be recorded or may still be on its way:
 *   · under the queue's own lock, so that no tab is sending it meanwhile
 *   · only while it still is refused, or still is gone
 *   · only after the server, asked just now for this payment id, does not have it
 *   · and it is out only when the queue, read again, does not have it
 *
 * { ok: true }, or { ok: false, why } with nothing changed that could be paid twice.
 */
import { removeOp } from './offline/outbox';
import { getSyncing, withSyncLock } from './offline/syncEngine';
import { changeNote } from './supplierPaymentJournal';
import { readOwnPayments, supplierPaymentsIn } from './waitingSupplierPayments';

const no = (why) => ({ ok: false, why });

export async function takeBackSupplierPayment(tenantId, id, askServer) {
  if (getSyncing()) return no('this computer is syncing now. Try again in a moment');
  const done = await withSyncLock(async () => {
    const now = async () => {
      const { ops, notes } = await readOwnPayments(tenantId);
      return { ops: ops.filter((op) => op.payload.p_id === id), w: supplierPaymentsIn(ops, notes).find((x) => x.id === id) };
    };
    const { ops, w } = await now();
    if (!w || !['refused', 'missing'].includes(w.state)) return no('it is not refused any more. Look at the payments again');
    const is = await askServer(w);
    if (!is) return no('the server could not be asked whether it has this payment. Connect to the internet and try again');
    if (is !== 'absent') return no('the server has this payment. The list is being read again');
    for (const op of ops) await removeOp(op.opId);
    if ((await now()).ops.length) return no('this computer could not take it out of the queue');
    await changeNote(id, { dropped: true });
    return { ok: true };
  });
  return done || no('this computer is syncing now. Try again in a moment');
}
