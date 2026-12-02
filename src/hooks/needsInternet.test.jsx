import React from 'react';
import { describe, it, expect, vi, beforeAll, afterAll, beforeEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * The "needs internet" hooks, mounted for real (miniDom):
 *   - a ledger that cannot be read never takes the accounts list with it: the
 *     till builds its payment buttons from that list;
 *   - when the internet comes back the figure is read again by itself (no
 *     button), fills in with a brief highlight, and the top bar says what was
 *     updated (board E);
 *   - the movement log and pay runs are read apart, so a miss there leaves
 *     routes and the staff list alone.
 */

const net = { online: false };
vi.mock('../context/OfflineContext', () => ({ useOffline: () => ({ online: net.online }) }));
vi.mock('../lib/supabase', () => ({
  supabase: { from: () => ({}), channel: () => ({ on() { return this; }, subscribe() { return this; } }), removeChannel() {} },
  restInsert: vi.fn(), restUpdate: vi.fn(), restRpc: vi.fn(),
}));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' } }) }));
vi.mock('./useRefetchOnFocus', () => ({ default: () => {} }));

const T = 't1';
const server = { reads: [], fail: {} };
vi.mock('../lib/offline/hookAdapter', async () => {
  const { offlineError } = await import('../lib/needsInternet');
  return {
    isElectron: () => true,
    queueFirst: vi.fn(), upsertCachedRow: vi.fn(),
    // The local copy: always answers, as it does offline on desktop.
    fetchWithCache: vi.fn(async (table) => ({
      data: table === 'accounts' ? [{ id: 'C', tenant_id: T, type: 'CASH', name: 'Cash', opening_balance: 100 }]
        : table === 'employees' ? [{ id: 'e1', tenant_id: T, name: 'Staff A' }]
        : table === 'routes' ? [{ id: 'r1', tenant_id: T, status: 'COMPLETED' }]
        : [],
      fromCache: true, error: null,
    })),
    // The server: answers only with the internet.
    readFromServer: vi.fn(async (table) => {
      server.reads.push(table);
      if (!net.online) throw offlineError();
      if (server.fail[table]) throw server.fail[table];
      if (table === 'account_transactions') return [{ id: 'A1', tenant_id: T, account_id: 'C', direction: 'IN', amount: 400 }];
      if (table === 'movement_log') return [{ id: 'M1', tenant_id: T, type: 'OUT', quantity: 3, date: '2026-12-01' }];
      if (table === 'payroll') return [{ id: 'P1', tenant_id: T, created_at: '2026-11-30', total_net: 15000 }];
      return [];
    }),
  };
});

let dom; let root; let act;
let useAccounts; let useOperations; let usePayroll; let useRefill; let readState; let currentNote; let buildPaymentMethods;

beforeAll(async () => {
  dom = installMiniDom();
  globalThis.React = React;
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  ({ useAccounts, buildPaymentMethods } = await import('./useAccounts'));
  ({ useOperations } = await import('./useOperations'));
  ({ usePayroll } = await import('./usePayroll'));
  ({ useRefill } = await import('./useNeedsInternet'));
  ({ readState } = await import('../lib/needsInternet'));
  ({ currentNote } = await import('../lib/refillNote'));
  root = createRoot(dom.container);
});
afterAll(() => { try { act(() => root.unmount()); } catch (_) { /* gone */ } dom.cleanup(); });
beforeEach(async () => {
  server.reads.length = 0;
  server.fail = {};
  net.online = false;
  await act(async () => { root.render(null); });
});

const flush = () => act(async () => { await new Promise((r) => setTimeout(r, 10)); });

function Probe({ out }) {
  const a = useAccounts(T);
  const ledger = readState({ error: a.ledgerError, loading: a.ledgerLoading, online: net.online });
  const flash = useRefill(ledger, 'cash balance updated');
  Object.assign(out, { a, ledger, flash });
  return null;
}

describe('the ledger needs the internet, the accounts list does not', () => {
  it('offline: the ledger says offline, the till still has its payment accounts', async () => {
    const out = {};
    await act(async () => { root.render(<Probe out={out} />); });
    await flush();
    expect(out.ledger).toBe('offline');
    expect(out.a.ledgerError.offline).toBe(true);
    expect(out.a.accounts.map((x) => x.id)).toEqual(['C']);
    expect(buildPaymentMethods(out.a.accounts).map((m) => m.key)).toEqual(['C']);
    expect(out.a.loading).toBe(false);
  });

  it('internet back: re-read by itself, figure fills with a brief highlight and a top-bar note', async () => {
    const out = {};
    await act(async () => { root.render(<Probe out={out} />); });
    await flush();
    expect(out.ledger).toBe('offline');
    const before = server.reads.filter((t) => t === 'account_transactions').length;

    net.online = true;                                   // OfflineContext's probe says so
    await act(async () => { root.render(<Probe out={out} tick={1} />); });
    await flush();
    expect(server.reads.filter((t) => t === 'account_transactions').length).toBe(before + 1);
    expect(out.ledger).toBe('ok');
    expect(out.a.balances.C).toBe(500);                  // opening 100 + 400 in
    expect(out.flash).toBe(true);
    expect(currentNote()?.text).toBe('cash balance updated');
  });

  it('nothing is re-read on reconnect when the ledger was read fine', async () => {
    net.online = true;
    const out = {};
    await act(async () => { root.render(<Probe out={out} />); });
    await flush();
    const n = server.reads.length;
    window.dispatchEvent({ type: 'online' });
    await flush();
    expect(server.reads.length).toBe(n);
    expect(out.flash).toBe(false);
  });

  it('online but failed: the real error is kept, and Try again (refetch) reads again', async () => {
    net.online = true;
    server.fail.account_transactions = { message: 'permission denied for table account_transactions' };
    const out = {};
    await act(async () => { root.render(<Probe out={out} />); });
    await flush();
    expect(out.ledger).toBe('failed');
    expect(out.a.ledgerError.message).toBe('permission denied for table account_transactions');
    delete server.fail.account_transactions;
    await act(async () => { await out.a.refetch(); });
    await flush();
    expect(out.ledger).toBe('ok');
  });

  it('the browser\'s own "online" event also brings it back', async () => {
    const out = {};
    await act(async () => { root.render(<Probe out={out} />); });
    await flush();
    net.online = true;
    // No re-render from the app's probe: only the browser event.
    window.dispatchEvent({ type: 'online' });
    await flush();
    expect(out.a.ledgerError).toBe(null);
  });
});

describe('the movement log and pay runs are read on their own', () => {
  it('offline: routes and staff stay, only the online-only part misses; back online it fills', async () => {
    const out = {};
    function Ops() {
      Object.assign(out, { ops: useOperations(T, { deliveries: false }), pay: usePayroll(T) });
      return null;
    }
    await act(async () => { root.render(<Ops />); });
    await flush();
    expect(out.ops.routes.map((r) => r.id)).toEqual(['r1']);
    expect(out.ops.movementError?.offline).toBe(true);
    expect(out.ops.movementLog).toEqual([]);
    expect(out.ops.error).toBe(null);
    expect(out.pay.employees.map((e) => e.id)).toEqual(['e1']);
    expect(out.pay.recordsError?.offline).toBe(true);
    expect(out.pay.error).toBe(null);

    net.online = true;
    await act(async () => { root.render(<Ops tick={1} />); });
    await flush();
    expect(out.ops.movementError).toBe(null);
    expect(out.ops.movementLog.map((m) => m.id)).toEqual(['M1']);
    expect(out.pay.recordsError).toBe(null);
    expect(out.pay.payrollRecords.map((r) => r.id)).toEqual(['P1']);
  });
});
