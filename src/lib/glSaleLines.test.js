import { describe, it, expect } from 'vitest';
import {
  isGlPostedSale, saleGstAmount, returnGstAmount, saleGlEntry, saleReceiptGlEntry,
  inferredSaleReceiptGlEntry, salesReturnGlEntry, isReturnOnVoidedBill,
} from './glSaleLines';
import { clientPaymentGlEntry } from './glPaymentLines';

const r2 = (n) => Math.round(n * 100) / 100;

/** Balance per account code (debit - credit) and the trial-balance totals. */
function book(entries) {
  const bal = {};
  let dr = 0;
  let cr = 0;
  for (const e of entries) {
    if (!e) continue;
    for (const l of [...e.lines, ...(e.cogsLines || [])]) {
      bal[l.accountCode] = r2((bal[l.accountCode] || 0) + l.debit - l.credit);
      dr += l.debit;
      cr += l.credit;
    }
  }
  return { bal, dr: r2(dr), cr: r2(cr) };
}

const item = (line_total, tax_rate) => ({ line_total, tax_rate, deleted_at: null });

describe('the sale journal (gl_post_sale_row)', () => {
  it('always debits Receivables, credits Sales net of GST and Output GST', () => {
    const e = saleGlEntry({ id: 's1', date: '2026-11-05T10:30:00', totalAmount: 118, totalCogs: 60, paymentMethod: 'CASH' }, [item(100, 18)], 'EXCLUSIVE');
    expect(e.date).toBe('2026-11-05');
    expect(e.lines.map((l) => [l.accountCode, l.debit, l.credit])).toEqual([
      ['1100', 118, 0], ['4000', 0, 100], ['2200', 0, 18],
    ]);
    expect(e.cogsLines.map((l) => [l.accountCode, l.debit, l.credit])).toEqual([['5000', 60, 0], ['1200', 0, 60]]);
  });

  it('never debits Cash, whatever the method or customer', () => {
    for (const paymentMethod of ['CASH', 'UPI', 'CREDIT', 'BANK']) {
      const e = saleGlEntry({ id: 's', date: '2026-11-05', totalAmount: 50, paymentMethod, customerInfo: { id: 'c1' } }, [], null);
      expect(e.lines.find((l) => l.debit > 0).accountCode).toBe('1100');
    }
  });

  it('a voided, cancelled, failed, refunded, deleted or zero sale posts nothing, COGS included', () => {
    const base = { id: 's', date: '2026-11-05', totalAmount: 100, totalCogs: 40 };
    expect(saleGlEntry({ ...base, voided_at: '2026-11-06' }, [], null)).toBeNull();
    expect(saleGlEntry({ ...base, paymentStatus: 'voided' }, [], null)).toBeNull();
    expect(saleGlEntry({ ...base, status: 'CANCELLED' }, [], null)).toBeNull();
    expect(saleGlEntry({ ...base, status: 'FAILED' }, [], null)).toBeNull();
    expect(saleGlEntry({ ...base, paymentStatus: 'REFUNDED' }, [], null)).toBeNull();
    expect(saleGlEntry({ ...base, deleted_at: '2026-11-06' }, [], null)).toBeNull();
    expect(saleGlEntry({ ...base, totalAmount: 0 }, [], null)).toBeNull();
    expect(isGlPostedSale({ ...base, paymentStatus: 'PAID' })).toBe(true);
  });

  it('no Output GST line when the GST is 0', () => {
    const e = saleGlEntry({ id: 's', date: '2026-11-05', totalAmount: 100 }, [item(100, 0)], 'EXCLUSIVE');
    expect(e.lines.map((l) => l.accountCode)).toEqual(['1100', '4000']);
  });
});

