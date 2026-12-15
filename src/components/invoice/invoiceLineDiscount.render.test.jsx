import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

/**
 * An A4 invoice of a discounted bill: the LINES and the HSN / tax-by-rate
 * tables print each line's figures after its share of the bill discount
 * (GST after the discount), so every column adds up to the totals to the
 * paisa. Before, the totals were right (PR 364) but each line still showed
 * its taxable value and GST on the full price. Sample data is made up.
 *
 * The bill: 1320 + 35 + 85 = 1440.00 of goods (5%, 5%, 18%), 550 off.
 *   shares 504.17 / 13.37 / 32.46 (the last takes the rounding)
 *   taxable 815.83 / 21.63 / 52.54 = 890.00
 *   GST 40.79 / 1.08 / 9.46 = 51.33 (CGST 25.67, SGST 25.66)
 */
vi.mock('react-dom', async (importOriginal) => ({ ...(await importOriginal()), createPortal: (el) => el }));
globalThis.React = React;

const { default: InvoiceTemplate } = await import('./InvoiceTemplate');
const { computePosTotals } = await import('../../pages/sales/lib/posTotals');
const { withSaleDiscount, invoiceDiscountTotals, apportion } = await import('../../lib/invoiceBillDiscount');
const { buildInvoicePrintData } = await import('../../lib/invoicePrintData');
const { orderDiscountShares } = await import('../../lib/orderDiscount');

