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
import { isOwnKeyDuplicate, sameIdOutcome } from '../../../lib/sameIdResend';
import { withTimeLimit } from '../../../lib/writeOutcome';
import { isCreditType, newSupplierPaymentId } from '../../../lib/bills';
import { allocatePayment } from './register';

const paise = (n) => Math.round(n * 100) / 100;

/**
 * One payload for each item. A part payment has to be spread across the
 * lines: fill them in order until the money runs out, rather than pro-rating.
 * It keeps every figure a whole rupee and leaves a clear boundary between what
 * is settled and what is not.
 *
 * kept: the payloads of this bill's lines that are saved or unanswered. They
 * have taken their share of the money; the lines after them get what is left
 * of "Paid now", and go as credit when that does not cover them.
 */
export function billPayloads({ header, items, kept = [], base = {}, newId }) {
  const paidNow = parseFloat(header.paid_now);
  const billTotal = items.reduce((s, i) => s + (Number(i.total_amount) || 0), 0);
  const typed = Number.isFinite(paidNow) && paidNow > 0;
  const left = typed ? Math.max(0, paise(paidNow - billMoney(kept).paid)) : 0;
  // On a credit bill the server takes a line without an amount as not paid, so
  // the typed money is always sent there, also when it is the whole bill.
  const partial = (typed && (isCreditType(header.payment_type) || left < billTotal - 0.005))
    || kept.some((p) => p.paid_amount !== undefined);
  let paidLeft = partial ? left : 0;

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

/** What a saved line has paid: process_purchase's own rule. */
const paidOn = (p) => Number(p.paid_amount ?? (isCreditType(p.payment_type) ? 0 : p.total_amount)) || 0;

/** The lines' total, what is paid on them, and what the supplier is owed. */
export function billMoney(payloads) {
  const total = paise(payloads.reduce((s, p) => s + (Number(p.total_amount) || 0), 0));
  const paid = paise(payloads.reduce((s, p) => s + paidOn(p), 0));
  return { total, paid, owed: paise(total - paid) };
}

/**
 * The money of "Paid now" that no saved line has taken, line by line. A bill
 * saved in parts can end with some: the refused line that had a share of it was
 * taken off or made smaller. It is recorded as a payment on the lines that
 * still owe, never more than they owe.
 */
export function unplacedPayment(payloads, header) {
  const typed = parseFloat(header.paid_now);
  if (!(typed > 0)) return [];
  return allocatePayment(
    payloads.map((p) => ({ id: p.id, total_amount: p.total_amount, paid_amount: paidOn(p) })),
    typed - billMoney(payloads).paid,
  );
}

/**
 * What the last Save does with that money: the form says it before the press, and
 * the page does it. In a browser it is not recorded when an item of the bill was
 * waiting on this computer: the payment would reach the server before the item.
 * The desktop app puts it in the queue behind the item, so there it is recorded.
 *
 * waited: an item was in this computer's queue, before this Save or by it.
 */
export function restOfPaidNow(payloads, header, { waited, desktop }) {
  const slices = unplacedPayment(payloads, header);
  const amount = paise(slices.reduce((t, x) => t + x.amount, 0));
  return { slices, amount, recorded: desktop || !waited };
}

/**
 * Record those slices, one payment for each line. ids (a Map the page keeps): the
 * same money of the same line keeps its payment id, so sent again it is the same
 * payment to the server, not a second one. Stops at the first that fails.
 *
 * A refusal is not taken on its word: our own payment may be what stands in the way,
 * sent before without an answer, or by one request that reached the server twice (it
 * then says that the id is taken, or that the bill owes less). The payment is looked
 * up, and what counts as paid is the amount found there, not the one asked for; the
 * rest goes as its own payment.
 *
 * paid: what is recorded, { purchaseId, amount } each; the form keeps it (addPaid).
 */
export async function payRest(slices, { payloads, ids, pay, client }) {
  const paid = [];
  for (const { purchaseId, amount } of slices) {
    let before = paidOn(payloads.find((p) => p.id === purchaseId) || {});
    let left = amount;
    while (left > 0.005) {
      const slot = `${purchaseId}|${before}`;
      const again = ids.has(slot);
      if (!again) ids.set(slot, newSupplierPaymentId());
      const attemptId = ids.get(slot);
      const { error } = await pay({ purchaseId, amount: left, attemptId }).catch((err) => ({ error: err })) || {};
      let got = left;
      if (error) {
        if (!again && mayHaveCommitted(error)) return { paid, error };
        const there = await paymentThere(client, attemptId, purchaseId);
        // not read: a refusal proves nothing then, whatever its words are
        if (there === null) return { paid, error: mayHaveCommitted(error) ? error : new Error(PAYMENT_NOT_READ) };
        const taken = isOwnKeyDuplicate(error, 'supplier_payments');
        if (!there.amount) {
          if (taken || there.used) ids.delete(slot);   // that id is used up: the next try takes a new one
          return { paid, error: taken ? new Error(there.deleted ? PAYMENT_DELETED : PAYMENT_ID_TAKEN) : error };
        }
        got = there.amount;
      }
      paid.push({ purchaseId, amount: got });
      before = paise(before + got);
      left = paise(left - got);
    }
  }
  return { paid, error: null };
}

// "timed out" makes it unconfirmed for the screen (serverReach): it may have been recorded.
const PAYMENT_NOT_READ = 'looking the payment up timed out';
const PAYMENT_DELETED = 'it was recorded once and has been deleted since. Open the bill and record it there.';
const PAYMENT_ID_TAKEN = 'the server has another payment under the same number. Open the bill and record it there.';

/**
 * This payment on the server, looked up by its id. null: it could not be read.
 *   amount   its money; 0 when it is not there, was deleted, or is a payment of another bill
 *   deleted  it was on this bill and has been deleted since
 *   used     the id stands for a payment that does not count here
 */
export async function paymentThere(client, id, purchaseId) {
  try {
    const { data, error } = await withTimeLimit(client.from('supplier_payments').select('id, amount, purchase_id, deleted_at').eq('id', id).maybeSingle());
    if (error) return null;
    const ours = !!data && data.purchase_id === purchaseId;
    const amount = (ours && !data.deleted_at && Number(data.amount)) || 0;
    return { amount, deleted: ours && !!data.deleted_at, used: !!data && !amount };
  } catch { return null; }
}

/** A saved line, with the payment recorded on it after it was saved. */
export function addPaid(payload, paid = []) {
  const more = paid.filter((x) => x.purchaseId === payload.id).reduce((t, x) => t + x.amount, 0);
  return more > 0 ? { ...payload, paid_amount: paise(paidOn(payload) + more) } : payload;
}

/**
 * The server puts a new row on a bill of the same supplier, date and payment
 * type only within ten minutes. A line sent later is put on the first one's, as
 * Edit bill does for an added line. Cash and credit lines are two bills, each
 * with a first line of its own. bill_id only groups the rows: no figure.
 */
export async function joinFirstBill(lines, ctx) {
  for (const credit of [false, true]) {
    const error = await joinOne(lines.filter((p) => isCreditType(p.payment_type) === credit), ctx);
    if (error) return error;
  }
  return null;
}

async function joinOne([first, ...mine], { client, tenantId }) {
  if (!mine.length) return null;
  try {
    const { data, error } = await withTimeLimit(client.from('purchases').select('id, bill_id').in('id', [first.id, ...mine.map((p) => p.id)]));
    if (error) return error;
    const billOf = new Map((data || []).map((r) => [r.id, r.bill_id]));
    const billId = billOf.get(first.id);
    if (!billId) return null;   // still waiting in this computer's queue
    for (const p of mine) {
      if (!billOf.has(p.id) || billOf.get(p.id) === billId) continue;
      const { error: joinErr } = await withTimeLimit(client.from('purchases')
        .update({ bill_id: billId }).eq('id', p.id).eq('tenant_id', tenantId));
      if (joinErr) return joinErr;
    }
    return null;
  } catch (error) { return error; }
}

/** Is the row there? null: could not be read. */
async function rowThere(client, id) {
  try {
    const { data, error } = await withTimeLimit(client.from('purchases').select('id').eq('id', id).maybeSingle());
    return error ? null : !!data;
  } catch { return null; }
}

/**
 * Which of these lines, left waiting on this computer, the server has by now: their
 * ids. Asked for a few seconds at most; not read: none, and they count as waiting.
 */
export async function arrivedLines(client, payloads) {
  if (!payloads.length) return [];
  try {
    const { data, error } = await withTimeLimit(client.from('purchases').select('id, bill_id').in('id', payloads.map((p) => p.id)), 4000);
    return error ? [] : (data || []).map((r) => r.id);
  } catch { return []; }
}

/**
 * A refusal is never taken on its word: an earlier try of this payload may have
 * been saved without its answer arriving, so the row itself is looked up. If it
 * cannot be read, the line stays unconfirmed and goes out again as it is.
 */
export async function saveLine(payload, { add, client }) {
  let res;
  // Thrown: nothing is known about it.
  try { res = await add(payload); } catch (error) { return { state: 'unsure', error }; }
  const { error, queued } = res || {};
  if (!error) return { state: 'saved', queued: !!queued };
  const own = await withTimeLimit(sameIdOutcome(error, { table: 'purchases', id: payload.id, client })).catch(() => 'unknown');
  if (own === 'saved') return { state: 'saved' };
  if (own === 'unknown' || mayHaveCommitted(error)) return { state: 'unsure', error };
  const there = await rowThere(client, payload.id);
  if (there) return { state: 'saved' };
  return { state: there === null ? 'unsure' : 'refused', error };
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
