import { describe, it, expect } from 'vitest';
import {
  ROUND_OFF_LIMIT, gstFieldsShown, defaultPricesIncludeGst, basisHint,
  supplierGstinInfo, gstinDraftInfo, lineCaption, buildPurchaseBill, roundOffError,
  serverHasBillGst, previewStockLine, billTotalLabel,
} from './purchaseGstBill';
import { priceChanges, lineUnitCost, priceKeepingMargin } from '../pages/purchases/lib/priceChange';
import { priceCheck } from '../pages/purchases/lib/priceCheck';

const KL = { gst_no: '32AAACK1234L1Z5', state: 'Kerala', tax_mode: 'EXCLUSIVE' };
const SUP_KL = '32AAKFM4821C1ZQ';
const SUP_TN = '33AADCC7712K1Z4';

describe('who sees GST fields', () => {
  it('a regular shop does', () => expect(gstFieldsShown(KL)).toBe(true));
  it('a no-GST shop does not', () => expect(gstFieldsShown({ ...KL, tax_mode: 'NONE' })).toBe(false));
  it('a shop with no GSTIN does not', () => expect(gstFieldsShown({ tax_mode: 'EXCLUSIVE' })).toBe(false));
  it('a composition shop does not', () =>
    expect(gstFieldsShown({ ...KL, gst_registration_type: 'COMPOSITION' })).toBe(false));
});

describe('prices on the bill: starts from the shop setting', () => {
  it('EXCLUSIVE starts Before GST', () => expect(defaultPricesIncludeGst(KL)).toBe(false));
  it('INCLUSIVE starts With GST', () => expect(defaultPricesIncludeGst({ ...KL, tax_mode: 'INCLUSIVE' })).toBe(true));
  it('hints as drawn', () => {
    expect(basisHint(false)).toBe('As the supplier printed them. GST is added on top.');
    expect(basisHint(true)).toBe('The amounts already hold the GST; it is taken out of them.');
    expect(basisHint(true, { savedNoGst: true })).toBe('The saved amounts are the bill total, so GST is taken out of them.');
  });
});

describe('supplier GSTIN line', () => {
  it('same state', () => expect(supplierGstinInfo(SUP_KL, KL)).toMatchObject({
    valid: true, gstin: SUP_KL, interstate: false, note: 'Kerala, same state: CGST + SGST',
  }));
  it('other state', () => expect(supplierGstinInfo(SUP_TN, KL)).toMatchObject({
    valid: true, interstate: true, note: 'Tamil Nadu, another state: IGST',
  }));
  it('none saved', () => expect(supplierGstinInfo('', KL)).toMatchObject({
    valid: false, note: 'No GSTIN saved. GST is recorded, but no credit can be claimed.',
  }));
  it('quick-add draft', () => {
    expect(gstinDraftInfo('32abhpa6612m1z8', KL)).toEqual({ ok: true, gstin: '32ABHPA6612M1Z8', note: 'Looks right · Kerala, same state' });
    expect(gstinDraftInfo('33ABHPA6612M1Z8', KL).note).toBe('Looks right · Tamil Nadu, another state');
    expect(gstinDraftInfo('32ABHPA', KL)).toMatchObject({ ok: false });
  });
});

describe('line caption', () => {
  it('before GST', () => expect(lineCaption({ recorded: true, inclusive: false, interstate: false, tax: 450 })).toBe('+ ₹450.00 GST'));
  it('with GST, other state', () => expect(lineCaption({ recorded: true, inclusive: true, interstate: true, tax: 288 })).toBe('incl. ₹288.00 IGST'));
  it('with GST, same state', () => expect(lineCaption({ recorded: true, inclusive: true, interstate: false, tax: 18 })).toBe('incl. ₹18.00 GST'));
  it('no rate', () => expect(lineCaption({ recorded: false })).toBe('not recorded'));
});

