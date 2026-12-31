/**
 * A client's statement: what they were billed, what they have paid, and the
 * running balance between the two.
 *
 * Lifted out of ClientSettlement.jsx unchanged. It was the last money view
 * whose arithmetic lived inside a component, which meant it could only be
 * checked by opening the page and looking — and the supplier side had already
 * shown what that costs: a double-credit there survived until a closing balance
 * visibly disagreed with what was owed.
 *
 * The rule that is easy to get wrong is crediting the same money twice. A
 * client's receipts arrive from two directions:
 *
 *   · client_payments — a receipt against the account
 *   · sales.paidAmount / invoices.paid_amount — money taken at the counter
 *
 * A CREDIT sale settled later is covered by a client_payments row, so its
 * paidAmount must NOT also be credited. A cash sale taken at the counter has no
 * receipt row, so it must be. Getting that backwards either doubles the credit
 * or leaves the statement showing a debt already settled.
 */

const num = (v) => Number(v || 0);

/** CREDIT_SALE -> "Credit sale", for a method the map does not name. */
const titleCase = (v) => String(v)
  .toLowerCase().replace(/_/g, ' ')
  .replace(/^./, (c) => c.toUpperCase());

/** A refund's method on the statement (Cash, UPI or Bank only). */
const REFUND_METHOD_LABEL = { CASH: 'Cash', UPI: 'UPI', BANK: 'Bank' };

export const METHOD_LABEL = {
  CASH: 'Cash', CARD: 'Card', UPI: 'UPI',
  BANK: 'Bank Transfer', CHEQUE: 'Cheque',
};

/**
 * The bills a receipt's money is on, as the server wrote them
 * (client_payments.allocated_to, [{sale_id, amount}]). [] for a receipt
 * recorded before every collection became a receipt (allocated_to null), or
 * one the server has not spread yet.
 */
export function allocationsOf(payment) {
  let raw = payment?.allocated_to;
  if (typeof raw === 'string') { try { raw = JSON.parse(raw); } catch { raw = null; } }
  if (!Array.isArray(raw)) return [];
  return raw
    .map((a) => ({ saleId: String(a?.sale_id ?? ''), amount: num(a?.amount) }))
    .filter((a) => a.saleId && a.amount > 0);
}

const amountText = (n) => `₹${Number(n || 0).toLocaleString('en-IN', { maximumFractionDigits: 2 })}`;

/**
 * " — Sale #12 ₹100 · Invoice #7 ₹50 · advance ₹20": where a receipt's money
 * went, for its statement row. '' for a receipt with no recorded spread.
 * `billName(saleId)` names a bill.
 */
export function receiptSpreadText(payment, billName) {
  if (payment?.allocated_to == null) return '';
  const bills = allocationsOf(payment);
  const onBills = bills.reduce((s, a) => s + a.amount, 0);
  const left = Math.round((num(payment?.amount) - onBills) * 100) / 100;
  const parts = bills.map((a) => `${billName(a.saleId)} ${amountText(a.amount)}`);
  if (left > 0) parts.push(`advance ${amountText(left)}`);
  return parts.length ? ` — ${parts.join(' · ')}` : '';
}

const upper = (v) => String(v || '').toUpperCase();

/**
 * Does the database count this bill in the client's balance? Not once it is
 * voided or deleted (_client_balance), nor when its UPI payment failed.
 */
export const isLiveBill = (sale) => !sale.voided_at && !sale.deleted_at
  && !['VOIDED', 'FAILED'].includes(upper(sale.paymentStatus));

/**
 * The invoices that still stand for a bill. Voiding a bill marks its invoice
 * CANCELLED; the bill itself decides when it is loaded, the invoice's own
 * status when it is too old to be. A live bill whose invoice was cancelled
 * then counts as a bill without one.
 */
