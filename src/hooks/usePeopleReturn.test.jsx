import React from 'react';
import { describe, it, expect, vi, beforeAll, afterAll } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

// Back on the tab, the client list is read again (a collection elsewhere moves balances).
const refreshed = vi.fn();
vi.mock('./useFreshness', () => ({
  useFreshness: () => ({}),
  useReadOwner: () => ({}),
  focusRefresh: (tenantId, keys) => refreshed(tenantId, keys),
}));
vi.mock('../lib/supabase', () => {
  const b = { select: () => b, is: () => b, eq: () => b, order: () => b, range: () => b, then: (res, rej) => Promise.resolve({ data: [], error: null }).then(res, rej) };
  return { supabase: { from: () => b }, restRpc: vi.fn(), restInsert: vi.fn(), restUpdate: vi.fn() };
});
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' } }) }));

let dom; let root; let act; let usePeople;
beforeAll(async () => {
  dom = installMiniDom();
  globalThis.React = React;
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  ({ usePeople } = await import('./usePeople'));
  root = createRoot(dom.container);
});
afterAll(() => { act(() => root.unmount()); dom.cleanup(); });

describe('usePeople', () => {
  it.each([[true, ['clients', 'suppliers', 'employees', 'users']], [false, ['clients', 'employees', 'users']]])(
    'reads its lists again on return to the tab (suppliers: %s)', async (suppliers, keys) => {
      function Probe() { usePeople('shop-a', { suppliers, employees: true }); return null; }
      await act(async () => { root.render(<Probe />); });
      refreshed.mockClear();
      dom.document.visibilityState = 'visible';
      await act(async () => { dom.document.dispatchEvent({ type: 'visibilitychange' }); });
      expect(refreshed).toHaveBeenCalledWith('shop-a', keys);
      await act(async () => { root.render(null); });
    });
});
