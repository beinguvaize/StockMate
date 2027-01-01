/**
 * Sends one queued entry again, now. Under the queue's own lock and on the entry as it is then: one that another tab
 * sent or discarded meanwhile is not sent a second time.
 *
 * { sent: true } | { sent: false, why }
 */
import { bumpAttempts, getActiveOwner, opBelongsTo, readAllOpsStrict, removeOp } from './offline/outbox';
import { getSyncing, mustMatchRow, rowsToCome, withSyncLock } from './offline/syncEngine';
import { classifyError } from './errorCodes';
import { isTransportFailure, withTimeLimit } from './writeOutcome';
import { SENDING_NOW } from './discardRefused';

const not = (why) => ({ sent: false, why });

async function send(client, op, ops) {
  const { table, type, payload } = op;
  const call = type === 'rpc' ? client.rpc(table, payload)
    : type === 'insert' ? client.from(table).insert(payload)
      : type === 'update' ? client.from(table).update(payload).eq('id', payload.id).select('id')
        : client.from(table).update({ deleted_at: new Date().toISOString() }).eq('id', payload.id);
  const { data, error } = await withTimeLimit(call);
  if (error) throw error;
  if (type === 'update' && !data?.length && mustMatchRow(op, rowsToCome(ops))) throw new Error('There is no matching record on the server yet. The entry is kept');
}

export async function retryOne(opId, { client }) {
  if (getSyncing()) return not(SENDING_NOW);
  try {
    const done = await withSyncLock(async () => {
      const ops = (await readAllOpsStrict()).filter((o) => opBelongsTo(o, getActiveOwner()));
      const op = ops.find((o) => o.opId === opId);
      if (!op) return not('it is not in the list any more. It may have been sent from another tab');
      try {
        await send(client, op, ops);
      } catch (err) {
        console.warn(`[retry] ${op.type} ${op.table} did not go:`, err);
        // As the sync keeps it: no answer, and it waits (it may be saved); a refusal stays refused, with the new reason.
        const lost = isTransportFailure(err);
        const words = String(err?.message || err);
        await bumpAttempts(opId, lost ? { lastError: words, status: 'PENDING' } : { lastError: words, lastCode: classifyError(err).code });
        return not(lost ? 'the server did not answer. It waits, and is sent again by itself' : words);
      }
      await removeOp(opId);
      return { sent: true };
    });
    return done || not(SENDING_NOW);
  } catch (err) {
    console.error('[retry] stopped:', err);
    return not(err?.message || String(err));
  }
}
