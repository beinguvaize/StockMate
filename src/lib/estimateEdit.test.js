import { describe, it, expect } from 'vitest';
import { estimateEditBasis, estimateEditTotals } from './estimateEdit';
import { documentGst, documentFinalTotal } from './documentTotals';

const SHOP = 'Kerala';
const line = (qty, rate, taxRate, disc = 0) => ({ productId: 'p', name: 'Rice', qty, rate, taxRate, disc, hsn: '1006' });
/** An estimate as the New document page saves it. */
const saved = (lines, mode, charges = '', discount = '') => {
  const g = documentGst(lines, true, SHOP, SHOP, mode);
  return {
    items: JSON.parse(JSON.stringify(g.items)), taxable_amount: g.taxable, tax_total: g.totalTax, round_off: g.roundOff,
    discount_total: Number(discount) || 0, grand_total: documentFinalTotal(g, charges, discount),
  };
};
const opened = (est, shop, lines = est.items) => estimateEditTotals(lines, estimateEditBasis(est, shop), SHOP, SHOP);

describe('opening a saved estimate changes nothing', () => {
  for (const mode of ['EXCLUSIVE', 'INCLUSIVE', 'NONE']) {
    it(mode, () => {
      let seed = 11;
      const rnd = (n) => { seed = (seed * 48271) % 2147483647; return seed % n; };
      for (let k = 0; k < 500; k += 1) {
        const lines = Array.from({ length: 1 + rnd(4) }, () => line(1 + rnd(9), (100 + rnd(90000)) / 100, [0, 5, 12, 18][rnd(4)], [0, 0, 7.5][rnd(3)]));
        const est = saved(lines, mode, ['', '50', '12.5'][rnd(3)], ['', '20'][rnd(2)]);
        const o = opened(est, mode);
        expect([o.total, o.gst.taxable, o.gst.totalTax, o.discountTotal]).toEqual([est.grand_total, est.taxable_amount, est.tax_total, est.discount_total]);
      }
    });
  }
});

describe('what an edit does', () => {
  it('prices with GST in them: no GST on top', () => {
    const est = saved([line(2, 105, 5)], 'INCLUSIVE', '50', '20');
    expect(est.grand_total).toBe(240);
    expect(opened(est, 'INCLUSIVE').total).toBe(240); // was 221
    const three = opened(est, 'INCLUSIVE', [{ ...est.items[0], qty: 3 }]);
    expect([three.gst.taxable, three.gst.totalTax, three.adjust, three.total]).toEqual([300, 15, 30, 345]);
  });

  it('a document made with the other price rule than the shop\'s keeps its own', () => {
    expect(opened(saved([line(1, 105, 5)], 'INCLUSIVE'), 'EXCLUSIVE').total).toBe(105);
    expect(opened(saved([line(1, 100, 5)], 'EXCLUSIVE'), 'INCLUSIVE').total).toBe(105);
  });

  it('one the old editor saved with GST on top goes back to its price rule', () => {
    const est = saved([line(2, 105, 5)], 'INCLUSIVE');
    const broken = { ...est, taxable_amount: 210, tax_total: 10.5, round_off: 0.5, grand_total: 221 };
    expect(opened(broken, 'INCLUSIVE').total).toBe(210);
  });

  it('nothing to read it from: the shop\'s setting', () => {
    const est = { items: [{ name: 'A', qty: 1, rate: 105, taxRate: 5 }], grand_total: null };
    expect(opened(est, 'INCLUSIVE').total).toBe(105);
    expect(opened(est, 'EXCLUSIVE').total).toBe(110);
    expect(opened(est, 'NONE').total).toBe(105);
  });

  it('a discount bigger than the goods is kept whole for the next change', () => {
    const est = { ...saved([line(1, 100, 0)], 'EXCLUSIVE', '', '150') };
    expect(est.grand_total).toBe(0);
    expect(opened(est, 'EXCLUSIVE').total).toBe(0);
    expect(opened(est, 'EXCLUSIVE', [{ ...est.items[0], qty: 2 }]).total).toBe(50); // was 100
    // with a line discount too: discount_total holds both (documentDiscountTotal)
    const both = saved([line(1, 100, 0, 10)], 'EXCLUSIVE', '', '150');
    both.discount_total = 160;
    expect(opened(both, 'EXCLUSIVE', [{ ...both.items[0], qty: 2 }]).total).toBe(30);
    // a document that is 0 with no bill discount stays as it was
    const free = saved([line(1, 0, 0)], 'EXCLUSIVE');
    expect(opened(free, 'EXCLUSIVE', [{ ...free.items[0], qty: 2, rate: 40 }]).total).toBe(80);
  });

  it('a discount bigger than what is left gives 0, not a total below it', () => {
    const est = saved([line(2, 100, 0)], 'EXCLUSIVE', '', '150');
    expect(opened(est, 'EXCLUSIVE', [{ ...est.items[0], qty: 1 }]).total).toBe(0);
  });
});

describe('a total stopped at 0 keeps the charges through another save', () => {
  it('goods 100, charges 50, discount 120; goods taken to 0 and back', () => {
    const est = saved([line(1, 100, 0)], 'EXCLUSIVE', '50', '120');
    const basis = estimateEditBasis(est, 'EXCLUSIVE');
    const free = estimateEditTotals([{ ...est.items[0], rate: 0 }], basis, SHOP, SHOP);
    expect(free.total).toBe(0);
    const again = { ...est, items: free.gst.items, taxable_amount: 0, discount_total: free.discountTotal, grand_total: 0 };
    expect(opened(again, 'EXCLUSIVE', [{ ...again.items[0], rate: 100 }]).total).toBe(30);
  });
});
