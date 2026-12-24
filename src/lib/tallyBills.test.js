import { describe, it, expect } from 'vitest';
import { billNumbers, monthsOf, readTallyBills } from './tallyBills';
import { tallyVouchers } from '../components/documents/TallyExportPanel';
import { voucherImbalance } from './tallyExport';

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

  it('an odd paisa of GST is not doubled: the split is the server\'s', async () => {
    const bills = await readTallyBills(reads({ gstr1: async (from) => ({ bills: from.startsWith('2026-06')
      ? [{ id: 'SAL-1-AAAA', source: 'STORED', inter: false, cgst: 0.03, sgst: 0.02, igst: 0 }] : [] }) }), period.from, period.to);
    const [v] = tallyVouchers({ ...period, sales: [sale('SAL-1-AAAA', { totalAmount: 1.05, tax: 0.05 })] }, bills);
    expect(v.entries.map((e) => [e.ledger, e.amount])).toEqual([['Asha', -1.05], ['Sales', 1], ['CGST', 0.03], ['SGST', 0.02]]);
  });

  it('a read that fails or is cut short stops the file, with the reason', async () => {
    const go = (over) => readTallyBills(reads(over), period.from, period.to);
    await expect(go({ invoices: async () => ({ data: [], error: { message: 'offline' } }) })).rejects.toThrow(/invoice numbers could not be read: offline/);
    await expect(go({ sales: async () => ({ data: [], error: null, complete: false }) })).rejects.toThrow(/shorter period/);
    await expect(go({ gstr1: async () => { throw new Error('timeout'); } })).rejects.toThrow(/GST of these bills could not be read: timeout/);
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
