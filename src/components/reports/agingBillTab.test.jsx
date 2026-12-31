/** The bill tab of both ageing reports, with its Total row. Names and figures made up. */
import React, { act } from 'react';
import { describe, it, expect, vi, afterEach } from 'vitest';
import { MemoryRouter } from 'react-router-dom';
import { installMiniDom } from '../../test/miniDom';

const owedBill = vi.hoisted(() => ({ sale_id: 'S-1', client_id: 'c1', client_name: 'Customer One', sale_date: '2026-01-05', total: 300, paid: 50, unpaid: 250, invoice_id: null }));
const tables = vi.hoisted(() => ({
  purchases: [{ id: 'pb-000001', supplier_id: 's1', payment_type: 'CREDIT', date: '2026-01-05', total_amount: 900, paid_amount: 100 }],
  suppliers: [{ id: 's1', name: 'Supplier One', balance: 800 }],
  clients: [{ id: 'c1', name: 'Customer One', outstanding_balance: 250 }],
}));
vi.mock('./useReportData', () => ({ default: ({ table }) => ({ data: tables[table] || [], loading: false, error: null, refetch() {} }) }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: {}, currentTenant: { name: 'Shop' }, hasPermission: () => true }) }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ hasPermission: () => true }) }));
vi.mock('../../lib/rustcore/ageingShadow', () => ({ shadowSupplierAgeing() {}, shadowAgeing() {} }));
vi.mock('../../lib/supabase', () => ({ supabase: { rpc: () => {
  const answer = { data: [owedBill], error: null, count: 1 };
  const q = { order: () => q, range: async () => answer, then: (ok, no) => Promise.resolve(answer).then(ok, no) };
  return q;
} } }));

let done;
afterEach(async () => { await done?.(); done = null; });

const all = (n, out = []) => { for (const c of n.childNodes || []) { if (c.nodeType === 1) { out.push(c); all(c, out); } } return out; };
const props = (n) => n[Object.keys(n).find((k) => k.startsWith('__reactProps'))];
const tag = (n) => n.nodeName.toLowerCase();

/** Opens the report, then the named tab; gives back the Total row's cells and the page's words. */
async function totalRow(path, tab) {
  const { container, cleanup } = installMiniDom();
  globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  const { createRoot } = await import('react-dom/client');
  const { default: Report } = await path();
  const root = createRoot(container);
  done = async () => { await act(async () => root.unmount()); cleanup(); };
  await act(async () => root.render(<MemoryRouter><Report /></MemoryRouter>));
  for (let i = 0; i < 10; i += 1) await act(async () => { await new Promise((r) => setTimeout(r, 5)); });
  const button = all(container).find((n) => tag(n) === 'button' && n.textContent.includes(tab));
  await act(async () => props(button).onClick({ stopPropagation() {}, preventDefault() {} }));
  const foot = all(container).find((n) => tag(n) === 'tfoot');
  return { cells: all(foot).filter((n) => tag(n) === 'td').map((n) => n.textContent), text: container.textContent };
}

describe('the bill tab of an ageing report', () => {
  it('Supplier Aging, Bill Detail: opens, and the Total row holds only the total', async () => {
    const { cells, text } = await totalRow(() => import('./APAgingReport.jsx'), 'Bill Detail');
    expect(text).toContain('PB-00000');
    expect(cells.filter(Boolean)).toEqual(['Total', '—', '—', '₹800.00']);
  });

  it('Customer Aging, By bill: opens with its Total row', async () => {
    const { cells } = await totalRow(() => import('./ARAgingReport.jsx'), 'By bill');
    expect(cells.filter(Boolean)).toEqual(['Total', '₹250.00', '—', '₹300.00', '₹50.00']);
  });
});