describe('GST, the server\'s sale_gst_amount', () => {
  it('EXCLUSIVE (and no tax mode) is line_total x rate', () => {
    expect(saleGstAmount([item(100, 18), item(50, 5)], 'EXCLUSIVE', 1000)).toBe(20.5);
    expect(saleGstAmount([item(100, 18)], null, 1000)).toBe(18);
  });
  it('INCLUSIVE takes the GST out of the line', () => {
    expect(saleGstAmount([item(118, 18)], 'INCLUSIVE', 118)).toBe(18);
    expect(saleGstAmount([item(100, 12)], 'inclusive', 100)).toBe(10.71);
  });
  it('NONE mode is 0 whatever the line rates', () => {
    expect(saleGstAmount([item(100, 18)], 'NONE', 118)).toBe(0);
  });
  it('deleted lines are skipped; GST above the bill or negative is 0 (the clamp)', () => {
    expect(saleGstAmount([item(100, 18), { line_total: 100, tax_rate: 18, deleted_at: 'x' }], 'EXCLUSIVE', 200)).toBe(18);
    expect(saleGstAmount([item(100, 18)], 'EXCLUSIVE', 10)).toBe(0);
    expect(saleGstAmount([item(-100, 18)], 'EXCLUSIVE', 10)).toBe(0);
  });
  it('a return uses the rate billed on its own lines', () => {
    expect(returnGstAmount([item(50, 18)], 'EXCLUSIVE', 59)).toBe(9);
  });
});

describe('sale receipts from the cash ledger (gl_post_sale_receipt_row)', () => {
  it('IN: Dr Cash / Cr Receivables on the ledger row\'s date', () => {
    const e = saleReceiptGlEntry({ id: 'ATX-1', ref_type: 'SALE', direction: 'IN', amount: 118, date: '2026-11-07' });
    expect(e.date).toBe('2026-11-07');
    expect(e.lines.map((l) => [l.accountCode, l.debit, l.credit])).toEqual([['1000', 118, 0], ['1100', 0, 118]]);
  });
  it('OUT (a refund): Dr Receivables / Cr Cash', () => {
    const e = saleReceiptGlEntry({ id: 'ATX-2', ref_type: 'SALE', direction: 'OUT', amount: 20, date: '2026-11-07' });
    expect(e.lines.map((l) => [l.accountCode, l.debit, l.credit])).toEqual([['1100', 20, 0], ['1000', 0, 20]]);
  });
  it('not a SALE row, or zero, posts nothing', () => {
    expect(saleReceiptGlEntry({ ref_type: 'PAYMENT', direction: 'IN', amount: 5 })).toBeNull();
    expect(saleReceiptGlEntry({ ref_type: 'SALE', direction: 'IN', amount: 0 })).toBeNull();
  });
});

describe('the inferred receipt for a sale with no ledger row', () => {
  const s = { id: 's', date: '2026-10-01', totalAmount: 200, paidAmount: 200, paymentMethod: 'CASH' };
  it('paidAmount, on the sale\'s day, when no SALE ledger row exists', () => {
    const e = inferredSaleReceiptGlEntry(s, false);
    expect(e.date).toBe('2026-10-01');
    expect(e.lines.map((l) => [l.accountCode, l.debit, l.credit])).toEqual([['1000', 200, 0], ['1100', 0, 200]]);
  });
  it('nothing once a ledger row exists, for a credit/udhaar bill, a void, or nothing paid', () => {
    expect(inferredSaleReceiptGlEntry(s, true)).toBeNull();
    expect(inferredSaleReceiptGlEntry({ ...s, paymentMethod: 'CREDIT' }, false)).toBeNull();
    expect(inferredSaleReceiptGlEntry({ ...s, paymentMethod: 'udhaar' }, false)).toBeNull();
    expect(inferredSaleReceiptGlEntry({ ...s, voided_at: 'x' }, false)).toBeNull();
    expect(inferredSaleReceiptGlEntry({ ...s, paymentStatus: 'VOIDED' }, false)).toBeNull();
    expect(inferredSaleReceiptGlEntry({ ...s, paidAmount: 0 }, false)).toBeNull();
  });
});

