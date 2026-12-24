import { describe, it, expect } from 'vitest';
import { billNumbers, monthsOf, readTallyBills, tallyReads } from './tallyBills';
import { supabaseReads } from '../../pwaCaching.js';
import { tallyVouchers } from '../components/documents/TallyExportPanel';
import { buildTallyXml, voucherImbalance } from './tallyExport';
import { rng, pick, int } from './rustcore/genBills';

const sale = (id, over = {}) => ({ id, date: '2026-06-10', totalAmount: 1180, tax: 180, customerInfo: { name: 'Asha' }, ...over });
const SALES = [sale('SAL-1-AAAA'), sale('SAL-1-BBBB'), sale('SAL-1-CCCC'), sale('SAL-1-DDDD')];
const INVOICES = [
  { id: 'INV-SAL-1-AAAA', sale_id: 'SAL-1-AAAA', invoice_number: 'INV-0007', created_at: '2026-06-10' },
  { id: 'INV-SAL-1-BBBB', sale_id: 'SAL-1-BBBB', invoice_number: 'INV-0008', created_at: '2026-06-10' },
  { id: 'INV-MB-12', sale_id: 'SAL-1-BBBB', invoice_number: 'MB/12', created_at: '2026-06-11', igst_amount: 180 },
];
const all = (data) => async () => ({ data, error: null, complete: true });
const reads = (over = {}) => ({
  invoices: all(INVOICES), sales: all([{ id: 'SAL-1-CCCC', bill_no: 'T1-5' }]),
  gstr1: async (from) => ({ bills: from.startsWith('2026-06')
    ? [{ id: 'SAL-1-AAAA', inter: false, cgst: 90, sgst: 90, igst: 0 }, { id: 'SAL-1-BBBB', inter: true, cgst: 0, sgst: 0, igst: 180 }] : [] }),
  ...over,
});
const period = { sales: SALES, from: '2026-04-01', to: '2027-03-31' };

