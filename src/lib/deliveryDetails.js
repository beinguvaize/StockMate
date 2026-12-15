/**
 * Delivery details on the invoice of a bill just placed.
 * ==========================================================================
 *
 * A delivery bill of a named client gets its invoice from process_sale
 * ('INV-' || sale id); the sales page then writes the delivery details
 * (address, zone, date, notes, fee) onto THAT row (useSales
 * updateInvoiceDelivery), so a delivery stays one invoice.
 *
 * The fault: on a shop that saves bills on the device (web local-first,
 * desktop) the bill is first a queued process_sale in the outbox. The PATCH
 * went out at once, matched no invoice (the bill, and so its invoice, was not
 * on the server yet) and PostgREST answers a PATCH that matched nothing with
 * 204, a success. Nobody was told; the details were gone.
 *
 * Now:
 *   · the write waits for the bill to leave the outbox, through the EXISTING
 *     sync (returnWaitsForBill.sendAfterBill, as returns, edits and payments
 *     do); if it cannot (offline, or still there after the bounded wait) it
 *     is not sent and the person reads "This bill is still being saved. Try
 *     again in a moment.";
 *   · a PATCH that changed no row is a failure, said and logged;
 *   · a transport failure may have committed (writeOutcome): the words say
 *     so and never "Not saved";
 *   · what was typed is kept on this device (held) until a send succeeds, and
 *     the sales page offers Try again. Sending again is safe: it writes the
 *     same fields onto the same row.
 * The details never ride in the bill's queued payload: the saved payload, the
 * queue path and the sync engine are unchanged, only CALLED.
 */
import { sendAfterBill, isSaleQueued, isBillWaitingError, BILL_STILL_SAVING } from './returnWaitsForBill';
import { classifyWriteFailure } from './writeOutcome';

export const NO_ROW_CODE = 'NO_ROW_UPDATED';

/** The invoice columns the delivery details go to, from the sale as placed. */
export function deliveryFieldsOf(saleData = {}) {
  return {
    delivery_required: true,
    delivery_status:   'PENDING',
    delivery_address:  saleData.deliveryAddress || null,
    delivery_zone:     saleData.deliveryZone    || null,
    delivery_date:     saleData.deliveryDate    || null,
    delivery_notes:    saleData.deliveryNotes   || null,
    delivery_fee:      saleData.deliveryFee     || 0,
  };
}

/** restUpdate's answer for a PATCH that matched no row (expectRow). */
const isNoRowMessage = (err) => /^No matching row was updated/.test(String(err?.message || ''));

/**
 * Write the delivery details onto the bill's invoice, once the bill is on the
 * server.
 *
 * deps:
 *   billDeps   sendAfterBill's deps ({ localCopy, readOps, flush, online })
 *   patch      (invoiceId, fields) => { error }: a PATCH that reports a row
 *              that was not there (restUpdate with expectRow)
 * Resolves { success: true } or { error }: error.code 'BILL_NOT_UPLOADED'
 * (not sent), 'NO_ROW_UPDATED' (sent, no invoice to write to; the server's
 * text on `cause`), or the error as it came.
 */
export async function writeDeliveryDetails({ billDeps, patch }, { invoiceId, saleId, fields }) {
  const res = await sendAfterBill(billDeps, saleId, () => patch(invoiceId, fields), {
    rpc: 'delivery details', label: 'delivery', queued: isSaleQueued, mapMissing: false,
  });
  if (!res?.error) return { success: true };
  if (isNoRowMessage(res.error)) {
    const err = new Error('The bill\'s invoice was not found, so the delivery details were not written.');
    err.code = NO_ROW_CODE;
    err.cause = res.error;
    console.error(`[delivery] no invoice ${invoiceId} to write the delivery details to:`, res.error);
    return { error: err };
  }
  if (!isBillWaitingError(res.error)) console.error(`[delivery] writing delivery details to ${invoiceId} failed:`, res.error);
  return { error: res.error };
}

/** What the person reads when the delivery details did not go. */
export function deliveryFailureWords(error) {
  const kept = 'The delivery details are kept on this device: use Try again on Sales.';
  if (isBillWaitingError(error)) return `${BILL_STILL_SAVING} ${kept}`;
  if (error?.code === NO_ROW_CODE) return `Delivery details not saved: ${error.message} ${kept}`;
  const f = classifyWriteFailure(error, { noun: 'delivery update' });
  if (f.maySaved) return `${f.title}. It may have been saved. ${kept} (${f.detail})`;
  return `Delivery details not saved: ${f.detail} ${kept}`;
}

// ── kept on this device until they are sent ────────────────────────────────

const keyOf = (tenantId) => `held_delivery_details:${tenantId || 'none'}`;

/**
 * Delivery details waiting to be written, per shop, in `storage`
 * (localStorage), so a reload does not lose them. Each entry:
 * { invoiceId, saleId, fields, words, at }.
 */
export function heldDeliveryStore(storage, tenantId) {
  const read = () => {
    try {
      const v = JSON.parse(storage?.getItem(keyOf(tenantId)) || '[]');
      return Array.isArray(v) ? v.filter((e) => e && e.invoiceId && e.fields) : [];
    } catch { return []; }
  };
  const write = (list) => {
    try {
      if (list.length) storage?.setItem(keyOf(tenantId), JSON.stringify(list));
      else storage?.removeItem(keyOf(tenantId));
    } catch (err) {
      console.error('[delivery] could not keep the delivery details on this device:', err);
    }
  };
  return {
    list: read,
    hold(entry) {
      const list = read().filter((e) => e.invoiceId !== entry.invoiceId);
      list.push({ ...entry, at: entry.at || new Date().toISOString() });
      write(list);
      return list;
    },
    release(invoiceId) {
      const list = read().filter((e) => e.invoiceId !== invoiceId);
      write(list);
      return list;
    },
  };
}

/**
 * Keep the details, send them, and let go of them only when they were
 * written. On a failure the words are kept with them and handed to notify.
 *
 * deps: { update(invoiceId, fields, { saleId }), held (heldDeliveryStore), notify? }
 * Resolves { ok: true } or { ok: false, words, error }.
 */
export async function sendDeliveryDetails({ update, held, notify }, entry) {
  held.hold({ invoiceId: entry.invoiceId, saleId: entry.saleId || null, fields: entry.fields, words: entry.words || null });
  let res;
  try {
    res = await update(entry.invoiceId, entry.fields, { saleId: entry.saleId || null });
  } catch (err) {
    res = { error: err };
  }
  if (res?.error) {
    const words = deliveryFailureWords(res.error);
    held.hold({ invoiceId: entry.invoiceId, saleId: entry.saleId || null, fields: entry.fields, words });
    notify?.(words);
    return { ok: false, words, error: res.error };
  }
  held.release(entry.invoiceId);
  return { ok: true };
}
