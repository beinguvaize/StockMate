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
let answer; let orders; let madeElsewhere; let places; const inserted = []; const calls = [];
const table = () => {
  const eq = {}; const order = []; let row = null;
  const q = {
    select: () => q, is: () => q, order: (k, o) => { order.push(`${k} ${o?.ascending !== false ? 'up' : 'down'}`); return q; }, limit: () => q, in: () => q, gte: () => q, lte: () => q, neq: () => q, not: () => q, or: () => q, range: () => q,
    eq: (k, v) => { eq[k] = v; return q; },
    insert: (r) => {
      if (madeElsewhere) { places.push({ id: 'THEIRS', type: 'VEHICLE' }); if (madeElsewhere === 'unreadable') down = 'VEHICLE'; eq.refused = true; return q; }
      row = { id: `NEW-${r.type}`, ...r }; inserted.push(r); return q;
    },
    single: () => q,
    then: (ok) => { if (eq.type) orders[eq.type] = order; return Promise.resolve(eq.refused ? { data: null, error: { code: '23505', hint: 'VAN_PLACE_EXISTS', message: 'This van already has its stock place. Try again.' } }
      : row ? { data: row, error: null }
      : eq.type && eq.type === down ? { data: null, error: { message: 'Failed to fetch' } }
        : { data: places.filter((p) => p.type === eq.type), error: null }).then(ok); },
  };
  return q;
};
vi.mock('../lib/supabase', () => ({
  supabase: { from: () => table(), rpc: async (fn, p) => { calls.push([fn, p]); return answer; } },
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
  down = null; answer = { data: null, error: null }; orders = {}; madeElsewhere = false; inserted.length = 0; calls.length = 0;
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

  // A load sent again after a lost answer is the same load only from the same warehouse.
  it.each(['loadVan', 'unloadVan'])('%s: the oldest warehouse, by id when two are equally old', async (what) => {
    await run(what);
    expect(orders.WAREHOUSE).toEqual(['created_at up', 'id up']);
  });

  it.each(['loadVan', 'unloadVan'])('%s: of two places of one van, the oldest, then by id', async (what) => {
    await run(what);
    expect(orders.VEHICLE).toEqual(['created_at up', 'id up']);
  });

  it('another tab made the place first: the load goes on that one', async () => {
    places = [{ id: 'WH', type: 'WAREHOUSE' }];
    madeElsewhere = true;
    const res = await run('loadVan');
    expect(calls).toHaveLength(1);
    expect(calls[0][1]).toMatchObject({ p_from_location_id: 'WH', p_to_location_id: 'THEIRS' });
    expect(res.success).toBe(true);
  });

  it('that place cannot be read: a line whose first try got no answer is still not confirmed', async () => {
    answer = { data: null, status: 504, error: { message: '' } };
    await run('loadVan');
    places = [{ id: 'WH', type: 'WAREHOUSE' }];
    madeElsewhere = 'unreadable';
    const res = await run('loadVan');
    expect(calls).toHaveLength(1);
    expect(transferOutcome(items, res).lines[0].status).toBe('unconfirmed');
  });

  it('a van that has no place yet gets one, and the load goes on it', async () => {
    places = [{ id: 'WH', type: 'WAREHOUSE' }];
    const res = await run('loadVan');
    expect(inserted).toHaveLength(1);
    expect(calls[0][1]).toMatchObject({ p_from_location_id: 'WH', p_to_location_id: 'NEW-VEHICLE' });
    expect(res.success).toBe(true);
  });
});
