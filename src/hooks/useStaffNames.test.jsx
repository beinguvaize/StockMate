import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/** A screen that picks a person reads names (staff_names), never the staff record. */
const asked = []; const answer = {};
vi.mock('../lib/supabase', () => ({
  supabase: { from: (table) => {
    asked.push(table);
    const q = { then: (ok, no) => Promise.resolve(answer[table] || { data: [], error: null }).then(ok, no) };
    for (const k of ['select', 'is', 'eq', 'order', 'range']) q[k] = () => q;
    return q;
  } },
  restRpc: vi.fn(), restInsert: vi.fn(), restUpdate: vi.fn(),
}));
vi.mock('../lib/offline/hookAdapter', () => ({
  readCacheThenRevalidate: async (table, query) => { const r = await query(); return r.error ? [] : r.data; },
  isElectron: () => false, fetchWithCache: vi.fn(), queueFirst: vi.fn(), queueAfterTransportFailure: vi.fn(),
  upsertCachedRow: vi.fn(), upsertCachedRows: vi.fn(), removeCachedRows: vi.fn(), isOfflineError: () => false,
}));
vi.mock('./useFreshness', () => ({ useFreshness: () => ({}), useReadOwner: () => null, focusRefresh: () => {} }));
vi.mock('./useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' } }) }));

globalThis.React = React;
const { useStaffNames } = await import('./useStaffNames.js');
const { usePeople } = await import('./usePeople.js');

let dom; let root; let act; let out;
beforeEach(async () => {
  asked.length = 0; for (const k of Object.keys(answer)) delete answer[k];
  vi.spyOn(console, 'error').mockImplementation(() => {});
  dom = installMiniDom();
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.restoreAllMocks(); });
const mount = async (hook) => {
  const Probe = () => { out = hook(); return null; };
  await act(async () => { root.render(<Probe />); });
  await act(async () => { await new Promise((r) => setTimeout(r, 20)); });
};

describe('staff names', () => {
  it('come from staff_names alone', async () => {
    answer.staff_names = { data: [{ id: 'e1', name: 'Asha', position: 'Driver' }], error: null };
    await mount(() => useStaffNames('t1'));
    expect(out.staff.map((s) => s.name)).toEqual(['Asha']);
    expect(out.error).toBe(null);
    expect(new Set(asked)).toEqual(new Set(['staff_names']));
  });

  it('a failed read is said, not shown as "no staff"', async () => {
    answer.staff_names = { data: null, error: { message: 'Failed to fetch' } };
    await mount(() => useStaffNames('t1'));
    expect(out.staff).toEqual([]);
    expect(out.error).toBe('Failed to fetch');
  });

  it('the people hook reads the staff records only where it is asked to', async () => {
    await mount(() => usePeople('t1'));
    expect(asked).not.toContain('employees');
    asked.length = 0;
    await mount(() => usePeople('t1', { employees: true }));
    expect(asked).toContain('employees');
  });
});