const SHOP = { name: 'Sample Traders', state: 'Karnataka', gst_no: '29AAAAA0000A1Z5', tax_mode: 'EXCLUSIVE' };
const CLIENT = { id: 'c1', name: 'Test Buyer', state: 'Karnataka' };
const text = (html) => html.replace(/<[^>]+>/g, '|').replace(/&#x27;/g, "'").replace(/\|+/g, '|');
const p = (n) => Math.round(Number(n) * 100);
const sumP = (xs) => xs.reduce((a, x) => a + p(x), 0);

const LINES = [
  { name: 'Item one', quantity: 1, price: 1320, taxRate: 5, hsn_code: '1001' },
  { name: 'Item two', quantity: 1, price: 35, taxRate: 5, hsn_code: '1001' },
  { name: 'Item three', quantity: 1, price: 85, taxRate: 18, hsn_code: '2002' },
];
const saleOf = (taxMode, gstAfterDiscount = true, lines = LINES, discount = 550) => {
  const t = computePosTotals(lines, { taxMode, discount: String(discount) });
  // GST on the full lines, discount after it (old rule): 1440 + 83.05 - 550.
  const total = gstAfterDiscount ? Math.round(t.total * 100) / 100 : 973.05;
  return { id: 's9', discount, gst_after_discount: gstAfterDiscount, delivery_method: 'PICKUP', totalAmount: total, items: lines };
};
const autoInvoice = (sale, extra = {}) => ({
  id: `INV-${sale.id}`, invoice_number: 'INV-0009', sale_id: sale.id, invoice_date: '2026-12-10', client_id: 'c1',
  grand_total: sale.totalAmount, paid_amount: sale.totalAmount, payment_status: 'PAID', items: sale.items,
  taxable_amount: 0, tax_total: 0, cgst_amount: 0, sgst_amount: 0, igst_amount: 0, discount_total: 0, round_off: 0,
  ...extra,
});
const itemsOf = (lines) => lines.map((l) => ({ qty: l.quantity, rate: l.price, taxRate: l.taxRate }));

/** The classic table's line rows, as arrays of cell texts. */
function classicRows(html) {
  const body = html.slice(html.indexOf('<tbody>'), html.indexOf('</tbody>'));
  return [...body.matchAll(/<tr class="border-b border-slate-200">(.*?)<\/tr>/g)]
    .map((m) => [...m[1].matchAll(/<td[^>]*>(.*?)<\/td>/g)].map((c) => c[1].replace(/<[^>]+>/g, '')));
}
/** The classic HSN summary's rows (HSN, Taxable, Rate, CGST, SGST | IGST). */
function hsnRows(html) {
  const at = html.indexOf('HSN / Tax Summary');
  const body = html.slice(html.indexOf('<tbody>', at), html.indexOf('</tbody>', at));
  return [...body.matchAll(/<tr[^>]*>(.*?)<\/tr>/g)].map((m) => [...m[1].matchAll(/<td[^>]*>(.*?)<\/td>/g)].map((c) => c[1]));
}
/** The classic TOTAL row's cells. */
function classicTotalRow(html) {
  const m = html.match(/<tr class="bg-slate-50 border-t-2 border-slate-900 font-bold">(.*?)<\/tr>/);
  return [...m[1].matchAll(/<td[^>]*>(.*?)<\/td>/g)].map((c) => c[1]);
}

describe('apportion: whole paise that add up to the target', () => {
  it('is plain rounding when rounding already adds up; else no figure moves more than a paisa', () => {
    expect(apportion([4079.15, 108.15, 945.72], 5133)).toEqual([4079, 108, 946]);
    expect(apportion([2039.5, 54, 473], 2567)).toEqual([2040, 54, 473]);
    // three halves of a paisa owed: 1 + 1 + 1 = 3 raw 0.5s, target 2
    expect(apportion([0.5, 0.5, 0.5], 2)).toEqual([1, 1, 0]);
    expect(apportion([], 0)).toEqual([]);
  });
});

describe('GST after the discount: line figures', () => {
  const sale = saleOf('EXCLUSIVE');
  const inv = withSaleDiscount(autoInvoice(sale), sale);

  it('each line: its share, taxable value and GST after it; every column adds up to the totals', () => {
    const t = invoiceDiscountTotals(inv, { items: itemsOf(LINES), taxMode: 'EXCLUSIVE' });
    expect(t.lines.map((l) => l.discount)).toEqual(orderDiscountShares([1320, 35, 85], 550).shares);
    expect(t.lines.map((l) => [l.taxable, l.gst, l.cgst, l.sgst])).toEqual([
      [815.83, 40.79, 20.40, 20.39],
      [21.63, 1.08, 0.54, 0.54],
      [52.54, 9.46, 4.73, 4.73],
    ]);
    expect(sumP(t.lines.map((l) => l.taxable))).toBe(p(t.taxable));
    expect(sumP(t.lines.map((l) => l.cgst))).toBe(p(t.cgst));
    expect(sumP(t.lines.map((l) => l.sgst))).toBe(p(t.sgst));
    expect(sumP(t.lines.map((l) => l.amount))).toBe(p(t.taxable) + p(t.gst));
    expect(sumP(t.rateSummary.map((r) => r.taxable))).toBe(p(t.taxable));
    expect(sumP(t.rateSummary.map((r) => r.cgst))).toBe(p(t.cgst));
  });

  it('the old rule (GST before the discount): no per-line figures; the lines print as before', () => {
    const old = saleOf('EXCLUSIVE', false);
    const t = invoiceDiscountTotals(withSaleDiscount(autoInvoice(old), old), { items: itemsOf(LINES), taxMode: 'EXCLUSIVE' });
    expect(t.lines).toBeNull();
  });

  it('many random bills, every mode, intra- and inter-state: the columns add up to the paisa', () => {
    let seed = 7;
    const rnd = () => { seed = (seed * 1103515245 + 12345) % 2147483648; return seed / 2147483648; };
    const rates = [0, 5, 12, 18, 28];
    for (let n = 0; n < 1500; n += 1) {
      const lines = Array.from({ length: 1 + Math.floor(rnd() * 7) }, (_, i) => ({
        name: `L${i}`, quantity: 1 + Math.floor(rnd() * 5) + (rnd() < 0.2 ? 0.25 : 0),
        price: Math.round(rnd() * 99999) / 100 + 0.01, taxRate: rates[Math.floor(rnd() * rates.length)],
      }));
      const gross = lines.reduce((a, l) => a + l.quantity * l.price, 0);
      const disc = Math.round(rnd() * gross * 0.6 * 100) / 100;
      const mode = rnd() < 0.5 ? 'EXCLUSIVE' : 'INCLUSIVE';
      const interstate = rnd() < 0.3;
      const s = saleOf(mode, true, lines, disc);
      const t = invoiceDiscountTotals(withSaleDiscount(autoInvoice(s), s), { items: itemsOf(lines), taxMode: mode, interstate });
      if (!t) continue; // a discount that rounds to 0
      const L = t.lines;
      expect(sumP(L.map((l) => l.taxable))).toBe(p(t.taxable));
      expect(sumP(L.map((l) => l.gst))).toBe(p(t.gst));
      expect(sumP(L.map((l) => l.cgst))).toBe(p(t.cgst));
      expect(sumP(L.map((l) => l.sgst))).toBe(p(t.sgst));
      expect(sumP(L.map((l) => l.igst))).toBe(p(t.igst));
      expect(sumP(L.map((l) => l.discount))).toBe(p(t.discount));
      expect(sumP(t.rateSummary.map((r) => r.taxable))).toBe(p(t.taxable));
      expect(sumP(t.rateSummary.map((r) => r.cgst + r.sgst + r.igst))).toBe(p(t.gst));
      expect(sumP(t.rateSummary.map((r) => r.cgst))).toBe(p(t.cgst));
      // no line moves more than a paisa from its own unrounded GST
      for (const l of L) expect(Math.abs(p(l.cgst) - p(l.sgst))).toBeLessThanOrEqual(1);
    }
  }, 60000);
});

describe('every A4 layout prints the line figures after the discount', () => {
  const sale = saleOf('EXCLUSIVE');
  const inv = withSaleDiscount(autoInvoice(sale), sale);
  const render = (theme, biz = SHOP, invoice = inv) => renderToStaticMarkup(
    <InvoiceTemplate previewMode invoice={invoice} businessProfile={biz} client={CLIENT} onClose={() => {}} themeOverride={theme} />);

  for (const theme of [null, 'emerald', 'bold']) {
    it(`classic${theme ? ` (${theme})` : ''}: the line columns and the HSN summary add up to the totals`, () => {
      const html = render(theme);
      const rows = classicRows(html);
      // # | Description | HSN | Qty | Rate | Taxable | GST% | CGST | SGST | Amount
      expect(rows.map((r) => r.slice(4))).toEqual([
        ['1320.00', '815.83', '5%', '20.40', '20.39', '856.62'],
        ['35.00', '21.63', '5%', '0.54', '0.54', '22.71'],
        ['85.00', '52.54', '18%', '4.73', '4.73', '62.00'],
      ]);
      const total = classicTotalRow(html);
      expect(total.slice(1, 5)).toEqual(['890.00', '', '25.67', '25.66']);
      expect(sumP(rows.map((r) => r[5]))).toBe(p(total[1]));
      expect(sumP(rows.map((r) => r[7]))).toBe(p(total[3]));
      expect(sumP(rows.map((r) => r[8]))).toBe(p(total[4]));
      // the totals block agrees: Subtotal 1440 - Discount 550 = 890; CGST 25.67, SGST 25.66
      expect(text(html)).toMatch(/Discount\|- ₹550\.00\|CGST\|₹25\.67\|SGST\|₹25\.66/);
      // HSN summary: 1001 (lines one and two), 2002
      const hsn = hsnRows(html);
      expect(hsn).toEqual([
        ['1001', '837.46', '5%', '20.94', '20.93'],
        ['2002', '52.54', '18%', '4.73', '4.73'],
      ]);
      expect(sumP(hsn.map((r) => r[1]))).toBe(89000);
      expect(sumP(hsn.map((r) => r[3]))).toBe(2567);
      expect(sumP(hsn.map((r) => r[4]))).toBe(2566);
      // the GST on the full lines (66.00 at 5%: 33.00 + 33.00) is gone
      expect(rows.flat()).not.toContain('33.00');
    });
  }

  it('classic, other-state bill: one IGST column that adds up to the IGST total', () => {
    const html = render(null, SHOP, { ...inv, is_interstate: true });
    const rows = classicRows(html);
    expect(rows.map((r) => r[7])).toEqual(['40.79', '1.08', '9.46']);
    expect(classicTotalRow(html)[3]).toBe('51.33');
    expect(hsnRows(html).map((r) => r[3])).toEqual(['41.87', '9.46']);
  });

  for (const theme of ['modern', 'compact', 'letterhead']) {
    it(`${theme}: the rate stays the list price, the amount is the line after its share with its GST`, () => {
      const t = text(render(theme));
      expect(t).toMatch(/Item one\|.*?1320\.00\|5%\|856\.62\|/);
      expect(t).toMatch(/Item two\|.*?35\.00\|5%\|22\.71\|/);
      expect(t).toMatch(/Item three\|.*?85\.00\|18%\|62\.00\|/);
      // 856.62 + 22.71 + 62.00 = 941.33 = Subtotal - Discount + CGST + SGST
      expect(85662 + 2271 + 6200).toBe(144000 - 55000 + 2567 + 2566);
      expect(t).not.toContain('1386.00'); // line one with its full-price GST
    });
  }

  for (const model of ['model-classic', 'model-modern', 'model-bold', 'model-compact']) {
    it(`${model}: taxable value per line, the share in the Discount column, tax by rate adds up`, () => {
      const t = text(render(model));
      expect(t).toMatch(/Item one\|.*?1,320\.00\|504\.17\|815\.83\|5%\|/);
      expect(t).toMatch(/Item two\|.*?35\.00\|13\.37\|21\.63\|5%\|/);
      expect(t).toMatch(/Item three\|.*?85\.00\|32\.46\|52\.54\|18%\|/);
      if (model === 'model-compact') {
        expect(t).toContain('5%: taxable 837.46, CGST 20.94, SGST 20.93 · 18%: taxable 52.54, CGST 4.73, SGST 4.73 · total tax 51.33');
      } else {
        expect(t).toContain('|5%|837.46|20.94|20.93|41.87|18%|52.54|4.73|4.73|9.46|Total|890.00|25.67|25.66|51.33|');
      }
    });
  }

  it('a model with the Discount column switched off adds no column: the lines still print after the discount', () => {
    const biz = { ...SHOP, print_settings: { invoiceTemplate: 'model-classic', invOpts: { discountCol: false } } };
    const d = buildInvoicePrintData({ invoice: inv, business: biz, client: CLIENT, opts: { discountCol: false } });
    expect(d.show.discountCol).toBe(false);
    expect(d.lines.map((l) => l.taxable)).toEqual([815.83, 21.63, 52.54]);
    expect(sumP(d.lines.map((l) => l.taxable))).toBe(p(d.totals.taxable));
    expect(sumP(d.lines.map((l) => l.cgst))).toBe(p(d.totals.cgst));
  });

  it('INCLUSIVE prices: taxable = the line after its share less the GST inside; columns add up', () => {
    const biz = { ...SHOP, tax_mode: 'INCLUSIVE' };
    const s = saleOf('INCLUSIVE');
    const i2 = withSaleDiscount(autoInvoice(s), s);
    const html = render(null, biz, i2);
    const rows = classicRows(html);
    const total = classicTotalRow(html);
    expect(rows.map((r) => r[4])).toEqual(['1320.00', '35.00', '85.00']);
    expect(sumP(rows.map((r) => r[5]))).toBe(p(total[1]));
    expect(sumP(rows.map((r) => r[7]))).toBe(p(total[3]));
    expect(sumP(rows.map((r) => r[8]))).toBe(p(total[4]));
    // the line amounts are the lines after their shares: 1440 - 550
    expect(sumP(rows.map((r) => r[9]))).toBe(89000);
  });

  it('/embed/invoice (the phone prints through it): the bill read as the embed reads it, the shop\'s saved design', () => {
    // InvoiceEmbed reads sales(id, discount, gst_after_discount, delivery_method)
    // and renders InvoiceTemplate with no theme override.
    const embedSale = { id: 's9', discount: 550, gst_after_discount: true, delivery_method: 'PICKUP' };
    const row = withSaleDiscount(autoInvoice(sale), embedSale);
    for (const design of ['classic', 'model-classic']) {
      const biz = { ...SHOP, print_settings: { invoiceTemplate: design } };
      // previewMode renders the same sheet in place of the portal (no DOM here).
      const t = text(renderToStaticMarkup(<InvoiceTemplate previewMode invoice={row} businessProfile={biz} client={CLIENT} onClose={() => {}} />));
      expect(t).toContain('815.83');
      expect(t).toContain('52.54');
      expect(t).toContain('941.33');
    }
  });
});

describe('the old rule (GST before the discount) is left as it was, and already adds up', () => {
  const old = saleOf('EXCLUSIVE', false);
  const inv = withSaleDiscount(autoInvoice(old), old);

  it('classic: the lines carry the GST on the full lines, which is the GST the totals print', () => {
    const html = renderToStaticMarkup(<InvoiceTemplate previewMode invoice={inv} businessProfile={SHOP} client={CLIENT} onClose={() => {}} />);
    const rows = classicRows(html);
    expect(rows.map((r) => r.slice(4, 9))).toEqual([
      ['1320.00', '1320.00', '5%', '33.00', '33.00'],
      ['35.00', '35.00', '5%', '0.88', '0.87'],
      ['85.00', '85.00', '18%', '7.65', '7.65'],
    ]);
    const total = classicTotalRow(html);
    expect(total.slice(1, 5)).toEqual(['1440.00', '', '41.53', '41.52']);
    expect(sumP(rows.map((r) => r[5]))).toBe(p(total[1]));
    expect(sumP(rows.map((r) => r[7]))).toBe(p(total[3]));
    expect(sumP(rows.map((r) => r[8]))).toBe(p(total[4]));
    expect(text(html)).toContain('|Subtotal|₹1440.00|CGST|₹41.53|SGST|₹41.52|Discount|- ₹550.00|Grand Total|₹973.05|');
  });

  it('a model: the lines are the full lines, the tax by rate adds up to the totals', () => {
    const d = buildInvoicePrintData({ invoice: inv, business: SHOP, client: CLIENT });
    expect(d.lines.map((l) => l.taxable)).toEqual([1320, 35, 85]);
    expect(d.lines.map((l) => l.discount)).toEqual([null, null, null]);
    expect(sumP(d.lines.map((l) => l.taxable))).toBe(p(d.totals.taxable));
    expect(sumP(d.rateSummary.map((r) => r.cgst + r.sgst))).toBe(p(d.totals.totalTax));
  });
});
