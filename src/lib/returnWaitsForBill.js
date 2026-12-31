/**
 * A return waits for its bill.
 * ==========================================================================
 *
 * On a shop that bills on the device (web local-first, desktop), a bill sits
 * in the outbox as a queued process_sale until the sync sends it. A return on
 * that bill sent straight away reaches the server BEFORE the bill does, and
 * process_sales_return is refused by sales_returns_sale_id_fkey ("Key
 * (sale_id)=(...) is not present in table sales") -- which the person saw as
 * raw database text.
 *
 * So, before the return is sent:
 *   · the bill is not in the outbox: send as before;
 *   · it is, and the browser is online: ask the EXISTING sync to send it
 *     (syncNow) and watch the outbox until the bill's op is gone, for a short
 *     bounded time; then send the return;
 *   · offline, or still there after the wait: do not send; the person reads
 *     "This bill is still being saved. Try again in a moment."
 * The outbox, the queue path and the sync engine are only CALLED here.
 *
 * Safety net: if the server still answers with that foreign-key refusal, the
 * same plain words are shown. Nothing was written (the RPC is one
 * transaction), so "Not saved" is the truth; the real error is logged and
 * kept on `cause`.
 *
 * The same gap held for every other write that names a bill: delete
 * (delete_sale), edit (edit_sale), a payment on the bill (settle_sale_payment)
 * and turning it into a GST invoice (convert_sale_to_invoice). They go through
 * sendAfterBill, which waits for EVERYTHING the outbox holds for the bill (its
 * follow-up updates too) and maps the server's "Sale ... not found" refusal.
 * A bill that is still only in the outbox is never cancelled locally: it is
 * uploaded, then deleted, so the queue is never rewritten.
 */

export const BILL_STILL_SAVING = 'This bill is still being saved. Try again in a moment.';
export const BILL_WAITING_CODE = 'BILL_NOT_UPLOADED';

/** How long a return waits for its bill to upload before giving up. */
export const BILL_WAIT_MS = 10000;
const POLL_MS = 300;

/** The error a screen shows for a bill that is not on the server yet. */
export function billWaitingError(cause = null, reason = 'server') {
  const err = new Error(BILL_STILL_SAVING);
  err.code = BILL_WAITING_CODE;
  err.reason = reason;
  if (cause) err.cause = cause;
  return err;
}

export const isBillWaitingError = (err) => !!err && err.code === BILL_WAITING_CODE;

/** The server refused the return because its bill is not in `sales` (yet). */
export function isSaleMissingError(err) {
  if (!err || typeof err !== 'object') return false;
  if (String(err.code || '') !== '23503') return false;
  const text = `${err.message || ''} ${err.details || ''} ${err.constraint || ''}`;
  return text.includes('sales_returns_sale_id_fkey');
}

/** Is this bill waiting in the outbox as a queued process_sale? */
export const isSaleQueued = (ops, saleId) => !!saleId && (ops || []).some(
  (op) => op?.table === 'process_sale' && op?.payload?.p_id === saleId,
);

/**
 * Is anything for this bill still in the outbox: the queued process_sale, its
 * follow-up `sales` updates (discount, amount received), or an op naming the
 * bill (a queued edit_sale, a payment on it)?
 *
 * An edit or a delete waits for ALL of them, not only process_sale: a queued
 * follow-up update that lands after the edit would put the old discount back.
 */
export const isBillInOutbox = (ops, saleId) => !!saleId && (ops || []).some((op) => {
  const p = op?.payload || {};
  if (op?.table === 'process_sale') return p.p_id === saleId;
  if (op?.table === 'sales') return p.id === saleId;
  return p.p_id === saleId || p.p_sale_id === saleId;
});

/**
 * The server refused because the bill is not in `sales` for this shop:
 * delete_sale and settle_sale_payment ("Sale % not found for tenant %"),
 * edit_sale ("Sale % not found"), dispatch_sale ("Sale not found: %").
 * Only that refusal: every other message stays the server's own.
 */