export function liveInvoices(invoices = [], sales = []) {
  const gone = new Set((sales || []).filter((s) => !isLiveBill(s)).map((s) => String(s.id)));
  return (invoices || []).filter((inv) => !inv.deleted_at && upper(inv.status) !== 'CANCELLED' && !gone.has(String(inv.sale_id)));
}

/**
 * A bill settled at the counter: its invoice says PAID with nothing paid on it,
 * and the money is on the sale row.
 */
export const isSettledAtCounter = (inv) => upper(inv.payment_status) === 'PAID' && !(Number(inv.paid_amount) || 0);

/** What was taken for such a bill: what the sale holds, or the whole total when the sale is not loaded. */
export const counterPaid = (inv, sale) => Number(sale ? sale.paidAmount : inv.grand_total) || 0;

/** A client's own bills. Saved bills carry the client on `shopId`; `clientId` is what the till calls it. */
const billsOf = (sales, cid) => (sales || []).filter((s) => (String(s.shopId) === cid || String(s.clientId) === cid) && isLiveBill(s));

/** "Bills not fully paid": this client's live invoices and bills without one that still owe. */
export function unpaidBills({ client, sales = [], invoices = [] } = {}) {
  if (!client) return [];
  const cid = String(client.id);
  const mine = liveInvoices(invoices, sales).filter((inv) => String(inv.client_id) === cid);
  const invoiced = new Set(mine.map((inv) => inv.sale_id).filter(Boolean));
  return [
    ...mine.filter((inv) => inv.payment_status !== 'PAID'),
    ...billsOf(sales, cid).filter((s) => !invoiced.has(s.id) && ['PARTIAL', 'UNPAID', 'PENDING'].includes(upper(s.paymentStatus || s.status))),
  ];
}

/** Items arrive as a JSONB array or as a string of one. */
export function parseItems(v) {
  if (Array.isArray(v)) return v;
  if (typeof v === 'string') { try { return JSON.parse(v) || []; } catch { return []; } }
  return [];
}

/** When a row was made: a bill's own time (sold_at, a bill made offline on the phone), else when the server got it. */
const madeAt = (r) => r?.sold_at || r?.created_at || '';

/**
 * By the time a row was made, then its id. Each screen reads its rows in an order
 * of its own; entries of one day follow this one, so every statement of a customer
 * lists them alike.
 */
export const oldestFirst = (rows, at = madeAt) => {
  const key = (r) => `${at(r)} ${r?.id ?? ''}`;
  return [...(rows || [])].sort((a, b) => { const x = key(a); const y = key(b); return x < y ? -1 : x > y ? 1 : 0; });
};

/** Invoices by when their bill was made: the server makes the invoice when the bill reaches it. */
export const oldestInvoicesFirst = (invoices, sales) => {
  const billAt = new Map((sales || []).map((s) => [String(s.id), madeAt(s)]));
  return oldestFirst(invoices, (i) => billAt.get(String(i?.sale_id)) || madeAt(i));
};

/**
 * Rows for one client, oldest first, each carrying the balance after it.
 *
 * Returns [] when there is no client, which is what the page renders before
 * one is chosen.
 */
