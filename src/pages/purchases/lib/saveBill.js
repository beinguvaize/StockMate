/**
 * Saving a bill, one line after another: each line is a purchases row of its
 * own. When the server refuses one line, the others are saved and stay saved.
 * So every line answers for itself, and Save again must leave a saved line
 * alone and send an unanswered one exactly as it went out, with the same id:
 * the server then either saves it now or says that the id is already there.
 *
 *   'saved'    on the server, or waiting in this computer's queue
 *   'unsure'   no clear answer: may be saved
 *   'refused'  not saved
 */
import { mayHaveCommitted, withStatus } from '../../../lib/serverReach';
import { sameIdOutcome } from '../../../lib/sameIdResend';
import { withTimeLimit } from '../../../lib/writeOutcome';

const paise = (n) => Math.round(n * 100) / 100;

/**
 * One payload for each item. A part payment has to be spread across the
 * lines: fill them in order until the money runs out, rather than pro-rating.
 * It keeps every figure a whole rupee and leaves a clear boundary between what
 * is settled and what is not.
 *
 * kept: the payloads of this bill's lines that are saved or unanswered. They
 * have taken their share of the money, and they decided whether the bill is
 * part-paid; the lines after them follow.
 */
export function billPayloads({ header, items, kept = [], base = {}, newId }) {
  const paidNow = parseFloat(header.paid_now);
  const billTotal = items.reduce((s, i) => s + (Number(i.total_amount) || 0), 0);
  const partial = kept.length
    ? kept.some((p) => p.paid_amount !== undefined)
    : Number.isFinite(paidNow) && paidNow > 0 && paidNow < billTotal - 0.005;
  let paidLeft = partial ? Math.max(0, paise((paidNow || 0) - kept.reduce((s, p) => s + (Number(p.paid_amount) || 0), 0))) : 0;

  return items.map((item) => {
    // Blank field: the payment type decides.
    let linePaid;
    if (partial) {
      linePaid = Math.min(paidLeft, Number(item.total_amount) || 0);
      paidLeft = paise(paidLeft - linePaid);
    }
    return {
      ...base,
      id: newId(),
      linked_product_id: item.linked_product_id,
      supplier_id:       header.supplier_id,
      quantity:          item.quantity,
      unit_cost:         item.unit_price,
      total_amount:      item.total_amount,
      // Part-paid means credit terms with money down. Marking it CASH would
      // keep it out of payables and out of reach of the supplier's Pay flow.
      payment_type:      partial ? 'CREDIT' : header.payment_type,
      paid_amount:       linePaid,
      date:              header.date,
      notes:             header.notes,
      bill_no:           header.bill_no || null,
      locationId:        header.location_id || null,
      // The line's GST (computePurchaseLineTax). Sent only when the
      // database stores it; see usePurchases.taxColumns.
      taxParams:         item.taxParams || undefined,
      // Price choice + round off (20270163); dropped by usePurchases
      // unless the server has it.
      billGst:           item.billGst || undefined,
    };
  });
}

/** Is the row there? null: could not be read. */
async function rowThere(client, id) {
  try {
    const { data, error } = await withTimeLimit(client.from('purchases').select('id').eq('id', id).maybeSingle());
    return error ? null : !!data;
  } catch { return null; }
}

/**
 * again: this payload was sent before and had no clear answer. A refusal now
 * says nothing about that first try, so the row itself is looked up.
 */
export async function saveLine(payload, { add, client, again = false }) {
  let res;
  // Thrown: nothing is known about it.
  try { res = await add(payload); } catch (error) { return { state: 'unsure', error }; }
  const { error, queued } = res || {};
  if (!error) return { state: 'saved', queued: !!queued };
  const own = await withTimeLimit(sameIdOutcome(error, { table: 'purchases', id: payload.id, client })).catch(() => 'unknown');
  if (own === 'saved') return { state: 'saved' };
  if (own === 'unknown' || mayHaveCommitted(error)) return { state: 'unsure', error };
  if (again) {
    const there = await rowThere(client, payload.id);
    if (there) return { state: 'saved' };
    if (there === null) return { state: 'unsure', error };
  }
  return { state: 'refused', error };
}

/**
 * Put a line saved on its own into the bill it was added to. null, or why not.
 * bill_id is a grouping column, not a figure: until it is written the line
 * stands on the Purchases list under its own heading.
 */
export async function joinBill(client, { id, billId, tenantId }) {
  try {
    const { error, count } = withStatus(await withTimeLimit(client.from('purchases')
      .update({ bill_id: billId }, { count: 'exact' }).eq('id', id).eq('tenant_id', tenantId)));
    if (error) return new Error(error.message || String(error));
    return count === 0 ? new Error('the line was not found on the server') : null;
  } catch (error) { return error instanceof Error ? error : new Error(String(error)); }
}
