/**
 * What the Tally export needs about its bills that the sales list does not
 * hold: the number the customer has, and its GST as GSTR-1 has it.
 * Read only when the file is downloaded; the sales list is not widened.
 */
import { refTail } from './utils';
import { invoiceIdForSale } from './waitingInvoice';

const text = (v) => String(v ?? '').trim();

/**
 * Bill id -> its number, in GSTR-1's order (migration 20270250): the issued
 * GST invoice, the bill's own number, the automatic invoice.
 *
 * @param {Array} invoices live rows { id, sale_id, invoice_number, created_at, cgst_amount, sgst_amount, igst_amount }
 * @param {Array} sales    rows { id, bill_no }
 */
export function billNumbers(invoices = [], sales = []) {
  const best = new Map(); // bill -> { rank, at, id, number }
  const offer = (saleId, rank, number, at = '', id = '') => {
    if (!saleId || !number) return;
    const cur = best.get(saleId);
    const better = !cur || rank < cur.rank
      || (rank === cur.rank && (at > cur.at || (at === cur.at && id < cur.id)));
    if (better) best.set(saleId, { rank, at, id, number });
  };
  for (const i of invoices) {
    const auto = i.id === invoiceIdForSale(i.sale_id);
    const split = ['cgst_amount', 'sgst_amount', 'igst_amount'].some((k) => Number(i[k]) > 0);
    offer(i.sale_id, auto ? 4 : split ? 1 : 2, text(i.invoice_number), text(i.created_at), text(i.id));
  }
  for (const s of sales) offer(s.id, 3, text(s.bill_no));
  return new Map([...best].map(([id, b]) => [id, b.number]));
}

/** A bill with no invoice: the number printed on its slip. */
export const numberOnBill = (saleId, numbers) => numbers?.get(saleId) || refTail(saleId);

const iso = (d) => d.toISOString().slice(0, 10);

/** [from, to] month by month, a day wider at both ends: the server counts days in the shop's time. */
export function monthsOf(from, to) {
  const day = (s, n) => { const d = new Date(`${s}T00:00:00Z`); d.setUTCDate(d.getUTCDate() + n); return iso(d); };
  const out = [];
  const end = day(to, 1);
  for (let a = day(from, -1); a <= end;) {
    const d = new Date(`${a}T00:00:00Z`);
    const last = iso(new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth() + 1, 0)));
    const b = last < end ? last : end;
    out.push([a, b]);
    a = day(b, 1);
  }
  return out;
}

/**
 * Reads both for the period. THROWS when a read fails or is cut short: a file
 * with wrong numbers is worse than no file.
 *
 * @param {object} read { invoices(), sales(), gstr1(from, to) }: the first two
 *        answer { data, error, complete }, gstr1 answers GSTR-1's JSON
 * @returns {{ numbers: Map, gst: Map }} gst: bill id -> { cgst, sgst, igst }, for every bill
 *          GSTR-1 counts. It leaves out one with no saved figure and a line without a rate.
 */
export async function readTallyBills(read, from, to) {
  const rows = async (res, what) => {
    const r = await res;
    if (r.error) throw new Error(`The ${what} could not be read: ${r.error.message || r.error}. Nothing was downloaded.`);
    if (r.complete === false) throw new Error(`There are too many ${what} to read at once. Choose a shorter period.`);
    return r.data || [];
  };
  const invoices = await rows(read.invoices(), 'invoice numbers');
  const sales = await rows(read.sales(), 'bill numbers');
  const gst = new Map();
  for (const [a, b] of monthsOf(from, to)) {
    let g;
    try {
      g = await read.gstr1(a, b); // one month at a time: a year in one call is heavy
    } catch (err) {
      throw new Error(`The GST of these bills could not be read: ${err?.message || err}. Nothing was downloaded.`);
    }
    for (const x of g.bills) {
      gst.set(x.id, { cgst: Number(x.cgst) || 0, sgst: Number(x.sgst) || 0, igst: Number(x.igst) || 0 });
    }
  }
  return { numbers: billNumbers(invoices, sales), gst };
}

/**
 * One bill of the sales list as buildSaleVoucher takes it. `bills` is
 * readTallyBills' answer; without it (the count on the page) the number is the
 * slip's and the GST is halved. Same for a bill GSTR-1 leaves out.
 */
export function saleForTally(s, partyName, bills = null) {
  const total = Number(s.totalAmount || 0);
  const tax = Number(s.tax || 0);
  const out = bills?.gst.get(s.id);
  const number = numberOnBill(s.id, bills?.numbers);
  return {
    id: s.id,
    number,
    date: s.date,
    partyName,
    // The figures the bill was raised with, never recomputed here: the
    // file has to agree with the invoice the customer holds.
    ...(out
      ? { ...out, taxable: total - out.cgst - out.sgst - out.igst - Number(s.round_off || 0) }
      : { taxable: Number(s.subtotal ?? 0) || (total - tax), cgst: tax / 2, sgst: tax / 2, igst: 0 }),
    roundOff: Number(s.round_off || 0),
    narration: s.note || '',
  };
}