describe('the sales return journal (gl_post_sales_returns)', () => {
  const items = [{ line_total: 50, tax_rate: 18, quantity: 1, cost_price: 30, deleted_at: null }];
  it('walk-in: Dr Sales net, Dr Output GST, Cr Cash; Dr Inventory / Cr COGS for the cost', () => {
    const e = salesReturnGlEntry({ id: 'CRN-1', date: '2026-11-10', total_amount: 59, client_id: null }, items, 'EXCLUSIVE');
    expect(e.date).toBe('2026-11-10');
    expect(e.lines.map((l) => [l.accountCode, l.debit, l.credit])).toEqual([['4000', 50, 0], ['2200', 9, 0], ['1000', 0, 59]]);
    expect(e.cogsLines.map((l) => [l.accountCode, l.debit, l.credit])).toEqual([['1200', 30, 0], ['5000', 0, 30]]);
  });
  it('for a client: Cr Receivables; an empty client_id is a walk-in', () => {
    const e = salesReturnGlEntry({ id: 'CRN-2', date: '2026-11-10', total_amount: 59, client_id: 'C1' }, items, 'EXCLUSIVE');
    expect(e.lines.at(-1).accountCode).toBe('1100');
    const w = salesReturnGlEntry({ id: 'CRN-3', date: '2026-11-10', total_amount: 59, client_id: '' }, items, 'EXCLUSIVE');
    expect(w.lines.at(-1).accountCode).toBe('1000');
  });
  it('a zero return posts nothing', () => {
    expect(salesReturnGlEntry({ id: 'CRN-4', total_amount: 0 }, items, null)).toBeNull();
  });
  // 20270167: a voided bill takes its returns out of the GL with it.
  it.each([
    ['voided_at set', { voided_at: '2026-11-12T10:00:00Z', status: null, paymentStatus: 'PAID' }],
    ['status VOIDED', { voided_at: null, status: 'voided', paymentStatus: null }],
    ['paymentStatus CANCELLED', { voided_at: null, status: null, paymentStatus: 'CANCELLED' }],
  ])('a return on a voided bill posts nothing (%s)', (_, sale) => {
    const r = { id: 'CRN-V', date: '2026-11-10', total_amount: 59, client_id: 'C1', sale_id: 'S1', sale };
    expect(isReturnOnVoidedBill(r)).toBe(true);
    expect(salesReturnGlEntry(r, items, 'EXCLUSIVE')).toBeNull();
  });
  it('a return on a counted bill, or with no bill, still posts', () => {
    const counted = { id: 'CRN-C', date: '2026-11-10', total_amount: 59, client_id: 'C1', sale_id: 'S1',
      sale: { voided_at: null, status: 'COMPLETED', paymentStatus: 'PAID' } };
    expect(isReturnOnVoidedBill(counted)).toBe(false);
    expect(salesReturnGlEntry(counted, items, 'EXCLUSIVE').lines.at(-1).credit).toBe(59);
    const noBill = { id: 'CRN-N', date: '2026-11-10', total_amount: 59, client_id: null, sale_id: null, sale: null };
    expect(isReturnOnVoidedBill(noBill)).toBe(false);
    expect(salesReturnGlEntry(noBill, items, 'EXCLUSIVE')).not.toBeNull();
  });
});

// ── tie-outs, worked by hand ────────────────────────────────────────────────

describe('tie-out: cash sale to a walk-in (GST shop, EXCLUSIVE 18%)', () => {
  // 2 x 50 = 100 + 18 GST = 118, cost 60, paid 118 at the till.
  const sale = { id: 's1', date: '2026-11-05', totalAmount: 118, totalCogs: 60, paidAmount: 118, paymentMethod: 'CASH', paymentStatus: 'PAID' };
  const tb = book([
    saleGlEntry(sale, [item(100, 18)], 'EXCLUSIVE'),
    saleReceiptGlEntry({ id: 'ATX-1', ref_type: 'SALE', ref_id: 's1', direction: 'IN', amount: 118, date: '2026-11-05' }),
  ]);
  it('Cash 118, Receivables 0, Sales 100 Cr, Output GST 18 Cr, COGS 60, Inventory 60 Cr', () => {
    expect(tb.bal).toEqual({ 1000: 118, 1100: 0, 4000: -100, 2200: -18, 5000: 60, 1200: -60 });
  });
  it('balances: Dr 296 = Cr 296', () => {
    expect(tb.dr).toBe(296);
    expect(tb.cr).toBe(296);
  });
});

