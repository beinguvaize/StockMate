import { isCountableSale } from './reportUtils';
import { liveInvoices, isSettledAtCounter, counterPaid } from '../../lib/clientStatement';

/** A bill belongs to its invoice date; an invoice without one goes by the row's date. */
export const invoiceDay = (inv) => String(inv.invoice_date || inv.date || '').slice(0, 10);

/**
 * What belongs to the dates: the invoices dated in them, and the sales read for
 * them less any whose invoice is dated elsewhere (that bill is in that period).
 * @param sales        those dated in the period, voided ones too
 * @param allInvoices  the client's, of every date
 */
export function statementPeriod(sales, allInvoices, { start, end } = {}) {
  const inside = (inv) => { const d = invoiceDay(inv); return (!start || d >= start) && (!end || d <= end); };
  const invoices = allInvoices.filter(inside);
  const here = new Set(liveInvoices(invoices, sales).map((i) => i.sale_id));
  const elsewhere = new Set(liveInvoices(allInvoices, sales).filter((i) => !inside(i)).map((i) => i.sale_id).filter(Boolean));
  return { sales: sales.filter((s) => !elsewhere.has(s.id) || here.has(s.id)), invoices };
}

/**
 * The rows and totals of the Client Statement report, from the rows it read for
 * the chosen dates.
 * @param allSales     as read, voided ones too: they tell a voided bill's invoice
 * @param allInvoices  as read, with their status
 */
export function clientStatementRows(clientId, allSales, allInvoices) {
  if (!clientId) return { ledgerRows: [], kpis: { billed: 0, paid: 0, outstanding: 0 } };

  const rows = [];
  // A voided bill is not in the client's stored balance, so neither it nor its
  // cancelled invoice counts here.
  const sales = allSales.filter(isCountableSale);
  const invoices = liveInvoices(allInvoices, allSales);

  // Sales that already have an invoice (credit/delivery sales auto-create
  // one) — skip the sale row so billed amount is not double-counted.
  const invoicedSaleIds = new Set(
    invoices.map(inv => inv.sale_id).filter(Boolean)
  );

  const saleById = new Map(sales.map(s => [s.id, s]));

  // Display helpers — an invoice shows its number, as printed; only one without
  // a number, and a sale, shows its id (it carries a type prefix). Dates are stored
  // either as YYYY-MM-DD or as full timestamps; show only the date part.
  const refOf  = (id, fallback) => (id ? String(id).toUpperCase() : fallback);
  const invRef = (inv) => (inv.invoice_number ? String(inv.invoice_number) : refOf(inv.id, 'INV'));
  const dateOf = (d) => (d ? String(d).slice(0, 10) : '');

  // Sales: match by customerInfo.id or shopId
  sales.forEach(s => {
    const cid = s.customerInfo?.id || s.shopId;
    if (cid === clientId && !invoicedSaleIds.has(s.id)) {
      rows.push({
        date:      dateOf(s.date),
        type:      'SALE',
        ref:       refOf(s.id, 'SALE'),
        debit:     Number(s.totalAmount || 0),
        credit:    0,
        raw:       s,
      });
      // Money paid at the time of sale (cash/UPI at counter) is a credit too —
      // otherwise the running balance overstates what the client still owes.
      const atSale = Number(s.paidAmount || 0);
      if (atSale > 0) rows.push({ date: dateOf(s.date), type: 'PAYMENT', ref: `Paid · ${refOf(s.id, 'SALE')}`, debit: 0, credit: atSale, raw: s });
    }
  });

  // Invoices: match by client_id
  invoices.forEach(inv => {
    if (inv.client_id === clientId) {
      rows.push({
        date:      invoiceDay(inv),
        type:      'INVOICE',
        ref:       invRef(inv),
        debit:     Number(inv.grand_total || 0),
        credit:    0,
        raw:       inv,
      });
      // A counter bill's invoice carries no payment; the account page's rule.
      const atBill = isSettledAtCounter(inv) ? counterPaid(inv, saleById.get(inv.sale_id)) : Number(inv.paid_amount || 0);
      if (atBill > 0) rows.push({ date: invoiceDay(inv), type: 'PAYMENT', ref: `Paid · ${invRef(inv)}`, debit: 0, credit: atBill, raw: inv });
    }
  });

  // NOTE: client_payments are NOT credited separately — settlement receipts
  // are already folded into each bill's paidAmount (credited above), so
  // adding them here would double-count. This keeps the closing balance
  // equal to the client's outstanding_balance (Σ bill − Σ paidAmount).

  // Sort chronologically
  rows.sort((a, b) => a.date.localeCompare(b.date));

  // Running balance
  let balance = 0;
  rows.forEach(r => {
    balance += r.debit - r.credit;
    r.balance = balance;
  });

  const totalBilled = rows.filter(r => r.type !== 'PAYMENT').reduce((s, r) => s + r.debit, 0);
  const totalPaid   = rows.filter(r => r.type === 'PAYMENT').reduce((s, r) => s + r.credit, 0);
  const outstanding = totalBilled - totalPaid;

  return { ledgerRows: rows, kpis: { billed: totalBilled, paid: totalPaid, outstanding } };
}