export function isSaleNotFoundError(err) {
  if (!err || typeof err !== 'object') return false;
  const msg = String(err.message || '').trim();
  return /^Sale \S+ not found( for tenant \S*)?$/.test(msg) || /^Sale not found: \S+$/.test(msg);
}

const defaultSleep = (ms) => new Promise((r) => setTimeout(r, ms));

/**
 * Wait until the bill `saleId` has left the outbox.
 *
 * deps: { readOps, flush, online, sleep?, now?, maxWaitMs?, pollMs? }
 *   readOps()  the outbox's ops (outbox.allOps)
 *   flush()    the existing sync (syncEngine.syncNow); not awaited to the end
 *              -- its pull can take long, and the bill's op is removed as
 *              soon as it is sent
 *   online()   false when the browser says it is offline
 *
 * Resolves { ok: true, waited } or { ok: false, reason: 'offline' | 'timeout' }.
 */
export async function waitForQueuedSale(saleId, deps, { queued = isSaleQueued, label = 'returns' } = {}) {
  const {
    readOps, flush, online = () => true, sleep = defaultSleep, now = () => Date.now(),
    maxWaitMs = BILL_WAIT_MS, pollMs = POLL_MS,
  } = deps;
  if (!saleId) return { ok: true, waited: false };
  if (!queued(await readOps(), saleId)) return { ok: true, waited: false };
  if (!online()) return { ok: false, reason: 'offline' };

  // Fire the existing flush; a failure is the sync's own to log.
  Promise.resolve().then(flush).catch((err) => {
    console.warn(`[${label}] sync for a waiting bill failed:`, err);
  });

  const until = now() + maxWaitMs;
  while (now() < until) {
    await sleep(pollMs);
    if (!queued(await readOps(), saleId)) return { ok: true, waited: true };
    if (!online()) return { ok: false, reason: 'offline' };
  }
  return { ok: false, reason: 'timeout' };
}

/**
 * Send a write on a bill only once the bill is on the server.
 *
 * deps: { localCopy, ...waitForQueuedSale deps }
 *   localCopy  this install keeps bills on the device (else there is no
 *              outbox and nothing to wait for)
 * send(): resolves { data, error } (restRpc). It may throw; that is the
 *         caller's to handle, as before.
 * opts:
 *   rpc        the function's name, for the log
 *   label      log prefix
 *   queued     (ops, saleId) => bool: what counts as "still in the outbox"
 *   isMissing  (error) => bool: the server's refusal for a bill it does not
 *              have; mapped to the plain words, the real error logged and
 *              kept on `cause`
 *   mapMissing false: leave that refusal as the server said it (the bill is
 *              not known on this device, so "still being saved" may be false)
 *
 * Resolves send()'s result, or { error: billWaitingError } when the bill
 * could not be uploaded (send() is then NOT called) or the server refused
 * for a missing bill.
 */
export async function sendAfterBill(deps, saleId, send, {
  rpc = 'write', label = 'sales', queued = isBillInOutbox, isMissing = isSaleNotFoundError, mapMissing = true,
} = {}) {
  if (saleId && deps.localCopy) {
    const wait = await waitForQueuedSale(saleId, deps, { queued, label });
    if (!wait.ok) {
      console.warn(`[${label}] bill ${saleId} is still in the outbox (${wait.reason}); ${rpc} was not sent.`);
      return { data: null, error: billWaitingError(null, wait.reason) };
    }
  }
  const res = await send();
  if (mapMissing && res?.error && isMissing(res.error)) {
    // The real reason stays in the log and on `cause`.
    console.error(`[${label}] ${rpc} refused: the bill is not on the server yet:`, res.error);
    return { ...res, error: billWaitingError(res.error, 'server') };
  }
  return res;
}

/**
 * Send a return only once its bill is on the server (PR 359): waits for the
 * queued process_sale only, and maps the sales_returns_sale_id_fkey refusal.
 */
export const sendReturnAfterBill = (deps, saleId, send) => sendAfterBill(deps, saleId, send, {
  rpc: 'process_sales_return', label: 'returns', queued: isSaleQueued, isMissing: isSaleMissingError,
});