describe('the bills in the Tally file', () => {
  it('carry the number the customer holds, not our internal id', async () => {
    const v = tallyVouchers(period, await readTallyBills(reads(), period.from, period.to));
    expect(v.map((x) => x.number)).toEqual(['INV-0007', 'MB/12', 'T1-5', 'DDDD']);
  });

  it('an out-of-state bill has IGST; one in the state has CGST and SGST; the totals stay', async () => {
    const v = tallyVouchers(period, await readTallyBills(reads(), period.from, period.to));
    const heads = (x) => Object.fromEntries(x.entries.map((e) => [e.ledger, e.amount]));
    expect(heads(v[0])).toEqual({ Asha: -1180, Sales: 1000, CGST: 90, SGST: 90 });
    expect(heads(v[1])).toEqual({ Asha: -1180, Sales: 1000, IGST: 180 });
    expect(v.map(voucherImbalance)).toEqual([0, 0, 0, 0]);
  });

  it('a bill with no saved GST figure takes the one the server reads off its saved lines, or none if a rate is missing', async () => {
    const bare = [sale('SAL-1-AAAA', { tax: null }), sale('SAL-1-CCCC', { tax: undefined }), sale('SAL-1-DDDD', { tax: 0 })];
    const month = [
      { id: 'SAL-1-AAAA', source: 'LINES', inter: false, cgst: 45.01, sgst: 45, igst: 0 },
      { id: 'SAL-1-DDDD', source: 'STORED', inter: false, cgst: 0, sgst: 0, igst: 0 },
    ]; // CCCC: a line without a saved rate, so GSTR-1 leaves the bill out
    const bills = await readTallyBills(reads({ gstr1: async (from) => ({ bills: from.startsWith('2026-06') ? month : [] }) }), period.from, period.to);
    const v = tallyVouchers({ ...period, sales: bare }, bills);
    const heads = (x) => Object.fromEntries(x.entries.map((e) => [e.ledger, e.amount]));
    expect(v.map(heads)).toEqual([
      { Asha: -1180, Sales: 1089.99, CGST: 45.01, SGST: 45 }, { Asha: -1180, Sales: 1180 }, { Asha: -1180, Sales: 1180 },
    ]);
  });

  it('every voucher is the bill\'s total, whatever the bill holds and whether GSTR-1 counts it', () => {
    const r = rng(20261224);
    const p = (n) => Math.round(n * 100) / 100;
    const gst = new Map();
    const sales = Array.from({ length: 5000 }, (_, i) => {
      const goods = int(r, 100, 999999) / 100;
      const noGst = r() < 0.3;
      const tax = noGst ? 0 : p(goods * pick(r, [0, 5, 12, 18, 28]) / 100);
      const fee = pick(r, [0, 0, int(r, 100, 9999) / 100]); // delivery, service charge
      const discount = pick(r, [0, 0, p(goods * r() * 0.5)]);
      const round_off = pick(r, [0, 0, int(r, -50, 50) / 100]);
      const id = `S${i}`;
      if (!noGst && r() < 0.6) {
        const cgst = p(tax / 2);
        gst.set(id, r() < 0.3 ? { cgst: 0, sgst: 0, igst: tax } : { cgst, sgst: p(tax - cgst), igst: 0 });
      }
      return sale(id, {
        totalAmount: p(goods + tax + fee - discount + round_off), round_off, discount,
        subtotal: pick(r, [goods, goods, null, 0]), tax: r() < 0.3 ? null : tax,
      });
    });
    for (const bills of [null, { numbers: new Map(), gst }]) {
      const off = tallyVouchers({ ...period, sales }, bills).map((v, i) => [sales[i], v])
        .filter(([s, v]) => v.entries[0].amount !== -s.totalAmount || voucherImbalance(v) !== 0);
      expect(off.length, JSON.stringify(off[0])).toBe(0);
    }
  });

  it('4,000 bills above and below zero: each voucher is the bill\'s total, on the right side, and the file is written', () => {
    const r = rng(20261229);
    const p = (n) => Math.round(n * 100) / 100;
    const gst = new Map();
    const sales = Array.from({ length: 4000 }, (_, i) => {
      const tax = p(int(r, -5000, 5000) / 100);
      if (r() < 0.6) gst.set(`S${i}`, r() < 0.3 ? { cgst: 0, sgst: 0, igst: tax } : { cgst: p(tax / 2), sgst: p(tax - p(tax / 2)), igst: 0 });
      return sale(`S${i}`, { totalAmount: p(int(r, -99999, 99999) / 100), round_off: pick(r, [0, int(r, -50, 50) / 100]), tax: r() < 0.3 ? null : tax });
    });
    for (const bills of [null, { numbers: new Map(), gst }]) {
      const vouchers = tallyVouchers({ ...period, sales }, bills);
      const off = vouchers.map((v, i) => [sales[i], v]).filter(([s, v]) => v.entries[0].amount !== -s.totalAmount
        || voucherImbalance(v) !== 0
        || v.entries.some((e) => e.amount !== 0 && e.deemedPositive !== (e.amount < 0)));
      expect(off.length, JSON.stringify(off[0])).toBe(0);
      expect(() => buildTallyXml({ vouchers })).not.toThrow();
    }
  });

  it('a bill GSTR-1 leaves out: a fee, a discount and an unsaved GST are in its Sales', () => {
    const none = { numbers: new Map(), gst: new Map() };
    const heads = (over) => Object.fromEntries(tallyVouchers({ ...period, sales: [sale('S', over)] }, none)[0].entries.map((e) => [e.ledger, e.amount]));
    expect(heads({ totalAmount: 1050, subtotal: 1000, tax: 0 })).toEqual({ Asha: -1050, Sales: 1050 }); // delivery 50
    expect(heads({ totalAmount: 900, subtotal: 1000, discount: 100, tax: 0 })).toEqual({ Asha: -900, Sales: 900 });
    expect(heads({ totalAmount: 1180, subtotal: 1000, tax: null })).toEqual({ Asha: -1180, Sales: 1180 });
    expect(heads({ totalAmount: 1.05, subtotal: 1, tax: 0.05 })).toEqual({ Asha: -1.05, Sales: 1, CGST: 0.03, SGST: 0.02 });
  });

  it('an odd paisa of GST is not doubled: the split is the server\'s', async () => {
    const bills = await readTallyBills(reads({ gstr1: async (from) => ({ bills: from.startsWith('2026-06')
      ? [{ id: 'SAL-1-AAAA', source: 'STORED', inter: false, cgst: 0.03, sgst: 0.02, igst: 0 }] : [] }) }), period.from, period.to);
    const [v] = tallyVouchers({ ...period, sales: [sale('SAL-1-AAAA', { totalAmount: 1.05, tax: 0.05 })] }, bills);
    expect(v.entries.map((e) => [e.ledger, e.amount])).toEqual([['Asha', -1.05], ['Sales', 1], ['CGST', 0.03], ['SGST', 0.02]]);
  });

  it('names the bills whose GST was never saved: no figure on the bill, and GSTR-1 leaves it out', async () => {
    const rows = [{ id: 'A', tax: null }, { id: 'B', tax: null }, { id: 'C', tax: 0 }, { id: 'D', tax: 18 }];
    const go = (tax_mode) => readTallyBills(reads({
      sales: all(rows), gstr1: async () => ({ tax_mode, bills: tax_mode === 'NONE' ? [] : [{ id: 'A', cgst: 9, sgst: 9, igst: 0 }] }),
    }), period.from, period.to);
    expect([...(await go('INCLUSIVE')).unsaved]).toEqual(['B']); // A: worked out from its lines. C: saved as none.
    expect([...(await go('NONE')).unsaved]).toEqual([]); // the shop charges no GST: nothing is missing
  });

  it('a read that fails or is cut short stops the file, with the reason', async () => {
    const go = (over) => readTallyBills(reads(over), period.from, period.to);
    await expect(go({ invoices: async () => ({ data: [], error: { message: 'offline' } }) })).rejects.toThrow(/invoice numbers could not be read: offline/);
    await expect(go({ sales: async () => ({ data: [], error: null, complete: false }) })).rejects.toThrow(/shorter period/);
    await expect(go({ gstr1: async () => { throw new Error('timeout'); } })).rejects.toThrow(/GST of these bills could not be read: timeout/);
  });

  /** A server with rows, and a note of every request it got. */
  const server = (tables, asked = []) => ({ asked, from: (table) => {
    const q = { table, filters: [], headers: new Headers() };
    const step = (test) => (...a) => { q.filters.push((r) => test(r, ...a)); return api; };
    const api = {
      select: () => api, order: () => api, is: step((r, c) => r[c] == null),
      eq: step((r, c, v) => r[c] === v), gte: step((r, c, v) => r[c] >= v), lt: step((r, c, v) => r[c] < v), in: step((r, c, v) => v.includes(r[c])),
      setHeader: (k, v) => { q.headers.set(k, v); return api; },
      range: async (a, b) => { asked.push(q); return { data: tables[table].filter((r) => q.filters.every((f) => f(r))).slice(a, b + 1), error: null }; },
    };
    return api;
  }, rpc: async () => ({ data: { bills: [], totals: {} }, error: null }) });

  it('asks for the bills of the period only: 25,000 older ones do not stop a short export', async () => {
    const old = Array.from({ length: 25_000 }, (_, i) => ({ id: `OLD-${i}`, tenant_id: 't', bill_no: `O-${i}`, date: '2025-01-05' }));
    const client = server({
      sales: [...old, ...SALES.map((s) => ({ id: s.id, tenant_id: 't', bill_no: s.id.endsWith('CCCC') ? 'T1-5' : null, date: `${s.date}T18:40:00+05:30` })), { id: 'SAL-9', tenant_id: 't', bill_no: 'N-1', date: '2026-06-11' }],
      invoices: [...old.map((o) => ({ id: `INV-${o.id}`, tenant_id: 't', sale_id: o.id, invoice_number: 'x' })), ...INVOICES.map((i) => ({ ...i, tenant_id: 't' }))],
    });
    const { numbers } = await readTallyBills(tallyReads(client, 't'), '2026-06-10', '2026-06-10');
    expect([...numbers].sort()).toEqual([['SAL-1-AAAA', 'INV-0007'], ['SAL-1-BBBB', 'MB/12'], ['SAL-1-CCCC', 'T1-5']]);
    expect(client.asked.map((q) => q.table)).toEqual(['sales', 'invoices']);
  });

  it('many bills are asked for in parts, and one failed part stops the file', async () => {
    const many = Array.from({ length: 1200 }, (_, i) => ({ id: `SAL-${i}`, tenant_id: 't', bill_no: null, date: '2026-06-10' }));
    const client = server({ sales: many, invoices: many.map((s) => ({ id: `I-${s.id}`, tenant_id: 't', sale_id: s.id, invoice_number: `N-${s.id}` })) });
    const reader = tallyReads(client, 't');
    expect((await readTallyBills(reader, '2026-06-10', '2026-06-10')).numbers.size).toBe(1200);
    const from = client.from; let n = 0;
    client.from = (t) => { const q = from(t); if (t === 'invoices' && (n += 1) === 3) q.range = async () => ({ data: null, error: { message: 'Failed to fetch' } }); return q; };
    await expect(readTallyBills(reader, '2026-06-10', '2026-06-10')).rejects.toThrow(/invoice numbers could not be read: Failed to fetch/);
  });

  it('is never answered from the browser\'s saved copy; other reads still are when the server is slow', async () => {
    const client = server({ sales: SALES.map((s) => ({ ...s, tenant_id: 't' })), invoices: [] });
    await readTallyBills(tallyReads(client, 't'), period.from, period.to);
    expect(client.asked.length).toBeGreaterThan(1);
    // As the service worker has it: the function's text, nothing around it.
    const saved = new Function(`return (${supabaseReads.urlPattern})`)();
    const url = new URL('https://x.supabase.co/rest/v1/sales?select=id');
    for (const q of client.asked) expect(saved({ url, request: { headers: q.headers } })).toBe(false);
    expect(saved({ url, request: { headers: new Headers({ 'X-Client-Info': 'supabase-js-web/2' }) } })).toBe(true);
    expect(saved({ url: new URL('https://x.supabase.co/auth/v1/token'), request: { headers: new Headers() } })).toBe(false);
  });

  it('the newest of two GST invoices names the bill; an empty number does not', () => {
    const inv = (id, invoice_number, created_at) => ({ id, sale_id: 's', invoice_number, created_at });
    expect(billNumbers([inv('a', 'A', '2026-01-01'), inv('b', 'B', '2026-01-02'), inv('c', ' ', '2026-01-03')]).get('s')).toBe('B');
  });

  it('GST is read a month at a time, with no gap', () => {
    expect(monthsOf('2026-04-01', '2026-06-15')).toEqual([['2026-03-31', '2026-03-31'], ['2026-04-01', '2026-04-30'], ['2026-05-01', '2026-05-31'], ['2026-06-01', '2026-06-16']]);
    expect(monthsOf('2026-12-10', '2026-12-10')).toEqual([['2026-12-09', '2026-12-11']]);
  });
});
