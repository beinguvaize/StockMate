/**
 * What the Tally export needs about its bills that the sales list does not
 * hold: the number the customer has, and its GST as GSTR-1 has it.
 * Read only when the file is downloaded; the sales list is not widened.
 */
import { refTail } from './utils';
import { invoiceIdForSale } from './waitingInvoice';
import { fetchAllPages } from './fetchAllPages';
import { chunkIdsForUrl, BATCH_CONCURRENCY } from './fetchIdsThenRows';
import { networkOnly } from './networkOnly';
import { readGstr1Outward } from '../components/reports/useGstr3bOutward';

const text = (v) => String(v ?? '').trim();
const p2 = (n) => Math.round((Number(n) || 0) * 100) / 100;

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
const addDays = (s, n) => { const d = new Date(`${s}T00:00:00Z`); d.setUTCDate(d.getUTCDate() + n); return iso(d); };

/** [from, to] month by month, a day wider at both ends: the server counts days in the shop's time. */
export function monthsOf(from, to) {
  const out = [];
  const end = addDays(to, 1);
  for (let a = addDays(from, -1); a <= end;) {
    const d = new Date(`${a}T00:00:00Z`);
    const last = iso(new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth() + 1, 0)));
    const b = last < end ? last : end;
    out.push([a, b]);
    a = addDays(b, 1);
  }
  return out;
}

/**
 * The export's own reads, for one shop: the period's bills and their invoices,
 * from the server only. (GSTR-1 is a POST, which no saved copy answers.)
 */
export const tallyReads = (client, tenantId) => ({
  // `date` is text; a date with a time counts on its day, as in the panel.
  sales: (from, to) => fetchAllPages(() => networkOnly(client.from('sales').select('id, bill_no, tax')
    .eq('tenant_id', tenantId).gte('date', from).lt('date', addDays(to, 1)).order('id')), { label: 'tally bills' }),
  invoices: async (saleIds) => {
    const parts = chunkIdsForUrl(saleIds);
    const data = [];
    for (let i = 0; i < parts.length; i += BATCH_CONCURRENCY) {
      const got = await Promise.all(parts.slice(i, i + BATCH_CONCURRENCY).map((ids) => fetchAllPages(() => networkOnly(client.from('invoices')
        .select('id, sale_id, invoice_number, created_at, cgst_amount, sgst_amount, igst_amount')
        .eq('tenant_id', tenantId).is('deleted_at', null).in('sale_id', ids).order('id')), { label: 'tally invoices' })));
      const bad = got.find((r) => r.error || !r.complete);
      if (bad) return bad;
      got.forEach((r) => data.push(...r.data));
    }
    return { data, error: null, complete: true };
  },
  gstr1: (a, b) => readGstr1Outward((fn, args) => client.rpc(fn, args), tenantId, a, b),
});

/**
 * Reads both for the period. THROWS when a read fails or is cut short: a file
 * with wrong numbers is worse than no file.
 *
 * @param {object} read tallyReads: { sales(from, to), invoices(saleIds), gstr1(from, to) }: the
 *        first two answer { data, error, complete }, gstr1 answers GSTR-1's JSON
 * @returns {{ numbers: Map, gst: Map, unsaved: Set }} gst: bill id -> { cgst, sgst, igst }, for every bill
 *          GSTR-1 counts. It leaves out one with no saved figure and a line without a rate:
 *          those are `unsaved` (none in a shop that charges no GST).
 */
export async function readTallyBills(read, from, to) {
  const rows = async (res, what) => {
    const r = await res;
    if (r.error) throw new Error(`The ${what} could not be read: ${r.error.message || r.error}. Nothing was downloaded.`);
    if (r.complete === false) throw new Error(`There are too many ${what} to read at once. Choose a shorter period.`);
    return r.data || [];
  };
  const sales = await rows(read.sales(from, to), 'bill numbers');
  const invoices = await rows(read.invoices(sales.map((s) => s.id)), 'invoice numbers');
  const gst = new Map();
  let noGstShop = false;
  for (const [a, b] of monthsOf(from, to)) {
    let g;
    try {
      g = await read.gstr1(a, b); // one month at a time: a year in one call is heavy
    } catch (err) {
      throw new Error(`The GST of these bills could not be read: ${err?.message || err}. Nothing was downloaded.`);
    }
    noGstShop = String(g.tax_mode || '').toUpperCase() === 'NONE';
    for (const x of g.bills) {
      gst.set(x.id, { cgst: p2(x.cgst), sgst: p2(x.sgst), igst: p2(x.igst) });
    }
  }
  const unsaved = new Set(noGstShop ? [] : sales.filter((s) => s.tax === null && !gst.has(s.id)).map((s) => s.id));
  return { numbers: billNumbers(invoices, sales), gst, unsaved };
}

/**
 * One bill of the sales list as buildSaleVoucher takes it. The customer's
 * entry is always the bill's total: what is not GST or round off is Sales, so
 * a delivery fee, a service charge and a discount are in it.
 *
 * `bills` is readTallyBills' answer. Without it (the count on the page), and
 * for a bill GSTR-1 leaves out, the GST is the bill's own, halved with the odd
 * paisa in CGST; with no saved GST there is none. The number without it is the
 * slip's.
 */
export function saleForTally(s, partyName, bills = null) {
  const tax = p2(s.tax);
  const own = { cgst: p2(tax / 2), sgst: p2(tax - p2(tax / 2)), igst: 0 };
  const gst = bills?.gst.get(s.id) || own;
  const roundOff = p2(s.round_off);
  return {
    id: s.id,
    number: numberOnBill(s.id, bills?.numbers),
    date: s.date,
    partyName,
    ...gst,
    taxable: p2(p2(s.totalAmount) - gst.cgst - gst.sgst - gst.igst - roundOff),
    roundOff,
    narration: s.note || '',
  };
}
