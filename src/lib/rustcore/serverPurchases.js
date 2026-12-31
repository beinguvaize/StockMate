/**
 * Tests only: made-up purchase bills, and the SQL that asks the server's own
 * functions what each saved line claims and what its stock is costed on.
 * One SELECT over made-up rows: it reads no table and writes nothing.
 */
import { buildPurchaseBill } from '../purchaseGstBill';
import { rng, pick, int } from './genBills';

const SHOPS = [
  { tax_mode: 'EXCLUSIVE', gst_no: '32AAAAA0000A1Z5', state: 'Kerala' },
  { tax_mode: 'INCLUSIVE', gst_no: '32AAAAA0000A1Z5', state: 'Kerala' },
  { tax_mode: 'EXCLUSIVE', gst_no: '32AAAAA0000A1Z5', state: 'Kerala', gst_registration_type: 'COMPOSITION' },
  { tax_mode: 'NONE', gst_no: '', state: 'Kerala' },
];
const SUPPLIERS = ['32BBBBB1111B1Z5', '32BBBBB1111B1Z5', '29CCCCC2222C1Z5', '', 'not a gstin'];

export function purchaseCases() {
  const r = rng(20261225);
  return Array.from({ length: 3000 }, () => {
    const business = pick(r, [SHOPS[0], SHOPS[0], SHOPS[1], SHOPS[1], SHOPS[2], SHOPS[3]]);
    const lines = Array.from({ length: int(r, 1, 7) }, () => ({
      total_amount: String(pick(r, [int(r, 1, 99), int(r, 100, 99999), int(r, 100, 9999999), int(r, 1, 99999) * 100, 0]) / 100),
      tax_rate: pick(r, ['', '0', '5', '12', '18', '18', '28', '0.25', '3']),
    }));
    // A round off needs a line to sit on: with no amount at all the form shows it in the
    // total and sends it nowhere.
    if (lines.every((l) => Number(l.total_amount) === 0)) lines[0].total_amount = '10';
    const gstOn = business !== SHOPS[2] && business !== SHOPS[3];
    const doc = { lines, gstOn, pricesIncludeGst: r() < 0.5, roundOff: r() < 0.4 ? String(int(r, -100, 100) / 100) : '', serverReady: true };
    // As the forms call it (billFor).
    const built = buildPurchaseBill({
      lines: lines.map((l) => ({ amount: parseFloat(l.total_amount) || 0, rate: gstOn ? l.tax_rate : null })),
      business, supplierGstin: pick(r, SUPPLIERS), pricesIncludeGst: doc.pricesIncludeGst, roundOff: gstOn ? doc.roundOff : 0,
    });
    return { doc, built };
  });
}

export function serverPurchasesSql(cases) {
  const rows = cases.flatMap(({ built }) => built.lines.map((l) => {
    const p = l.params;
    return [p.p_total_amount, p.p_round_off ?? null, p.p_prices_include_gst ?? null, p.p_itc_eligible ?? null,
      p.p_cgst_amount ?? null, p.p_sgst_amount ?? null, p.p_igst_amount ?? null];
  }));
  return `WITH c AS MATERIALIZED (
  SELECT o, jsonb_populate_record(NULL::public.purchases, jsonb_build_object('total_amount', e->0, 'round_off', e->1,
    'prices_include_gst', e->2, 'itc_eligible', e->3, 'cgst_amount', e->4, 'sgst_amount', e->5, 'igst_amount', e->6)) AS p
    FROM jsonb_array_elements('${JSON.stringify(rows)}'::jsonb) WITH ORDINALITY t(e, o))
SELECT jsonb_build_object(
  'functions', (SELECT jsonb_object_agg(proname, md5(prosrc)) FROM pg_proc
     WHERE pronamespace = 'public'::regnamespace AND proname IN ('purchase_line_input_gst', 'purchase_line_stock_amount')),
  'lines', (SELECT string_agg(round(public.purchase_line_input_gst(p) * 100)::bigint || ',' ||
     round(public.purchase_line_stock_amount(p) * 100)::bigint, ';' ORDER BY o) FROM c)) AS answers;
`;
}
