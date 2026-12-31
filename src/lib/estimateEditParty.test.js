import { describe, it, expect } from 'vitest';
import { estimateParty, repriceLines, estimateAdjustRows } from './estimateEdit';
import { documentGst, documentFinalTotal, documentDiscountTotal } from './documentTotals';

describe('who an edited estimate is for', () => {
  const typed = { client_id: null, client_name: 'Asha Stores', client_gstin: '32ABCDE1234F1Z5', client_phone: '9000000000', place_of_supply: 'Karnataka' };
  const clients = [{ id: 'c1', name: 'Bala', gstin: 'G', phone: '1', contact: 'Ravi', state: 'Kerala' }];

  it('a customer typed by hand stays (was saved as Walk-in, without GSTIN and state)', () => {
    expect(estimateParty(typed, '', clients)).toEqual({ party: typed, keptName: 'Asha Stores', state: 'Karnataka' });
  });
  it('a client deleted since stays too', () => {
    const e = { ...typed, client_id: 'gone' };
    expect(estimateParty(e, 'gone', clients)).toMatchObject({ party: e, keptName: 'Asha Stores' });
  });
  it('another client chosen: that client; no client chosen instead of one: Walk-in', () => {
    expect(estimateParty(typed, 'c1', clients).party).toEqual({ client_id: 'c1', client_name: 'Bala', client_gstin: 'G', client_phone: '1', client_address: null, place_of_supply: 'Kerala' });
    expect(estimateParty({ ...typed, client_id: 'c1' }, '', clients).party).toMatchObject({ client_id: null, client_name: 'Walk-in', client_gstin: null, place_of_supply: null });
    expect(estimateParty(null, '', clients).party.client_name).toBe('Walk-in');
  });
});

describe('another price tier', () => {
  const products = [{ id: 'p1', sellingPrice: 100, wholesale_price: 90 }, { id: 'p2', sellingPrice: 50 }];
  const lists = [{ product_id: 'p2', tier: 'WHOLESALE', min_qty: 1, price: 44 }, { product_id: 'p2', tier: 'WHOLESALE', min_qty: 10, price: 40 }];
  const rates = (lines, tier = 'WHOLESALE') => repriceLines(lines, products, lists, tier).map((l) => l.rate);

  it('re-prices a line saved from New document (productId) like one added here (id)', () => {
    expect(rates([{ productId: 'p1', qty: 1, rate: 100 }, { id: 'p1', qty: 1, rate: 100 }])).toEqual([90, 90]);
    expect(rates([{ productId: 'p2', qty: 1, rate: 50 }, { productId: 'p2', qty: 12, rate: 50 }])).toEqual([44, 40]);
    expect(rates([{ productId: 'p1', qty: 1, rate: 90 }], 'RETAIL')).toEqual([100]);
  });
  it('a typed line and a product no longer there keep their price', () => {
    expect(rates([{ productId: null, name: 'Fitting', qty: 1, rate: 75 }, { productId: 'gone', qty: 1, rate: 33 }])).toEqual([75, 33]);
  });
});

describe('the rows between the goods and the total', () => {
  const est = (disc, charges, discount) => {
    const g = documentGst([{ productId: 'p', name: 'Rice', qty: 2, rate: 105, disc, taxRate: 5 }], true, 'Kerala', 'Kerala', 'EXCLUSIVE');
    return { items: g.items, taxable_amount: g.taxable, tax_total: g.totalTax, round_off: g.roundOff,
      discount_total: documentDiscountTotal(g, discount), grand_total: documentFinalTotal(g, charges, discount) };
  };
  const rows = (...a) => estimateAdjustRows(est(...a)).map((r) => [r.label, r.amount]);
  const addsUp = (e) => Math.round((e.taxable_amount + e.tax_total + e.round_off + estimateAdjustRows(e).reduce((n, r) => n + r.amount, 0)) * 100) / 100;

  it('charges and discount each have a row; none when there are none', () => {
    expect(rows(0, '50', '20')).toEqual([['Extra charges', 50], ['Discount', -20]]);
    expect(rows(0, '', '20')).toEqual([['Discount', -20]]);
    expect(rows(0, '50', '')).toEqual([['Extra charges', 50]]);
    expect(rows(0, '', '')).toEqual([]);
    expect(rows(10, '', '')).toEqual([]);
  });
  it('with a line discount, or a total that stopped at 0, one row holds both', () => {
    expect(rows(10, '50', '20')).toEqual([['Charges less discount', 30]]);
    expect(rows(0, '', '500')).toEqual([['Charges less discount', -221]]);
  });
  it('the rows add up to the total', () => {
    for (const a of [[0, '50', '20'], [0, '12.5', ''], [10, '50', '20'], [0, '', '500'], [7.5, '', '3.25']]) {
      const e = est(...a);
      expect(addsUp(e)).toBe(e.grand_total);
    }
  });
});

describe('another client: the address, GSTIN, phone and state are theirs', () => {
  // As the clients table names them.
  const clients = [
    { id: 'a', name: 'Anil', gstin: '32AAAAA0000A1Z5', phone: '9000000001', address: 'Market Road', state: 'Kerala' },
    { id: 'b', name: 'Bose', gstin: '29BBBBB0000B1Z5', phone: '9000000002', address: 'Hill Road', state: 'Karnataka' },
    { id: 'c', name: 'Cyril' },
  ];
  const saved = {
    client_id: 'a', client_name: 'Anil', client_gstin: '32AAAAA0000A1Z5', client_phone: '9000000001',
    client_address: 'Market Road', place_of_supply: 'Kerala',
  };

  it('takes every detail from the client chosen', () => {
    expect(estimateParty(saved, 'b', clients)).toMatchObject({
      party: { client_id: 'b', client_name: 'Bose', client_gstin: '29BBBBB0000B1Z5', client_phone: '9000000002', client_address: 'Hill Road', place_of_supply: 'Karnataka' },
      state: 'Karnataka',
    });
  });
  it('a client with no details gets none of the last one\'s', () => {
    expect(estimateParty(saved, 'c', clients).party).toEqual({ client_id: 'c', client_name: 'Cyril', client_gstin: null, client_phone: null, client_address: null, place_of_supply: null });
  });
  it('the same client keeps what only the estimate holds', () => {
    const bare = [{ id: 'a', name: 'Anil' }];
    expect(estimateParty(saved, 'a', bare).party).toEqual({ ...saved, client_name: 'Anil' });
  });
});
