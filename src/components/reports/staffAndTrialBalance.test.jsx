/** The Staff report reads pay runs as they are saved; the trial balance claims nothing it did not read. */
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import React, { act } from 'react';
import { installMiniDom } from '../../test/miniDom';
import { fakePostgrest } from '../../lib/fakePostgrest.testutil.js';

const server = vi.hoisted(() => ({ client: null }));
vi.mock('../../lib/supabase', () => ({ supabase: { from: (...a) => server.client.from(...a), rpc: (...a) => server.client.rpc(...a) } }));
vi.mock('../../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../../context/TenantContext', () => ({
  useTenant: () => ({ currentTenantId: 't1', businessProfile: {}, currentTenant: { name: 'Shop' }, hasPermission: () => true }),
}));

vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ hasPermission: () => true }) }));

const { createClient } = await import('@supabase/supabase-js');
const { createRoot } = await import('react-dom/client');
const { MemoryRouter } = await import('react-router-dom');
const { default: HRReport } = await import('./HRReport');
const { default: TrialBalanceReport } = await import('./TrialBalanceReport');

// The pay runs as process_payroll_run saves them: no amount, no employeeId.
const run = (id, processed_at, items, over = {}) => ({
  id, tenant_id: 't1', period: '2026-12', items, processed_at, deleted_at: null,
  total_net: items.reduce((t, i) => t + i.netPay, 0), amount: 0, ...over,
});
const line = (employeeId, employeeName, netPay) => ({ employeeId, employeeName, netPay });

let pg; let dom; let root;
beforeEach(() => {
  dom = installMiniDom();
  vi.useFakeTimers({ toFake: ['Date'] });
  vi.setSystemTime(new Date('2026-12-24T12:00:00+05:30'));
});
afterEach(async () => {
  if (root) await act(async () => { root.unmount(); });
  root = null; vi.useRealTimers(); vi.restoreAllMocks();
});

const serve = (tables, opts) => {
  pg = fakePostgrest(tables, opts);
  server.client = createClient('https://fake.supabase.co', 'anon', { global: { fetch: pg.fetch } });
};
const text = () => dom.container.textContent;
const settle = async () => { for (let i = 0; i < 40; i += 1) await act(async () => { await new Promise((r) => setTimeout(r, 5)); }); };
const show = async (el) => { root = createRoot(dom.container); await act(async () => { root.render(<MemoryRouter>{el}</MemoryRouter>); }); await settle(); };
const walk = (el, pred, out = []) => { if (pred(el)) out.push(el); for (const c of el.childNodes || []) walk(c, pred, out); return out; };
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const openAudit = async () => {
  const [tab] = walk(dom.container, (el) => el.nodeName === 'BUTTON' && el.textContent.includes('Disbursement Audit'));
  await act(async () => { props(tab).onClick(); });
  await settle();
};

describe('Staff report, Disbursement Audit', () => {
  const employees = [{ id: 'e1', tenant_id: 't1', name: 'Meera', salary: 100, deleted_at: null }];

  it('shows what each run paid, and to whom', async () => {
    serve({ employees, payroll: [run('r1', '2026-12-10T05:00:00.000Z', [line('e1', 'Meera', 1200), line('e2', 'Ravi', 800)])] });
    await show(<HRReport />);
    await openAudit();
    expect(text()).toContain('2,000');
    expect(text()).toContain('Meera');
    expect(text()).toContain('Ravi');
    expect(text()).toContain('2 records');
  });

  it('still reads a row of the old shape', async () => {
    serve({ employees, payroll: [{ id: 'o1', tenant_id: 't1', employeeId: 'e9', month: 'November', amount: 450, processed_at: '2026-11-30T05:00:00.000Z', deleted_at: null }] });
    await show(<HRReport />);
    await openAudit();
    expect(text()).toContain('450');
    expect(text()).toContain('e9');
    expect(text()).toContain('November');
  });

  it('counts a run processed on the last day, by the shop day', async () => {
    serve({ employees, payroll: [
      run('today', '2026-12-24T05:00:00.000Z', [line('e1', 'Meera', 700)]),
      // 01:00 on 25 December in India: not in a period ending on the 24th.
      run('tomorrow', '2026-12-24T19:30:00.000Z', [line('e2', 'Ravi', 9000)]),
    ] });
    await show(<HRReport />);
    await openAudit();
    expect(text()).toContain('Meera');
    expect(text()).not.toContain('Ravi');
    expect(text()).toContain('1 records');
  });
});

describe('Trial balance banner', () => {
  it('is not shown when the balances could not be read', async () => {
    serve({});
    server.client = { rpc: async () => ({ data: null, error: { message: 'down' }, status: 500 }) };
    await show(<TrialBalanceReport />);
    expect(text()).toContain('could not load');
    expect(text()).not.toContain('Double-Entry Integrity');
  });

  it('is not shown over no accounts', async () => {
    serve({}, { rpc: { get_gl_balances: () => [] } });
    await show(<TrialBalanceReport />);
    expect(text()).not.toContain('Double-Entry Integrity');
  });

  it('is shown over figures that were read', async () => {
    serve({}, { rpc: { get_gl_balances: () => [
      { code: '1000', name: 'Cash', type: 'ASSET', normal_balance: 'DEBIT', balance: 5 },
      { code: '4000', name: 'Sales', type: 'REVENUE', normal_balance: 'CREDIT', balance: 5 },
    ] } });
    await show(<TrialBalanceReport />);
    expect(text()).toContain('Double-Entry Integrity: VERIFIED');
  });
});
