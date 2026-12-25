import { describe, it, expect, vi, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom';
import React, { act } from 'react';

/** Client Statement: every column has room on a small screen and on an A4 page. */
const NONE = [];
const ROWS = {
  clients: [{ id: 'C1', name: 'Test client', phone: '', outstanding_balance: 100 }],
  sales: [{ id: 'S1', date: '2026-12-01', totalAmount: 100, paidAmount: 40, paymentMethod: 'CASH', shopId: 'C1', status: 'COMPLETED', paymentStatus: 'PARTIAL' }],
  invoices: [{ id: 'INV-S1', invoice_number: 'INV/2026-27/0001', client_id: 'C1', grand_total: 100, paid_amount: 40, payment_status: 'PARTIAL', status: 'DRAFT', invoice_date: new Date().toLocaleDateString('en-CA'), sale_id: 'S1' }],
};
vi.mock('./useReportData', () => ({ default: ({ table }) => ({ data: ROWS[table] || NONE, loading: false, error: null, refetch: () => {} }) }));
vi.mock('../../lib/supabase', () => ({ supabase: {} }));
vi.mock('../../lib/saleReceipts', () => ({ readSaleReceipts: async () => [] }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 'T1', businessProfile: { businessName: 'Example Traders', gst_no: '29ABCDE1234F1Z5' } }) }));
const sheet = vi.hoisted(() => ({ props: null }));
vi.mock('../clients/StatementViewer', () => ({ default: (p) => { sheet.props = p; return null; } }));
vi.mock('../../lib/rustcore/statementShadow', () => ({ shadowCustomerStatement: () => {} }));

const cls = (n) => String(n.getAttribute?.('class') || n.className || '');
const all = (n, out = []) => { for (const c of n.childNodes || []) { if (c.nodeType === 1) { out.push(c); all(c, out); } } return out; };
const props = (n) => n[Object.keys(n).find((k) => k.startsWith('__reactProps'))];
const isRow = (n) => cls(n).includes('grid-cols-[') && n.childNodes.length === 6;

let done;
afterEach(async () => { await done?.(); done = null; });
async function open() {
  const { container, cleanup } = installMiniDom();
  globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  const { createRoot } = await import('react-dom/client');
  const { default: Report } = await import('./ClientStatementReport');
  const root = createRoot(container);
  await act(async () => root.render(<Report />));
  const pick = all(container).find((n) => n.nodeName.toLowerCase() === 'button' && n.textContent.includes('Test client'));
  await act(async () => props(pick).onClick());
  done = async () => { await act(async () => root.unmount()); cleanup(); };
  return all(container);
}
/** The widths of the columns that do not stretch, added up. */
const fixed = (c, re) => (re.exec(c)?.[1] || '9999px').split('_').filter((w) => w.endsWith('px')).reduce((t, w) => t + parseInt(w, 10), 0);

describe('Client Statement columns', () => {
  it('the header and the rows share their columns, on screen and on paper', async () => {
    const rows = (await open()).filter(isRow);
    expect(rows.length).toBe(3); // header, invoice, payment
    expect(new Set(rows.map((n) => cls(n).match(/(print:)?grid-cols-\[[^\]]+\]/g).join(' '))).size).toBe(1);
  });

  it('the reference has room for "Paid · INV/2026-27/0001" (146 px) on a small screen and on A4', async () => {
    const nodes = await open();
    const c = cls(nodes.find(isRow));
    const least = Number(/min-w-\[(\d+)px\]/.exec(nodes.map(cls).join(' '))[1]);
    expect(least - fixed(c, /(?:^| )grid-cols-\[([^\]]+)\]/) - 5 * 16 - 2 * 16).toBeGreaterThanOrEqual(146);
    // A4 upright less the 10 mm margins of index.css: 190 mm = 718 px, 2 px of border.
    expect(716 - fixed(c, /print:grid-cols-\[([^\]]+)\]/) - 5 * 8 - 2 * 8).toBeGreaterThanOrEqual(146);
  });

  it('the client picker stays off the paper; the final row keeps its line', async () => {
    const nodes = await open();
    expect(nodes.some((n) => cls(n).includes('no-print') && n.textContent.includes('Select Client'))).toBe(true);
    const last = cls(nodes.filter(isRow).at(-1));
    expect(last).toContain('border-b');
    expect(last).not.toContain('last:border-0');
  });

  it('on paper: the shop on top, the headings on every page, the closing balance never alone', async () => {
    const nodes = await open();
    const head = nodes.find((n) => cls(n).includes('hidden print:block'));
    expect(head.textContent).toBe('Example TradersGSTIN 29ABCDE1234F1Z5 · Statement of account');
    // Chrome repeats a heading group only when it may not break inside.
    const group = nodes.find((n) => cls(n).includes('print:table-header-group'));
    expect(cls(group)).toContain('print:break-inside-avoid');
    expect(cls(group.parentNode)).toContain('print:table ');
    expect(group.textContent).toBe('DateTypeReferenceDebitCreditBalance');
    // On paper it hangs on the last row, in one block that may not break; on the screen it stays below the table.
    const closing = nodes.find((n) => n.textContent.startsWith('Closing Balance') && n.childNodes.length === 2);
    expect(cls(closing)).toContain('print:hidden');
    const paper = nodes.find((n) => cls(n).includes('hidden print:flex'));
    expect(paper.childNodes.map((n) => n.getAttribute('data-t'))).toEqual(closing.childNodes.map((n) => n.textContent));
    expect(cls(paper.parentNode)).toContain('print:break-inside-avoid');
    expect(paper.parentNode.childNodes.length).toBe(2);
  });

  it('"Print statement" stands before the export and opens the sheet with the report\'s own days and rows', async () => {
    const nodes = await open();
    const words = nodes.filter((n) => n.nodeName.toLowerCase() === 'button').map((n) => n.textContent);
    expect(words.indexOf('Export CSV') - words.indexOf('Print statement')).toBe(1);
    expect(sheet.props.open).toBe(false);
    await act(async () => props(nodes.find((n) => n.nodeName.toLowerCase() === 'button' && n.textContent === 'Print statement')).onClick());
    const today = sheet.props.today;
    expect(sheet.props).toMatchObject({ open: true, client: { id: 'C1' }, period: { start: today, end: today } });
    expect(sheet.props.rows.length).toBeGreaterThan(0);
    await act(async () => sheet.props.onClose());
    expect(sheet.props.open).toBe(false);
  });
});
