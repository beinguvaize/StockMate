/**
 * Ids are random, so a list paged by id alone comes back jumbled. Pages are
 * ordered by the list's own column first, and a page boundary inside one date
 * neither skips nor doubles a row.
 */
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import React, { act } from 'react';
import { installMiniDom } from '../../test/miniDom';
import { fakePostgrest } from '../../lib/fakePostgrest.testutil.js';

const server = vi.hoisted(() => ({ client: null }));
vi.mock('../../lib/supabase', () => ({ supabase: { from: (...a) => server.client.from(...a) } }));
vi.mock('../../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../../hooks/usePageRead', () => ({ usePageRead: () => {} }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1' }) }));

const { createClient } = await import('@supabase/supabase-js');
const { createRoot } = await import('react-dom/client');
const { default: useReportData } = await import('./useReportData');

const N = 2300;
const pad = (n) => String(n).padStart(5, '0');
// Entry order is n; the ids are scattered. Rows 850 to 1149 share one date,
// across the first page boundary.
const at = (n) => new Date(Date.UTC(2026, 0, 1) + (n < 850 ? n : n < 1150 ? 850 : n - 299) * 3600e3 * 2).toISOString().slice(0, 10);
const rows = Array.from({ length: N }, (_, n) => ({
  id: pad((n * 7919) % N), n, tenant_id: 't1', date: at(n), processed_at: at(n), received_date: at(n),
  created_at: new Date(Date.UTC(2026, 0, 1) + n * 1000).toISOString(), name: `Item ${pad(n)}`, deleted_at: null,
  period: at(n).slice(0, 4), category: `Item ${pad(n)}`,
}));

let dom; let root; let pg;
beforeEach(() => { dom = installMiniDom(); });
afterEach(async () => { await act(async () => { root.unmount(); }); dom.cleanup(); });

const read = async (table) => {
  pg = fakePostgrest({ [table]: rows });
  pg.opts.maxRows = 1000;
  server.client = createClient('https://fake.supabase.co', 'anon', { global: { fetch: pg.fetch } });
  let out;
  const Probe = () => { out = useReportData({ table }); return null; };
  root = createRoot(dom.container);
  await act(async () => { root.render(<Probe />); });
  for (let i = 0; i < 20; i += 1) await act(async () => { await new Promise((r) => setTimeout(r, 10)); });
  return out.data;
};

describe('paged report rows keep their order', () => {
  it.each(['sales', 'expenses', 'purchases', 'client_payments', 'account_transactions', 'sales_returns', 'payroll', 'products', 'clients', 'suppliers', 'invoices', 'sale_batch_consumption', 'budgets'])(
    '%s: every row once, in the order entered', async (table) => {
      const got = await read(table);
      expect(got.map((r) => r.n)).toEqual(rows.map((r) => r.n));
    });

  it('a date column first, id last', async () => {
    await read('expenses');
    expect(pg.requests[0].params.order).toBe('date.asc,created_at.asc,id.asc');
  });
});
