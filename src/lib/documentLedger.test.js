import { fileURLToPath } from 'node:url';
import { readFileSync, readdirSync, statSync, existsSync } from 'fs';
import { join, relative, sep } from 'path';
import { describe, it, expect } from 'vitest';
import {
  creditInvoiceTakesMoney, paymentInSavedText,
  clientSettlementBlocker, CLIENT_SETTLEMENT_NO_CLIENT_MSG, CLIENT_SETTLEMENT_MISMATCH_MSG,
  openBillsOf, voidedMeanwhile,
} from './documentLedger';

/**
 * The document builder and the invoice screens must not post a sale or a
 * payment in to the ledger from the browser. post_sale_to_ledger already
 * posts both; a second, browser-written row put the same money in Cash & Bank
 * twice. See lib/documentLedger.js for who posts what.
 */
const SRC = fileURLToPath(new URL('..', import.meta.url));

const DIRS = ['pages/documents', 'pages/invoices', 'components/documents', 'components/invoices'];
const ROOT_FILES = ['pages/Invoices.jsx'];

const sourceFiles = (dir) =>
  readdirSync(dir).flatMap((name) => {
    const p = join(dir, name);
    if (statSync(p).isDirectory()) return sourceFiles(p);
    return /\.(jsx?|mjs)$/.test(p) && !/\.test\.jsx?$/.test(p) ? [p] : [];
  });

const files = [
  ...DIRS.map((d) => join(SRC, d)).filter(existsSync).flatMap(sourceFiles),
  ...ROOT_FILES.map((f) => join(SRC, f)).filter(existsSync),
];
const rel = (f) => relative(SRC, f).split(sep).join('/');