describe('buildPurchaseBill: board 01, before GST, same state', () => {
  const lines = [
    { amount: 9000, rate: 5 }, { amount: 3240, rate: 5 }, { amount: 3060, rate: 18 }, { amount: 1200, rate: 18 },
  ];
  const b = buildPurchaseBill({ lines, business: KL, supplierGstin: SUP_KL, pricesIncludeGst: false });
  it('totals as drawn', () => {
    expect(b.taxable).toBe(16500);
    expect(b.cgst).toBe(689.4);
    expect(b.sgst).toBe(689.4);
    expect(b.igst).toBe(0);
    expect(b.billTotal).toBe(17878.8);
    expect(b.claimable).toBe(1378.8);
  });
  it('each line is sent as what is owed, with the basis', () => {
    expect(b.lines[0].params).toMatchObject({
      p_total_amount: 9450, p_taxable_amount: 9000, p_tax_rate: 5, p_cgst_amount: 225, p_sgst_amount: 225,
      p_prices_include_gst: false, p_itc_eligible: true,
    });
    expect(b.lines[0].params).not.toHaveProperty('p_round_off');
  });
  it('the stock cost mirror is before GST when the GST is claimed (GSTIN supplier)', () => {
    expect(b.lines[0].stockAmount).toBe(9000);
  });
});

describe('buildPurchaseBill: board 03, with GST, other state', () => {
  const b = buildPurchaseBill({
    lines: [{ amount: 6048, rate: 5 }, { amount: 6372, rate: 18 }],
    business: KL, supplierGstin: SUP_TN, pricesIncludeGst: true,
  });
  it('totals as drawn', () => {
    expect(b.taxable).toBe(11160);
    expect(b.igst).toBe(1260);
    expect(b.billTotal).toBe(12420);
    expect(b.interstate).toBe(true);
  });
  it('sends the typed amount as owed', () => {
    expect(b.lines[1].params.p_total_amount).toBe(6372);
    expect(b.lines[1].params.p_igst_amount).toBe(972);
    expect(b.lines[1].params.p_prices_include_gst).toBe(true);
  });
});

describe('buildPurchaseBill: board 02, no GSTIN', () => {
  const b = buildPurchaseBill({
    lines: [{ amount: 600, rate: 18 }, { amount: 400, rate: 18 }], business: KL, supplierGstin: '', pricesIncludeGst: false,
  });
  it('GST recorded, nothing claimable', () => {
    expect(b.billTotal).toBe(1180);
    expect(b.tax).toBe(180);
    expect(b.claimable).toBe(0);
    expect(b.lines[0].params.p_itc_eligible).toBe(false);
  });
  it('one rule: GST not claimed, so the stock costs what is paid, GST included', () => {
    expect(b.lines[0].stockAmount).toBe(708);
    expect(b.lines[1].stockAmount).toBe(472);
  });
});

describe('round off', () => {
  const lines = [{ amount: 100, rate: 5 }, { amount: 0.4, rate: null, empty: true }, { amount: 200, rate: 5 }];
  it('goes on the last line with an amount and into the bill total', () => {
    const b = buildPurchaseBill({
      lines: lines.filter((l) => !l.empty), business: KL, supplierGstin: SUP_KL, pricesIncludeGst: false, roundOff: 0.4,
    });
    expect(b.billTotal).toBe(315.4);
    expect(b.lines[0].params).not.toHaveProperty('p_round_off');
    expect(b.lines[1].params).toMatchObject({ p_total_amount: 210.4, p_round_off: 0.4 });
    expect(b.lines[1].stockAmount).toBe(200);
  });
  it('limit is Rs 1', () => {
    expect(ROUND_OFF_LIMIT).toBe(1);
    expect(roundOffError(1)).toBe(null);
    expect(roundOffError(-1)).toBe(null);
    expect(roundOffError(1.01)).toMatch(/1\.00/);
    expect(roundOffError('abc')).toMatch(/number/);
  });
  it('a shop that cannot claim GST costs the full amount less the round off', () => {
    const b = buildPurchaseBill({
      lines: [{ amount: 100 }], business: { tax_mode: 'NONE' }, supplierGstin: '', pricesIncludeGst: true, roundOff: -0.4,
    });
    expect(b.lines[0].params).toMatchObject({ p_total_amount: 99.6, p_round_off: -0.4 });
    expect(b.lines[0].params).not.toHaveProperty('p_tax_rate');
    expect(b.lines[0].stockAmount).toBe(100);
  });
});

