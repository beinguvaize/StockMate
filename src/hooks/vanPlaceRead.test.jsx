import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';
import { transferOutcome } from '../lib/vehiclesView';

/**
 * Load and unload of a van first read where the van's stock is kept. A read
 * that failed was taken for "this van has no place yet", and a second place was
 * made for it: its stock was then split over two.
 */
let down = null; // the kind of place that cannot be read
let places; const inserted = []; const calls = [];
const table = () => {
  const eq = {}; let row = null;
  const q = {
    select: () => q, is: () => q, order: () => q, limit: () => q, in: () => q, gte: () => q, lte: () => q, neq: () => q, not: () => q, or: () => q, range: () => q,
    eq: (k, v) => { eq[k] = v; return q; },
    insert: (r) => { row = { id: `NEW-${r.type}`, ...r }; inserted.push(r); return q; },
    single: () => q,
    then: (ok) => Promise.resolve(row ? { data: row, error: null }
      : eq.type && eq.type === down ? { data: null, error: { message: 'Failed to fetch' } }
        : { data: places.filter((p) => p.type === eq.type), error: null }).then(ok),
  };
  return q;
};
vi.mock('../lib/supabase', () => ({
  supabase: { from: () => table(), rpc: async (fn, p) => { calls.push([fn, p]); return { data: null, error: null }; } },
  restInsert: vi.fn(), restUpdate: vi.fn(), restRpc: vi.fn(),
}));
vi.mock('../lib/offline/hookAdapter', () => ({
  isElectron: () => false, fetchWithCache: async () => ({ data: [] }), readFromServer: async () => [],
}));
vi.mock('../context/OfflineContext', () => ({ useOffline: () => ({ online: true }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' } }) }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('./useRefetchOnFocus', () => ({ default: () => {} }));

globalThis.React = React;
const { useOperations } = await import('./useOperations.js');

let dom; let root; let act; let ops;
beforeEach(async () => {
  down = null; inserted.length = 0; calls.length = 0;
  places = [{ id: 'WH', type: 'WAREHOUSE' }, { id: 'VAN', type: 'VEHICLE' }];
  vi.spyOn(console, 'error').mockImplementation(() => {});
  dom = installMiniDom();
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  const Probe = () => { ops = useOperations('t1'); return null; };
  await act(async () => { root.render(<Probe />); });
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.restoreAllMocks(); });

const items = [{ productId: 'p1', quantity: 2 }];
const run = async (what) => { let r; await act(async () => { r = await ops[what]('v1', items); }); return r; };

describe('where the van keeps its stock', () => {
  for (const what of ['loadVan', 'unloadVan']) {
    for (const kind of ['VEHICLE', 'WAREHOUSE']) {
      it(`${what}: the ${kind} place cannot be read, so nothing is made and nothing moves`, async () => {
        down = kind;
        const res = await run(what);
        expect(inserted).toEqual([]);
        expect(calls).toEqual([]);
        expect(res.errors).toEqual([expect.stringMatching(/could not be read, so nothing was moved/)]);
        expect(transferOutcome(items, res).lines[0].status).toBe('failed');
      });
    }
  }

  it('a van that has no place yet gets one, and the load goes on it', async () => {
    places = [{ id: 'WH', type: 'WAREHOUSE' }];
    const res = await run('loadVan');
    expect(inserted).toHaveLength(1);
    expect(calls[0][1]).toMatchObject({ p_from_location_id: 'WH', p_to_location_id: 'NEW-VEHICLE' });
    expect(res.success).toBe(true);
  });
});