describe('no browser ledger write for a sale or a payment in', () => {
  it('scans the document and invoice screens', () => {
    expect(files.map(rel)).toContain('pages/documents/CreateDocument.jsx');
  });

  it('no file calls addTxn or uses useAccounts to write', () => {
    const offenders = [];
    for (const f of files) {
      const text = readFileSync(f, 'utf8');
      for (const m of text.matchAll(/\baddTxn\s*\(/g)) offenders.push(`${rel(f)} @${m.index}`);
    }
    expect(offenders).toEqual([]);
  });

  it('no file inserts into account_transactions', () => {
    const offenders = [];
    for (const f of files) {
      const text = readFileSync(f, 'utf8');
      if (/(restInsert|restUpsert)\(\s*['"]account_transactions['"]/.test(text)) offenders.push(rel(f));
      if (/from\(\s*['"]account_transactions['"]\s*\)[\s\S]{0,80}?\.(insert|upsert)\(/.test(text)) offenders.push(rel(f));
      if (/(queueMutations?|queueFirst|queueAfterTransportFailure)\(\s*\[?\s*\{\s*table:\s*['"]account_transactions['"]/.test(text)) offenders.push(rel(f));
    }
    expect(offenders).toEqual([]);
  });

  it('the builder keeps no browser ledger helper', () => {
    const DOC = readFileSync(join(SRC, 'pages', 'documents', 'CreateDocument.jsx'), 'utf8');
    expect(DOC).not.toMatch(/postIncome|postCreditSaleCollection|addTxn/);
    expect(DOC).not.toMatch(/useAccounts/);
  });

  it('a payment in reuses Collect Payment\'s server call', () => {
    const DOC = readFileSync(join(SRC, 'pages', 'documents', 'CreateDocument.jsx'), 'utf8');
    // The same hook call Collect Payment makes, naming the oldest open bill.
    expect(DOC).toMatch(/const \{ recordClientPayment \} = usePeople\(currentTenantId\)/);
    expect(DOC).not.toMatch(/settleSale/);
    expect(DOC).toMatch(/recordClientPayment\(party\.id, Number\(payAmount\), date \|\| todayISO\(\), notes, \[open\[0\]\.id\], payMethod\)/);
    // No second copy of the RPC call in the builder.
    expect(DOC).not.toMatch(/settle_client_payment['"]/);
    expect(DOC).not.toMatch(/restRpc|supabase\.rpc/);
    // A failure goes to fail(), which classifies transport vs refusal.
    expect(DOC).toMatch(/r\.success === false\) return fail\(r\?\.error/);
    // The id check runs before the call, and refuses with fail().
    expect(DOC).toMatch(/const blocked = clientSettlementBlocker\(party, open\[0\]\);\s*if \(blocked\) return fail\(blocked\);[\s\S]{0,140}?const r = await recordClientPayment\(/);
  });
});

describe('documentLedger rules', () => {
  it('a saved payment in says where the money went', () => {
    const say = (amount, answer) => paymentInSavedText(amount, 'S1', answer, (n) => `Rs ${n}`);
    expect(say(300, { on_bills: [{ sale_id: 'S1', amount: 300 }], unallocated: 0 })).toBe('Payment of Rs 300 recorded');
    expect(say(300, undefined)).toBe('Payment of Rs 300 recorded');
    expect(say(500, { on_bills: [{ sale_id: 'S1', amount: 300 }], unallocated: 200 }))
      .toBe('Payment of Rs 500 recorded: Rs 300 on the oldest open bill, Rs 200 kept as an advance');
    // The bill was paid meanwhile: nothing went on it, and it does not say so.
    expect(say(500, { on_bills: [{ sale_id: 'S2', amount: 100 }, { sale_id: 'S3', amount: 400 }], unallocated: 0 }))
      .toBe('Payment of Rs 500 recorded: Rs 500 on 2 other bills');
    expect(say(500, { on_bills: [], unallocated: 500 })).toBe('Payment of Rs 500 recorded: Rs 500 kept as an advance');
  });

  it('a Credit invoice cannot claim money received now', () => {
    expect(creditInvoiceTakesMoney({ payMethod: 'CREDIT', paidNow: 100 })).toBe(true);
    expect(creditInvoiceTakesMoney({ payMethod: 'CREDIT', paidNow: 0 })).toBe(false);
    expect(creditInvoiceTakesMoney({ payMethod: 'CASH', paidNow: 100 })).toBe(false);
  });
});

describe('clientSettlementBlocker', () => {
  const sale = { id: 'S1', shopId: 'C-1', paymentMethod: 'CREDIT' };
  it('lets a saved client through when the sale is filed under that id', () => {
    expect(clientSettlementBlocker({ id: 'C-1', name: 'A' }, sale)).toBeNull();
    expect(clientSettlementBlocker({ id: 'C-1' }, { shop_id: 'C-1' })).toBeNull();
  });
  it('refuses a party with no id, a blank id, or a typed-in party', () => {
    expect(clientSettlementBlocker({ name: 'A' }, sale)).toBe(CLIENT_SETTLEMENT_NO_CLIENT_MSG);
    expect(clientSettlementBlocker({ id: '  ', name: 'A' }, sale)).toBe(CLIENT_SETTLEMENT_NO_CLIENT_MSG);
    expect(clientSettlementBlocker({ id: 'C-1', manual: true }, sale)).toBe(CLIENT_SETTLEMENT_NO_CLIENT_MSG);
    expect(clientSettlementBlocker(null, sale)).toBe(CLIENT_SETTLEMENT_NO_CLIENT_MSG);
  });
  it('refuses a sale with no shopId (old van or walk-in) or another client', () => {
    expect(clientSettlementBlocker({ id: 'C-1' }, { clientId: 'C-1' })).toBe(CLIENT_SETTLEMENT_MISMATCH_MSG);
    expect(clientSettlementBlocker({ id: 'C-1' }, { shopId: null })).toBe(CLIENT_SETTLEMENT_MISMATCH_MSG);
    expect(clientSettlementBlocker({ id: 'C-1' }, { shopId: 'C-2' })).toBe(CLIENT_SETTLEMENT_MISMATCH_MSG);
  });
  it('compares ids as text', () => {
    expect(clientSettlementBlocker({ id: 7 }, { shopId: '7' })).toBeNull();
  });
});

describe('which bill a payment in goes on', () => {
  const bill = (id, date, over = {}) => ({ id, shopId: 'C1', date, totalAmount: 100, paidAmount: 0, paymentMethod: 'CASH', paymentStatus: 'UNPAID', ...over });
  const live = [bill('B2', '2026-11-05'), bill('B1', '2026-11-03')];

  it('the oldest with something due', () => {
    expect(openBillsOf([bill('B0', '2026-11-01', { paidAmount: 99.8 }), ...live], 'C1')[0].id).toBe('B1');
    expect(openBillsOf([bill('X', '2026-11-01', { shopId: 'C2' })], 'C1')).toEqual([]);
  });

  it.each([
    ['voided', { voided_at: '2026-11-02', paymentStatus: 'VOIDED', status: 'VOIDED' }],
    ['voided, by its date alone', { voided_at: '2026-11-02' }],
    ['deleted', { deleted_at: '2026-11-02' }],
    ['with a failed payment', { paymentStatus: 'FAILED' }],
  ])('never one that is %s, though it is the oldest', (_, over) => {
    expect(openBillsOf([bill('DEAD', '2026-11-01', over), ...live], 'C1')[0].id).toBe('B1');
    expect(openBillsOf([bill('DEAD', '2026-11-01', over)], 'C1')).toEqual([]);
  });

  it('a bill open on screen that was voided since is caught; one no longer loaded is left to the server', () => {
    const open = bill('B1', '2026-11-03');
    expect(voidedMeanwhile(live, open)).toBe(false);
    expect(voidedMeanwhile([], open)).toBe(false);
    expect(voidedMeanwhile([{ ...open, voided_at: 'x' }], open)).toBe(true);
    expect(voidedMeanwhile([{ ...open, deleted_at: 'x' }], open)).toBe(true);
  });

  it('both screens ask', () => {
    const src = (p) => readFileSync(fileURLToPath(new URL(p, import.meta.url)), 'utf8');
    expect(src('../pages/documents/CreateDocument.jsx')).toContain('const open = openBillsOf(sales, party.id);');
    expect(src('../pages/sales/components/InvoiceList.jsx')).toContain('if (voidedMeanwhile(sales, detailSale)) return');
  });
});