describe('tie-out: cash sale to a named client', () => {
  const sale = { id: 's2', date: '2026-11-05', totalAmount: 590, totalCogs: 300, paidAmount: 590, paymentMethod: 'UPI', paymentStatus: 'PAID', customerInfo: { id: 'C1' }, shopId: 'C1' };
  const tb = book([
    saleGlEntry(sale, [item(500, 18)], 'EXCLUSIVE'),
    saleReceiptGlEntry({ id: 'ATX-2', ref_type: 'SALE', ref_id: 's2', direction: 'IN', amount: 590, date: '2026-11-05' }),
  ]);
  it('Receivables end at 0; Cash 590; Sales 500 Cr; Output GST 90 Cr', () => {
    expect(tb.bal['1100']).toBe(0);
    expect(tb.bal['1000']).toBe(590);
    expect(tb.bal['4000']).toBe(-500);
    expect(tb.bal['2200']).toBe(-90);
  });
  it('balances: Dr 1480 = Cr 1480', () => {
    expect(tb.dr).toBe(1480);
    expect(tb.cr).toBe(1480);
  });
});

describe('tie-out: credit sale, part paid later', () => {
  // 1000 + 180 GST = 1180 on CREDIT, cost 700. The client pays 500 on 20 Nov
  // (a client_payments row; a CREDIT bill gets no cash-ledger row, and its
  // paidAmount of 500 makes no inferred receipt either).
  const sale = { id: 's3', date: '2026-11-05', totalAmount: 1180, totalCogs: 700, paidAmount: 500, paymentMethod: 'CREDIT', paymentStatus: 'PARTIAL' };
  const tb = book([
    saleGlEntry(sale, [item(1000, 18)], 'EXCLUSIVE'),
    inferredSaleReceiptGlEntry(sale, false),
    clientPaymentGlEntry({ id: 'CP-1', amount: 500, date: '2026-11-20' }),
  ]);
  it('Receivables 680 still owed; Cash 500; Sales 1000 Cr; GST 180 Cr', () => {
    expect(tb.bal).toEqual({ 1100: 680, 1000: 500, 4000: -1000, 2200: -180, 5000: 700, 1200: -700 });
  });
  it('balances: Dr 2380 = Cr 2380', () => {
    expect(tb.dr).toBe(2380);
    expect(tb.cr).toBe(2380);
  });
});

describe('tie-out: cash bill part paid at the till, rest collected later', () => {
  // 1180 on CASH, 300 at the till, 400 collected on 12 Nov (settle_sale_payment
  // raises paidAmount; post_sale_to_ledger writes a second SALE row for 400).
  const sale = { id: 's4', date: '2026-11-05', totalAmount: 1180, totalCogs: 0, paidAmount: 700, paymentMethod: 'CASH', paymentStatus: 'PARTIAL' };
  const tb = book([
    saleGlEntry(sale, [item(1000, 18)], 'EXCLUSIVE'),
    saleReceiptGlEntry({ id: 'ATX-3', ref_type: 'SALE', ref_id: 's4', direction: 'IN', amount: 300, date: '2026-11-05' }),
    saleReceiptGlEntry({ id: 'ATX-4', ref_type: 'SALE', ref_id: 's4', direction: 'IN', amount: 400, date: '2026-11-12' }),
  ]);
  it('Receivables 480, Cash 700', () => {
    expect(tb.bal['1100']).toBe(480);
    expect(tb.bal['1000']).toBe(700);
  });
  it('balances', () => expect(tb.dr).toBe(tb.cr));
});

describe('tie-out: a voided sale', () => {
  // Rung for 118 (cost 60), then voided. The server posts no sale journal and
  // no COGS for it.
  const sale = { id: 's5', date: '2026-11-05', totalAmount: 118, totalCogs: 60, paidAmount: 118, paymentMethod: 'CASH', paymentStatus: 'VOIDED', voided_at: '2026-11-05T12:00:00Z' };
  it('nothing posts: no sale, no COGS, no inferred receipt', () => {
    expect(saleGlEntry(sale, [item(100, 18)], 'EXCLUSIVE')).toBeNull();
    expect(inferredSaleReceiptGlEntry(sale, false)).toBeNull();
    expect(book([saleGlEntry(sale, [item(100, 18)], 'EXCLUSIVE')]).bal).toEqual({});
  });
});

