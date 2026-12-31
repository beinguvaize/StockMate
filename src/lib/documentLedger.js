/**
 * Who posts the money for the document builder (pages/documents).
 * ==========================================================================
 *
 * The database does, through post_sale_to_ledger on public.sales
 * (20261007_the_triggers_that_post_money.sql):
 *
 *  · a SALES INVOICE saved by process_sale with money paid is posted IN on
 *    insert, for the paid amount, on the account of its payment method.
 *  · a PAYMENT IN goes through settle_client_payment, the server function
 *    Collect Payment calls (usePeople.recordClientPayment), naming the party's
 *    oldest open bill. It makes ONE receipt with the chosen method and date,
 *    puts it on that bill first, then on their other open bills oldest first,
 *    and keeps what is left as an advance. post_client_payment_to_ledger posts
 *    the receipt.
 *
 * The builder used to post both again from the browser (addTxn), so every
 * paid invoice and every payment in sat in Cash & Bank twice. A payment in on
 * a cash, UPI or bank bill then went through settle_sale_payment with no
 * method and no date: it was booked on the bill's own method, today, and cut
 * off at the bill's balance while the page said the whole amount was recorded.
 *
 * The trigger posts no money on a CREDIT sale at insert, so a sales invoice on
 * Credit must not claim money received now (it would reach no account at all):
 * creditInvoiceTakesMoney refuses it. The browser writes no ledger or balance
 * row for a payment in at all.
 */

import { countsAsSale } from './daySales';

/**
 * A party's bills a payment in can go on, oldest first. A voided or deleted
 * bill owes nothing: money put on it would be in Cash & Bank and off the
 * client's account.
 */
export const openBillsOf = (sales, partyId) => (sales || [])
  .filter((s) => (s.shopId ?? s.shop_id ?? s.clientId) === partyId && countsAsSale(s)
    && Math.max(0, (Number(s.totalAmount) || 0) - (Number(s.paidAmount) || 0)) > 0.5)
  .sort((a, b) => new Date(a.date) - new Date(b.date));

/**
 * Was the bill open on screen voided or deleted since, on another device? A
 * bill no longer loaded is not known here; the server has the last word.
 */
export const voidedMeanwhile = (sales, bill) => {
  const now = (sales || []).find((s) => s.id === bill?.id);
  return !!now && !countsAsSale(now);
};

export const CREDIT_INVOICE_PAID_MSG =
  'A credit sale is not paid now. Untick Mark paid and leave Amount received empty, or choose Cash, Bank or UPI.';

/** A Credit invoice that says money was received: refused before saving. */
export const creditInvoiceTakesMoney = ({ payMethod, paidNow }) =>
  String(payMethod || '').toUpperCase() === 'CREDIT' && Number(paidNow) > 0;

/**
 * Why a payment in must NOT be sent to settle_client_payment, or null.
 *
 * settle_client_payment files the receipt under p_client_id, and matches a
 * sale by "shopId" (the column process_sale, the phone and van sales write
 * the client into). The builder finds the open sale with a looser test
 * (shopId ?? shop_id ?? clientId), under which a party with no id matches a
 * walk-in sale (undefined === undefined). So the RPC is only called when the
 * party has a real id and the sale's own shopId is that same id.
 */
export const CLIENT_SETTLEMENT_NO_CLIENT_MSG =
  'Choose a saved client to record a payment against a bill. This party has no client record.';
export const CLIENT_SETTLEMENT_MISMATCH_MSG =
  'This bill is not filed under this client, so the payment cannot be matched to it. Record it from the client\'s account page instead.';

export const clientSettlementBlocker = (party, sale) => {
  const pid = party?.id == null ? '' : String(party.id).trim();
  if (!pid || party?.manual) return CLIENT_SETTLEMENT_NO_CLIENT_MSG;
  const sid = sale?.shopId ?? sale?.shop_id;
  if (sid == null || String(sid).trim() !== pid) return CLIENT_SETTLEMENT_MISMATCH_MSG;
  return null;
};

/**
 * What to say once a payment in is saved. The server's answer names the bills
 * the money went on; when it is not all on the oldest open bill, the message
 * says where each part went, so no rupee is called recorded on a bill it is
 * not on. `answer` is missing for an earlier try that had saved.
 */
export const paymentInSavedText = (amount, saleId, answer, money) => {
  const said = `Payment of ${money(amount)} recorded`;
  if (!Array.isArray(answer?.on_bills)) return said;
  const on = answer.on_bills.map((b) => ({ id: b.sale_id, amount: Number(b.amount) || 0 }));
  const others = on.filter((b) => b.id !== saleId);
  const first = on.filter((b) => b.id === saleId).reduce((s, b) => s + b.amount, 0);
  const rest = others.reduce((s, b) => s + b.amount, 0);
  const advance = Number(answer.unallocated) || 0;
  if (!others.length && !(advance > 0)) return said;
  return `${said}: ${[
    first > 0 && `${money(first)} on the oldest open bill`,
    rest > 0 && `${money(rest)} on ${others.length} other ${others.length === 1 ? 'bill' : 'bills'}`,
    advance > 0 && `${money(advance)} kept as an advance`,
  ].filter(Boolean).join(', ')}`;
};