describe('a line with no rate on a GST bill', () => {
  const b = buildPurchaseBill({
    lines: [{ amount: 500, rate: '' }], business: KL, supplierGstin: SUP_KL, pricesIncludeGst: false,
  });
  it('is saved as typed with no tax and counted as not recorded', () => {
    expect(b.lines[0].params).toEqual({ p_total_amount: 500, p_prices_include_gst: false });
    expect(b.notRecorded).toBe(1);
    expect(b.billTotal).toBe(500);
  });
});

describe('legacy server (no 20270163): exactly the old call', () => {
  it('sends the typed amount and the old tax keys, never the new ones', () => {
    const b = buildPurchaseBill({
      lines: [{ amount: 9000, rate: 5 }], business: KL, supplierGstin: SUP_KL,
      pricesIncludeGst: false, roundOff: 0.4, serverReady: false, taxColumns: true,
    });
    expect(b.lines[0].params.p_total_amount).toBe(9000);
    expect(b.lines[0].params.p_tax_rate).toBe(5);
    expect(b.lines[0].params).not.toHaveProperty('p_prices_include_gst');
    expect(b.lines[0].params).not.toHaveProperty('p_round_off');
  });
  it('without tax columns, no tax keys at all', () => {
    const b = buildPurchaseBill({
      lines: [{ amount: 9000, rate: 5 }], business: KL, supplierGstin: SUP_KL, serverReady: false, taxColumns: false,
    });
    expect(b.lines[0].params).toEqual({ p_total_amount: 9000 });
  });
});

describe('serverHasBillGst probe', () => {
  it('reads the prices_include_gst column probe', () => {
    expect(serverHasBillGst(null)).toBe(true);
    expect(serverHasBillGst({ code: '42703', message: 'column purchases.prices_include_gst does not exist' })).toBe(false);
    expect(serverHasBillGst({ code: 'PGRST204' })).toBe(false);
    expect(serverHasBillGst({ message: 'Failed to fetch' })).toBe(null);
  });
});

import fx from '../../shared/fixtures/purchase_line_tax.json';
import { computePurchaseLineTax } from './purchaseLineTax';
import { billMissingGst, lineHasGst } from './bills';

describe('shared fixtures through the per-bill choice', () => {
  for (const c of fx.cases) {
    it(c.why, () => {
      const { amount, rate, inclusive, business, supplierGstin } = c.input;
      // tax_mode deliberately the opposite: the bill's choice must win.
      const t = computePurchaseLineTax({
        amount, rate, supplierGstin, inclusive,
        business: { ...business, tax_mode: inclusive ? 'EXCLUSIVE' : 'INCLUSIVE' },
      });
      for (const [k, v] of Object.entries(c.expect)) expect(t[k], k).toEqual(v);
    });
  }
});

describe('billMissingGst: the server rule (get_gstr3b_inward not_recorded)', () => {
  it('a line counts as GST recorded with a rate or any tax amount', () => {
    expect(lineHasGst({ tax_rate: 0 })).toBe(true);
    expect(lineHasGst({ tax_rate: null, cgst_amount: 5 })).toBe(true);
    expect(lineHasGst({ tax_rate: null, cgst_amount: null, sgst_amount: null, igst_amount: null })).toBe(false);
    expect(lineHasGst({})).toBe(false);
  });
  it('a bill is listed while any line has none', () => {
    expect(billMissingGst({ items: [{ tax_rate: 5 }, {}] })).toBe(true);
    expect(billMissingGst({ items: [{ tax_rate: 5 }, { igst_amount: 2 }] })).toBe(false);
    expect(billMissingGst([{ tax_rate: 5 }])).toBe(false);
    expect(billMissingGst({ items: [] })).toBe(false);
  });
});

