import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * Transfer Stock and the van load / unload send an id with each move, keep it
 * while the answer is unknown and take a new one once it is confirmed, so a move
 * sent again after a lost answer is made once (20270276).
 */
const sent = [];
let answer;
let down = null; let asked = null;   // the kind of place that cannot be read; the kind asked for
const chain = new Proxy(() => chain, { get: (_t, k) => {
  if (k === 'eq') return (col, v) => { if (col === 'type') asked = v; return chain; };
  if (k !== 'then') return chain;
  const failed = down && asked === down; asked = null;
  return (ok) => Promise.resolve(failed ? { data: null, error: { message: 'Failed to fetch' } } : { data: [{ id: 'LOC' }], error: null }).then(ok);
} });
vi.mock('../lib/supabase', () => ({
  supabase: { from: () => chain, rpc: async (fn, p) => { sent.push([fn, p]); return answer; } },
  restRpc: vi.fn(), restInsert: vi.fn(), restUpdate: vi.fn(),
}));
vi.mock('./useFreshness', () => ({
  useFreshness: () => ({ savedCopy: false, updating: false, error: null, savedAt: null, freshIds: [], retry: () => {} }),
  useReadOwner: () => ({}), focusRefresh: () => {}, useReadStatus: () => ({ state: 'ok', savedAt: null, error: null, change: null }),
}));
vi.mock('../context/OfflineContext', () => ({ useOffline: () => ({ online: true }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' } }) }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('./useRefetchOnFocus', () => ({ default: () => {} }));

globalThis.React = React;
const { useOperations } = await import('./useOperations.js');
const { useInventory } = await import('./useInventory.js');
const { transferOutcome } = await import('../lib/vehiclesView');
const { default: TransferStockModal } = await import('../pages/inventory/components/TransferStockModal.jsx');

const LOST = { data: null, status: 504, error: { message: '' } };
const MOVED = { data: true, status: 200, error: null };
const ALREADY = { data: false, status: 200, error: null };

let dom; let root; let act;
beforeEach(async () => {
  sent.length = 0; down = null;
  vi.spyOn(console, 'error').mockImplementation(() => {});
  dom = installMiniDom();
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.restoreAllMocks(); });

const mount = async (hook) => {
  const out = {};
  const Probe = () => { out.v = hook('t1'); return null; };
  await act(async () => { root.render(<Probe />); });
  return async (reply, run) => { answer = reply; let r; await act(async () => { r = await run(out.v); }); return r; };
};
const ids = () => sent.map(([fn, p]) => { expect(fn).toBe('transfer_inventory_atomic'); return p.p_op_id; });

describe('one id per move, kept until the server answers', () => {
  it.each([
    ['load', (o) => o.loadVan('V1', [{ productId: 'p1', quantity: 3 }])],
    ['unload', (o) => o.unloadVan('V1', [{ productId: 'p1', quantity: 3 }])],
  ])('van %s', async (_name, run) => {
    const go = await mount(useOperations);
    expect(await go(LOST, run)).toMatchObject({ success: false, unconfirmed: ['p1'] });
    expect(await go(ALREADY, run)).toMatchObject({ success: true, already: ['p1'] });
    expect(await go(MOVED, run)).toEqual({ success: true, transferred: 1, errors: [] });
    const [a, b, c] = ids();
    expect(a).toMatch(/^[0-9a-f-]{36}$/);
    expect(b).toBe(a);
    expect(c).not.toBe(a);
  });

  it('Transfer Stock: another note is the same move, another amount is not', async () => {
    const go = await mount(useInventory);
    const run = (qty, note) => (o) => o.transferStock('p1', 'L1', 'L2', qty, { note });
    expect((await go(LOST, run(3, 'a'))).error.status).toBe(504);
    expect(await go(ALREADY, run(3, 'b'))).toEqual({ error: null, already: true });
    expect(await go(MOVED, run(3, 'b'))).toEqual({ error: null });
    await go(LOST, run(3)); await go(LOST, run(4));
    const [a, b, c, d, e] = ids();
    expect(b).toBe(a);
    expect(new Set([a, c, d, e]).size).toBe(4);
  });
});

const reload = async () => {
  await act(async () => root.unmount());
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
};
const ten = (o) => o.transferStock('p1', 'L1', 'L2', 10, {});

describe('the id outlives the screen', () => {
  it('Transfer Stock after a reload sends the same id, and a new one once confirmed', async () => {
    let go = await mount(useInventory);
    await go(LOST, ten);
    await reload();
    go = await mount(useInventory);
    expect(await go(ALREADY, ten)).toEqual({ error: null, already: true });
    await go(MOVED, ten);
    const [a, b, c] = ids();
    expect(b).toBe(a);
    expect(c).not.toBe(a);
  });

  it('a van line too', async () => {
    let go = await mount(useOperations);
    const run = (o) => o.loadVan('V1', [{ productId: 'p1', quantity: 3 }]);
    await go(LOST, run);
    await reload();
    go = await mount(useOperations);
    await go(ALREADY, run);
    const [a, b] = ids();
    expect(b).toBe(a);
  });

  it('other moves of the product leave the unconfirmed one its id', async () => {
    const go = await mount(useInventory);
    await go(LOST, ten);
    await go(MOVED, (o) => o.transferStock('p1', 'L1', 'L3', 10, {}));
    await go(MOVED, (o) => o.transferStock('p1', 'L1', 'L2', 12, {}));
    await go(ALREADY, ten);
    const [a, , , again] = ids();
    expect(again).toBe(a);
  });

  it.each(['5', '"text"', '[1]', 'not json'])('a damaged stored value (%s) is taken as none', async (value) => {
    sessionStorage.setItem('stockMoves', value);
    const go = await mount(useInventory);
    expect((await go(LOST, ten)).error.status).toBe(504);
    await go(ALREADY, ten);
    const [a, b] = ids();
    expect(b).toBe(a);
  });
});

describe.each(['loadVan', 'unloadVan'])('%s after a try without an answer, when a stock place cannot be read', (what) => {
  const one = [{ productId: 'p1', quantity: 2 }];
  const two = [...one, { productId: 'p2', quantity: 1 }];
  const status = (items, res) => transferOutcome(items, res).lines.map((l) => l.status);
  let go;
  beforeEach(async () => {
    go = await mount(useOperations);
    expect(status(one, await go(LOST, (o) => o[what]('V1', one)))).toEqual(['unconfirmed']);
  });
  const stopped = async (van, items, kind = 'VEHICLE') => {
    down = kind;
    const res = await go(MOVED, (o) => o[what](van, items));
    down = null;
    return res;
  };

  it.each(['VEHICLE', 'WAREHOUSE'])('the %s place: that line is still not confirmed, the other did not move', async (kind) => {
    const res = await stopped('V1', two, kind);
    expect(sent).toHaveLength(1);
    expect(status(two, res)).toEqual(['unconfirmed', 'failed']);
    expect(res.errors[0]).toMatch(/nothing was sent this time. The first try is still not confirmed/);
    expect(res.errors.join()).not.toMatch(/nothing was moved/);
  });

  it('another van, another amount, or a confirmed move is not that try', async () => {
    const more = [{ productId: 'p1', quantity: 12 }];
    expect(status(one, await stopped('V2', one))).toEqual(['failed']);
    expect(status(more, await stopped('V1', more))).toEqual(['failed']);
    expect(status(one, await stopped('V1', one))).toEqual(['unconfirmed']);
    await go(ALREADY, (o) => o[what]('V1', one));
    expect(status(one, await stopped('V1', one))).toEqual(['failed']);
  });
});

/** Transfer Stock on screen, with the real hook behind it. */
describe('the Transfer Stock screen', () => {
  const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
  const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
  const find = (pred) => walk(dom.document.body, (n) => n.nodeType === 1 && pred(n))[0];
  const move = () => props(find((n) => n.nodeName === 'BUTTON' && n.textContent.trim() === 'Move stock'));
  const text = () => dom.document.body.textContent;
  let stock;
  const Screen = () => {
    const { transferStock, moveUnconfirmed } = useInventory('t1');
    return <TransferStockModal products={[{ id: 'p1', name: 'Rice' }]} locations={[{ id: 'L1', name: 'Main' }, { id: 'L2', name: 'Back' }]}
      balances={[{ location_id: 'L1', product_id: 'p1', quantity: stock }]} onTransfer={transferStock} isUnconfirmed={moveUnconfirmed} onClose={() => {}} />;
  };
  const show = () => act(async () => { root.render(<Screen />); });
  const fill = async (qty) => {
    await act(async () => { props(find((n) => props(n)?.['data-testid'] === 'transfer-candidate')).onClick(); });
    await type(qty);
  };
  const type = (qty) => act(async () => { props(find((n) => props(n)?.['data-testid'] === 'transfer-qty')).onChange({ target: { value: qty } }); });
  const press = async (reply) => { answer = reply; await act(async () => { await move().onClick(); }); };

  it('the lost move took all the stock: Move stock stays usable for that move only', async () => {
    stock = 10;
    await show(); await fill('10'); await press(LOST);
    stock = 0; await show();
    expect(move().disabled).toBe(false);
    await type('9');
    expect(move().disabled).toBe(true);
    await type('10');
    await press(ALREADY);
    expect(text()).toContain('It had already moved on the first try, so it was not moved again.');
    const [a, b] = ids();
    expect([b, sent.length]).toEqual([a, 2]);
  });

  it('a 502 page is never shown; the log keeps it', async () => {
    stock = 10;
    await show(); await fill('3');
    const html = '<html><h1>502 Bad Gateway</h1></html>';
    await press({ data: null, status: 502, error: { message: html } });
    expect(text()).toContain("Couldn't confirm this move");
    expect(text()).toContain('The server did not answer.');
    expect(text()).not.toContain('<h1>');
    expect(console.error.mock.calls.some((c) => c.some((v) => v?.message === html))).toBe(true);
  });

  it('a deadlock is said in the plain busy words', async () => {
    stock = 10;
    await show(); await fill('3');
    await press({ data: null, status: 500, error: { code: '40P01', message: 'deadlock detected' } });
    expect(text()).toContain('The server was busy, so this did not move. Try again. (SRV-02)');
    expect(text()).not.toContain('deadlock');
    expect(text()).not.toContain('Check the stock at both places');
  });

  it('busy on a resend does not say the first try did not move', async () => {
    stock = 10;
    await show(); await fill('3'); await press(LOST);
    await press({ data: null, status: 500, error: { code: '40P01', message: 'deadlock detected' } });
    expect(text()).toContain("Couldn't confirm this move");
    expect(text()).not.toContain('did not move');
  });
});