export function buildClientStatement({ client, includeSettled = false, ...read } = {}) {
  if (!client) return [];
  const sales = oldestFirst(read.sales);
  const allInvoices = oldestInvoicesFirst(read.invoices, sales);
  const paymentHistory = oldestFirst(read.paymentHistory);
  const saleReceipts = oldestFirst(read.saleReceipts);
  const salesReturns = oldestFirst(read.salesReturns);
  const refunds = oldestFirst(read.refunds);
  const rows = [];
  const cid = String(client.id);
  // Voided and deleted bills are not in the stored balance, so neither they
  // nor their invoices are rows here.
  const invoices = liveInvoices(allInvoices, sales);
  const myBills = billsOf(sales, cid);

  /**
   * Money taken against a sale, by the day it actually arrived.
   *
   * The statement used to credit a sale's whole paidAmount on the BILL's date.
   * That is wrong the moment any of it was collected later: a bill of
   * the 10th showed the whole 500 as paid on the 10th, though 100 of it was not
   * handed over until the end of the month. The ledger carries one row per payment event
   * with its own date (post_sale_to_ledger), so when those rows are supplied
   * they decide the dates.
   *
   * Optional on purpose: callers that have not fetched the ledger — and the
   * offline path — fall back to the single lump on the sale's date, which is
   * still right whenever nothing was collected late.
   */
  const receiptsBySale = new Map();
  for (const r of saleReceipts || []) {
    if (!r || String(r.ref_type || 'SALE').toUpperCase() !== 'SALE') continue;
    const key = String(r.ref_id ?? '');
    if (!key) continue;
    if (!receiptsBySale.has(key)) receiptsBySale.set(key, []);
    receiptsBySale.get(key).push(r);
  }

  /** Credit rows for one sale: per payment event when known, else one lump. */
  const creditRows = (saleId, fallbackAmount, fallbackDate, createdAt, label) => {
    const events = receiptsBySale.get(String(saleId));
    if (!events || !events.length) {
      return fallbackAmount > 0 ? [{
        id: `${saleId}-cash-credit`,
        date: fallbackDate, created_at: createdAt,
        description: label, debit: 0, credit: fallbackAmount, type: 'PAYMENT',
      }] : [];
    }
    return events
      .filter((e) => num(e.amount) !== 0)
      .map((e, i) => {
        // OUT on a sale takes money back off the bill (reverse_sale_collection,
        // 20270230): the client owes it again. It reads as a NEGATIVE in the
        // Received column, not as a bill: Billed stays what was bought and
        // Received is what was really kept, and both columns still tie to the
        // balance (balance = debit - credit).
        const out = String(e.direction || 'IN').toUpperCase() === 'OUT';
        const note = String(e.note || '');
        return {
          id: `${saleId}-rcpt-${e.id ?? i}`,
          date: String(e.date || fallbackDate).slice(0, 10),
          created_at: e.created_at || createdAt,
          // A later collection is a different event from money taken at the till,
          // and saying so is the point of dating it separately.
          // A collection recorded before every collection became a receipt
          // (20270132) lives on the bill itself, so it has no menu: say so.
          description: out
            ? `${label} — ${note === 'Collection reversed' ? 'collection reversed' : 'money taken back'}`
            : note.startsWith('Collection')
              ? `${label} — collected later (saved on the bill)`
              : label,
          debit: 0,
          credit: out ? -num(e.amount) : num(e.amount),
          type: 'PAYMENT',
          ...(out ? { reversal: true } : {}),
        };
      });
  };

  /**
   * Money a receipt put on a bill (20270132: every collection is one
   * client_payments row; the server writes the bills it went to into
   * allocated_to). That part of a bill's paidAmount is credited by the
   * receipt's own row, so a bill's own credit below must leave it out or the
   * same money is counted twice. Receipts recorded before then carry no
   * allocated_to and add nothing here.
   */
  const receiptPaidBySale = new Map();
  for (const p of paymentHistory || []) {
    for (const a of allocationsOf(p)) {
      receiptPaidBySale.set(a.saleId, (receiptPaidBySale.get(a.saleId) || 0) + a.amount);
    }
  }
  // Binary numbers can leave a hair above 0 where receipts paid all of it: that is
  // no payment. The phone has the same rule (statement_credits.dart ownPaid).
  const ownPaid = (saleId, paid) => {
    const own = paid - (receiptPaidBySale.get(String(saleId)) || 0);
    return own > 0.004 ? own : 0;
  };

  const saleMethodMap = {};
  const salePaidMap = {};
  (sales || []).forEach((s) => {
    saleMethodMap[s.id] = String(s.paymentMethod || '').toUpperCase();
    salePaidMap[s.id] = ownPaid(s.id, num(s.paidAmount));
  });

  // A sale covered by an invoice is billed by that invoice. Counting both
  // would charge the client twice for one delivery.
  const invoicedSaleIds = new Set(
    invoices
      .filter((inv) => String(inv.client_id) === cid)
      .map((inv) => inv.sale_id)
      .filter(Boolean)
  );

  // ── Credit POS sales with no invoice ──────────────────────────────────────
  myBills
    .filter((s) => upper(s.paymentMethod) === 'CREDIT')
    .filter((s) => !invoicedSaleIds.has(s.id))
    .forEach((s) => rows.push({
      id: s.id,
      date: s.date || s.created_at?.slice(0, 10),
      created_at: s.created_at,
      description: `Credit Sale #${String(s.id).split('-').pop()}`,
      debit: num(s.totalAmount),
      credit: 0,
      type: 'SALE',
      items: parseItems(s.items),
    }));

  // ── Invoices ──────────────────────────────────────────────────────────────
  // PAID with paid_amount 0 is a cash-at-POS sale settled at checkout: it never
  // entered the credit ledger, so it does not belong on the statement.
  invoices
    .filter((inv) => String(inv.client_id) === cid)
    // An invoice marked PAID with paid_amount 0 is a cash-at-POS sale settled
    // at checkout: the money sits on the SALE row, not the invoice. It was
    // skipped because crediting 0 against its full total would have invented a
    // debt. It is still a bill the customer received, so with includeSettled it
    // is shown and credited from the sale's paidAmount instead.
    .filter((inv) => includeSettled
      || !isSettledAtCounter(inv))
    .forEach((inv) => {
      const n = String(inv.invoice_number || '').replace(/^#+/, '');
      const invDate = inv.invoice_date || inv.created_at?.slice(0, 10);
      rows.push({
        id: inv.id,
        date: invDate,
        created_at: inv.created_at,
        description: `Invoice #${n}`,
        debit: num(inv.grand_total),
        credit: 0,
        type: 'INVOICE',
        items: parseItems(inv.items),
      });

      // Money taken at the counter against a non-credit sale has no receipt row
      // to credit it, so the statement supplies one. Only for a known non-CREDIT
      // method: a CREDIT sale's payment arrives as a client_payments row, and
      // crediting it here as well would count it twice.
      const saleMethod = saleMethodMap[inv.sale_id] || '';
      // Fall back to the sale's own paidAmount: a POS-settled invoice carries 0
      // while the sale it came from holds the money.
      const orphanPaid = (num(inv.paid_amount) ? ownPaid(inv.sale_id, num(inv.paid_amount)) : 0)
        || salePaidMap[inv.sale_id] || 0;

      // ...and when the sale is not loaded at all, fall back to what the
      // INVOICE says about itself.
      //
      // Both sales and invoices arrive capped at the 500 most recent rows, and
      // there are far more sales than invoices, so an old invoice routinely
      // outlives the sale it came from. The method is then unknown, the guard
      // below refused to credit anything, and the bill stood on the statement
      // as a debit with no payment under it -- a settled bill shown as money
      // owed.
      //
      // Example: five such invoices, ₹10,000 in all, and this statement closed
      // ₹10,000 away from the outstanding figure in its own header. Two numbers
      // for one thing, on one screen.
      //
      // Only the one shape is safe to assume: PAID with paid_amount 0 is the
      // signature of a sale settled at the counter, where the money sits on the
      // sale row. A CREDIT sale is never that -- settle_client_payment writes
      // paid_amount on it -- so this cannot double-credit a receipt that also
      // appears in client_payments.
      const settledAtCounter = saleMethod === '' && isSettledAtCounter(inv);

      if (settledAtCounter) {
        rows.push({
          id: `${inv.id}-settled`,
          date: invDate,
          created_at: inv.created_at,
          description: `Payment — Invoice #${n}`,
          debit: 0,
          credit: counterPaid(inv),
          type: 'PAYMENT',
        });
      } else if (orphanPaid > 0 && saleMethod !== 'CREDIT' && saleMethod !== '') {
        // Keep the historical `<invoice>-orphan` id when there is a single
        // credit, so nothing downstream keyed on that shape changes for the
        // common case; only a split sale gains suffixed ids.
        const credits = creditRows(
          inv.sale_id, orphanPaid, invDate, inv.created_at,
          `Payment (Cash) — Invoice #${n}`,
        );
        rows.push(...credits.map((r, i) => ({
          ...r,
          id: credits.length === 1 ? `${inv.id}-orphan` : `${inv.id}-orphan-${i}`,
        })));
      }
    });

  // ── Part-paid cash sales with no invoice ──────────────────────────────────
  // They still owe money, so they belong on the statement: the full amount as a
  // debit and what was handed over as a credit, leaving the remainder.
  myBills
    .filter((s) => upper(s.paymentMethod) !== 'CREDIT')
    // Settled cash sales were dropped entirely, so a customer who always pays
    // at the counter had a statement with almost nothing on it — no record of
    // what they had actually bought. With includeSettled they appear as a bill
    // AND its payment, which nets to zero, so the running balance and the
    // closing figure are untouched. Anything else would double-count.
    .filter((s) => includeSettled
      || ['PARTIAL', 'UNPAID', 'PENDING'].includes(String(s.paymentStatus || s.status || '').toUpperCase()))
    .filter((s) => !invoicedSaleIds.has(s.id))
    .forEach((s) => {
      const saleDate = s.date || s.created_at?.slice(0, 10);
      const paid = ownPaid(s.id, num(s.paidAmount));
      rows.push({
        id: `${s.id}-cash-debit`,
        date: saleDate,
        created_at: s.created_at,
        description: `Cash Sale #${String(s.id).split('-').pop()}`,
        debit: num(s.totalAmount),
        credit: 0,
        type: 'SALE',
        items: parseItems(s.items),
      });
      if (paid > 0) {
        // The method the customer ACTUALLY paid by. This said "Payment (Cash)"
        // for every counter sale regardless -- a card or UPI sale appeared on
        // the customer's own statement as cash, which is not a cosmetic
        // difference when someone is reconciling a card settlement against it.
        const m = saleMethodMap[s.id];
        const label = METHOD_LABEL[m] || (m ? titleCase(m) : 'Cash');
        rows.push(...creditRows(
          s.id, paid, saleDate, s.created_at,
          `Payment (${label}) — Sale #${String(s.id).split('-').pop()}`,
        ));
      }
    });

  // ── Returns credited to the account ───────────────────────────────────────
  // The stored balance takes off every live return booked to this client
  // (the GL credits Receivables for it), except one whose bill was later
  // voided or deleted: the void already took the whole bill off. Without
  // these rows the closing balance disagreed with the header by the returns.
  const saleById = new Map((sales || []).map((s) => [String(s.id), s]));
  (salesReturns || [])
    .filter((r) => String(r.client_id ?? '') === cid && !r.deleted_at)
    .filter((r) => {
      const s = r.sale_id ? saleById.get(String(r.sale_id)) : null;
      return !s || (!s.deleted_at && !s.voided_at);
    })
    .forEach((r) => rows.push({
      id: `${r.id}-return`,
      date: String(r.date || r.created_at || '').slice(0, 10),
      created_at: r.created_at,
      description: `Sales return${r.sale_id ? ` — Sale #${String(r.sale_id).split('-').pop()}` : ''}`,
      debit: 0,
      credit: num(r.total_amount),
      type: 'RETURN',
    }));

  // ── Receipts against the account ──────────────────────────────────────────
  // A receipt says which bills its money went to (and what is left as an
  // advance) when the server recorded that; older receipts read as before.
  const invoiceNoBySale = new Map(
    (allInvoices || [])
      .filter((inv) => inv.sale_id && inv.deleted_at == null)
      .map((inv) => [String(inv.sale_id), String(inv.invoice_number || '').replace(/^#+/, '')]),
  );
  const billName = (saleId) => {
    const n = invoiceNoBySale.get(String(saleId));
    return n ? `Invoice #${n}` : `Sale #${String(saleId).split('-').pop()}`;
  };
  // Money taken with a credit bill: the server's note is "Paid on bill <id of the
  // bill>". This is the customer's paper, so the bill is named as on its own row,
  // and not a second time when the receipt's bills already name it.
  const noteText = (p) => {
    const id = /^Paid on bill (\S+)$/.exec(p.notes || '')?.[1];
    if (id) return allocationsOf(p).some((a) => a.saleId === id) ? '' : ` — Paid on ${billName(id)}`;
    return p.notes ? ` — ${p.notes}` : '';
  };
  (paymentHistory || []).forEach((p) => rows.push({
    id: p.id,
    date: p.date,
    created_at: p.created_at,
    description: `Payment (${METHOD_LABEL[p.payment_method] || p.payment_method})`
      + `${receiptSpreadText(p, billName)}${noteText(p)}`,
    debit: 0,
    credit: num(p.amount),
    type: 'PAYMENT',
    bills: allocationsOf(p),
  }));

  // ── Money paid back (client_refunds, 20270186) ───────────────────────────
  // A refund hands the customer's credit back: their balance moves back
  // toward zero by its amount (the server's _client_balance adds live
  // refunds). It has its own column, Paid back, so Billed stays bills only.
  // A return and the refund made with it are on the same day; the refund is
  // listed after its return.
  (refunds || [])
    .filter((f) => f && String(f.client_id ?? '') === cid && !f.deleted_at && num(f.amount) > 0)
    .forEach((f) => rows.push({
      id: `${f.id}-refund`,
      refundId: f.id,
      date: String(f.date || f.created_at || '').slice(0, 10),
      created_at: f.created_at,
      description: `Refund paid ${amountText(f.amount)} · ${REFUND_METHOD_LABEL[String(f.method || '').toUpperCase()] || 'Cash'}`
        + `${f.return_id ? ` — for return #${String(f.return_id).split('-').pop()}` : ''}${f.notes ? ` — ${f.notes}` : ''}`,
      debit: 0,
      credit: 0,
      paidBack: num(f.amount),
      type: 'REFUND',
      refund: f,
    }));

  const order = { REFUND: 1 };
  rows.sort((a, b) => {
    const da = a.date || a.created_at || '';
    const db = b.date || b.created_at || '';
    if (da !== db) return da < db ? -1 : 1;
    return (order[a.type] || 0) - (order[b.type] || 0);
  });

  let balance = 0;
  return rows.map((r) => {
    balance += r.debit + (r.paidBack || 0) - r.credit;
    return { ...r, balance };
  });
}

/** Closing balance — what the client still owes. */
export function closingBalance(rows = []) {
  return rows.length ? rows[rows.length - 1].balance : 0;
}


/**
 * A running total of the rows a FILTER is showing, and their sum.
 *
 * Every statement row carries the running balance of the whole ledger. That is
 * the right number on an unfiltered view and unreadable on a filtered one: the
 * bills that moved the balance are off screen, so three payments in a row can
 * leave it HIGHER than it started. The page used to explain that in small
 * print rather than fix it.
 *
 * Recomputing a BALANCE over the visible rows would be worse -- it would show
 * a figure the client never owed. This is not that. It accumulates only the
 * column the filter is about, which is simply true of the rows on screen:
 * "paid so far", "billed so far".
 *
 * Returns a Map keyed by row id, so the caller can render newest-first without
 * the totals running backwards, plus the final sum.
 */
export function runningTotalOfShown(rows = [], kind = 'PAYMENT') {
  const field = kind === 'PAYMENT' ? 'credit' : 'debit';
  const byId = new Map();
  let total = 0;
  for (const r of rows) {
    // A reversed collection is a negative credit, so it takes its money back
    // off "paid so far" by itself.
    total += Number(r?.[field] || 0);
    byId.set(r?.id, total);
  }
  return { byId, total };
}
