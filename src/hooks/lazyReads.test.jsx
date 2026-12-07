import React from 'react';
import { describe, it, expect, vi, beforeAll, afterAll, beforeEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * Reads that used to run on every page load and now run only when needed:
 *   - the Report-issue panel's own reports and notes (useBugReports enabled)
 *   - Inventory's price lists without the orders list (useOrders orders:false)
 * Mounted for real (miniDom) against a recording supabase stand-in.
 */

const asked = [];
const chain = (table) => {
  const b = {
    select() { return b; }, is() { return b; }, eq() { return b; }, order() { return b; }, limit() { return b; },
    then(res, rej) { return Promise.resolve({ data: [], error: null }).then(res, rej); },
  };
  asked.push(table);
  return b;
};
vi.mock('../lib/supabase', () => ({
  supabase: {
    from: (t) => chain(t),
    channel: () => ({ on() { return this; }, subscribe() { return this; } }),
    removeChannel: () => {},
    auth: { getUser: async () => ({ data: { user: null } }) },
  },
}));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../lib/offline/hookAdapter', () => ({ isElectron: () => false, fetchWithCache: async (_t, q) => { const r = await q(); return { data: r.data || [] }; } }));
vi.mock('./useRefetchOnFocus', () => ({ default: () => {} }));

let dom; let root; let act;
let useBugReports; let useOrders;

beforeAll(async () => {
  dom = installMiniDom();
  globalThis.React = React;
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  ({ useBugReports } = await import('./useBugReports'));
  ({ useOrders } = await import('./useOrders'));
  root = createRoot(dom.container);
});
afterAll(() => { try { act(() => root.unmount()); } catch (_) { /* gone */ } dom.cleanup(); });
beforeEach(() => { asked.length = 0; });

const flush = () => act(async () => { await new Promise((r) => setTimeout(r, 10)); });

function Reports({ open }) { useBugReports('t1', { enabled: open }); return null; }
function Prices({ orders }) { useOrders('t1', orders === undefined ? undefined : { orders }); return null; }

describe('reads only when needed', () => {
  it('bug reports: nothing on page load; reports and notes when the panel opens', async () => {
    await act(async () => { root.render(<Reports open={false} />); });
    await flush();
    expect(asked).toEqual([]);
    await act(async () => { root.render(<Reports open />); });
    await flush();
    expect(asked).toEqual(['bug_reports', 'bug_report_notes']);
  });

  it('useOrders({ orders: false }) reads price lists only; the default still reads both', async () => {
    await act(async () => { root.render(<Prices orders={false} />); });
    await flush();
    expect(asked).toEqual(['price_lists']);
    asked.length = 0;
    await act(async () => { root.render(null); });
    await act(async () => { root.render(<Prices />); });
    await flush();
    expect(asked.sort()).toEqual(['orders', 'price_lists']);
  });
});