describe('cost previews follow the ONE rule (previewStockLine)', () => {
  // Click-through 7 Dec: REGULAR shop, supplier with NO GSTIN, With GST,
  // qty 5 at 236, 18%. The server costs 236; the dialog said 200.
  const line = { linked_product_id: 'P', quantity: '5', total_amount: '1180', tax_rate: '18' };
  const product = { id: 'P', name: 'Item', costPrice: 220, sellingPrice: 300, unit: 'PCS' };
  const opts = (o) => ({ gstOn: true, serverReady: true, business: KL, pricesIncludeGst: true, ...o });
  const cost = (o) => lineUnitCost(previewStockLine(line, opts(o)), product);

  it('regular shop, supplier with no GSTIN: costs what is paid (236)', () => {
    expect(cost({ supplierGstin: '' })).toBe(236);
    const [c] = priceChanges([previewStockLine(line, opts({ supplierGstin: '' }))], [product]);
    expect(c.newCost).toBe(236);
    expect(c.marginAfter).toBeCloseTo(((300 - 236) / 300) * 100, 2);
    expect(priceKeepingMargin(c)).toBe(Math.ceil((236 / (1 - c.marginBefore / 100)) * 2 - 1e-9) / 2);
  });
  it('regular shop, supplier with no GSTIN, Before GST: GST added on top is paid, so it is cost', () => {
    const l = { ...line, total_amount: '1000' };
    expect(lineUnitCost(previewStockLine(l, opts({ supplierGstin: '', pricesIncludeGst: false })), product)).toBe(236);
  });
  it('composition shop: costs what is paid (236), GSTIN or not', () => {
    const comp = { ...KL, gst_registration_type: 'COMPOSITION' };
    expect(cost({ supplierGstin: SUP_KL, business: comp })).toBe(236);
  });
  it('regular shop, supplier with a GSTIN (claimable): costs before GST (200)', () => {
    expect(cost({ supplierGstin: SUP_KL })).toBe(200);
    expect(lineUnitCost(previewStockLine({ ...line, total_amount: '1000' },
      opts({ supplierGstin: SUP_KL, pricesIncludeGst: false })), product)).toBe(200);
  });
  it('older server or no GST fields: costs what was typed', () => {
    expect(cost({ supplierGstin: SUP_KL, serverReady: false })).toBe(236);
    expect(cost({ supplierGstin: SUP_KL, gstOn: false })).toBe(236);
  });
  it('the price check compares the same cost', () => {
    const past = [{ linked_product_id: 'P', quantity: 5, total_amount: 1180, date: '2026-12-01' }];
    const at = (g) => priceCheck([{ ...previewStockLine(line, opts({ supplierGstin: g })), key: 'k' }], past, [{ ...product, costPrice: 236 }]);
    expect(at('')).toEqual([]);
  });
  it('agrees with buildPurchaseBill’s stockAmount (what is sent)', () => {
    for (const g of ['', SUP_KL]) {
      const b = buildPurchaseBill({ lines: [{ amount: 1180, rate: 18 }], business: KL, supplierGstin: g, pricesIncludeGst: true, roundOff: 0.4 });
      expect(Number(previewStockLine(line, opts({ supplierGstin: g })).total_amount)).toBe(b.lines[0].stockAmount);
    }
  });
});

describe('bill total on the save buttons', () => {
  it('shows paise when the bill has any', () => {
    expect(billTotalLabel(1180.4)).toBe('₹1,180.40');
    expect(billTotalLabel(1180)).toBe('₹1,180');
    expect(billTotalLabel(117878.8)).toBe('₹1,17,878.80');
    expect(billTotalLabel(1179.999)).toBe('₹1,180');
  });
});
