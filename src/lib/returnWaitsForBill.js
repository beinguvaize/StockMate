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
export async function waitForQueuedSale(saleId, deps) {
  const {
    readOps, flush, online = () => true, sleep = defaultSleep, now = () => Date.now(),
    maxWaitMs = BILL_WAIT_MS, pollMs = POLL_MS,
  } = deps;
  if (!saleId) return { ok: true, waited: false };
  if (!isSaleQueued(await readOps(), saleId)) return { ok: true, waited: false };
  if (!online()) return { ok: false, reason: 'offline' };

  // Fire the existing flush; a failure is the sync's own to log.
  Promise.resolve().then(flush).catch((err) => {
    console.warn('[returns] sync for a waiting bill failed:', err);
  });

  const until = now() + maxWaitMs;
  while (now() < until) {
    await sleep(pollMs);
    if (!isSaleQueued(await readOps(), saleId)) return { ok: true, waited: true };
    if (!online()) return { ok: false, reason: 'offline' };
  }
  return { ok: false, reason: 'timeout' };
}

/**
 * Send a return only once its bill is on the server.
 *
 * deps: { localCopy, ...waitForQueuedSale deps }
 *   localCopy  this install keeps bills on the device (else there is no
 *              outbox and nothing to wait for)
 * send(): resolves { data, error } (restRpc).
 *
 * Resolves send()'s result, or { error: billWaitingError } when the bill
 * could not be uploaded (send() is then NOT called) or the server refused
 * the return for a missing bill.
 */
export async function sendReturnAfterBill(deps, saleId, send) {
  if (saleId && deps.localCopy) {
    const wait = await waitForQueuedSale(saleId, deps);
    if (!wait.ok) {
      console.warn(`[returns] bill ${saleId} is still in the outbox (${wait.reason}); the return was not sent.`);
      return { data: null, error: billWaitingError(null, wait.reason) };
    }
  }
  const res = await send();
  if (res?.error && isSaleMissingError(res.error)) {
    // The real reason stays in the log and on `cause`.
    console.error('[returns] process_sales_return refused: the bill is not on the server yet:', res.error);
    return { ...res, error: billWaitingError(res.error, 'server') };
  }
  return res;
}