describe('tie-out: a sales return after a cash sale (walk-in)', () => {
  // Sold 2 x 50 + 18% = 118, cost 60, paid. One returned: 50 + 9 = 59, cost 30,
  // refunded from the till. process_sales_return also lowers the sale's
  // totalCogs to 30, so the sale journal now carries COGS 30 -- that is what
  // the server holds (see the report for the open question on return cost).
  const sale = { id: 's6', date: '2026-11-05', totalAmount: 118, totalCogs: 30, paidAmount: 118, paymentMethod: 'CASH', paymentStatus: 'PAID' };
  const tb = book([
    saleGlEntry(sale, [item(100, 18)], 'EXCLUSIVE'),
    saleReceiptGlEntry({ id: 'ATX-5', ref_type: 'SALE', ref_id: 's6', direction: 'IN', amount: 118, date: '2026-11-05' }),
    salesReturnGlEntry({ id: 'CRN-5', date: '2026-11-10', total_amount: 59, client_id: null },
      [{ line_total: 50, tax_rate: 18, quantity: 1, cost_price: 30, deleted_at: null }], 'EXCLUSIVE'),
  ]);
  it('Cash 59, Receivables 0, Sales 50 Cr, Output GST 9 Cr', () => {
    expect(tb.bal['1000']).toBe(59);
    expect(tb.bal['1100']).toBe(0);
    expect(tb.bal['4000']).toBe(-50);
    expect(tb.bal['2200']).toBe(-9);
  });
  // The goods that stayed sold cost 30, yet the server's GL nets COGS to 0:
  // the return's cost is taken off the sale's totalCogs AND credited again by
  // the return journal. This test pins what the server holds, not what is right.
  it('COGS 0 and Inventory 0 as the server posts it (30 on the sale, 30 back on the return)', () => {
    expect(tb.bal['5000']).toBe(0);
    expect(tb.bal['1200']).toBe(0);
  });
  it('balances: Dr 355 = Cr 355', () => {
    expect(tb.dr).toBe(355);
    expect(tb.cr).toBe(355);
  });
});

describe('tie-out: a no-GST (NONE mode) shop', () => {
  // The lines carry 18% but the shop charges no GST: the whole 118 is revenue,
  // no Output GST line, on the sale and on the return.
  const sale = { id: 's7', date: '2026-11-05', totalAmount: 118, totalCogs: 50, paidAmount: 118, paymentMethod: 'CASH', paymentStatus: 'PAID' };
  const saleE = saleGlEntry(sale, [item(118, 18)], 'NONE');
  const retE = salesReturnGlEntry({ id: 'CRN-6', date: '2026-11-08', total_amount: 59, client_id: 'C9' },
    [{ line_total: 59, tax_rate: 18, quantity: 1, cost_price: 25, deleted_at: null }], 'NONE');
  const tb = book([
    saleE,
    saleReceiptGlEntry({ id: 'ATX-6', ref_type: 'SALE', ref_id: 's7', direction: 'IN', amount: 118, date: '2026-11-05' }),
    retE,
  ]);
  it('no Output GST anywhere', () => {
    expect(saleE.lines.some((l) => l.accountCode === '2200')).toBe(false);
    expect(retE.lines.some((l) => l.accountCode === '2200')).toBe(false);
    expect(tb.bal['2200']).toBeUndefined();
  });
  it('Sales 118 - 59 = 59 Cr; Cash 118; Receivables -59 (credit owed to the client)', () => {
    expect(tb.bal['4000']).toBe(-59);
    expect(tb.bal['1000']).toBe(118);
    expect(tb.bal['1100']).toBe(-59);
  });
  it('balances', () => expect(tb.dr).toBe(tb.cr));
});

describe('tie-out: GST shop, INCLUSIVE prices', () => {
  const tb = book([
    saleGlEntry({ id: 's8', date: '2026-11-05', totalAmount: 236, paymentMethod: 'CASH' }, [item(236, 18)], 'INCLUSIVE'),
    saleReceiptGlEntry({ id: 'ATX-7', ref_type: 'SALE', direction: 'IN', amount: 236, date: '2026-11-05' }),
  ]);
  it('Sales 200 Cr, Output GST 36 Cr, Cash 236, Receivables 0, balanced', () => {
    expect(tb.bal).toEqual({ 1100: 0, 4000: -200, 2200: -36, 1000: 236 });
    expect(tb.dr).toBe(tb.cr);
  });
});
