import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * Staff names on a local-first install, with the REAL cache reader: it answers
 * with the device's copy at once (empty the first time) and asks the server
 * afterwards. A failure of that later read used to reach nobody: the driver
 * list was empty with no word about it.
 */
const copy = []; const net = {};
vi.mock('../lib/supabase', () => ({
  supabase: { from: () => {
    const q = { then: (ok, no) => net.answer().then(ok, no) };
    for (const k of ['select', 'is', 'eq', 'order', 'range']) q[k] = () => q;
    return q;
  } },
  restRpc: vi.fn(), restInsert: vi.fn(), restUpdate: vi.fn(),
}));
vi.mock('../lib/offline/mode.js', async (orig) => ({ ...(await orig()), localFirstEnabled: () => true, isElectron: () => false }));
vi.mock('../lib/offline/cache.js', async (orig) => ({ ...(await orig()), getRecords: async () => [...copy], putRecords: async () => {}, getMeta: async () => null, setMeta: async () => {} }));
vi.mock('../lib/offline/outbox.js', async (orig) => ({ ...(await orig()), allOps: async () => [] }));
vi.mock('./useFreshness', () => ({ useFreshness: () => ({}), useReadOwner: () => null, focusRefresh: () => {} }));
vi.mock('./useRefetchOnFocus', () => ({ default: () => {} }));

globalThis.React = React;
const { useStaffNames } = await import('./useStaffNames.js');

const later = (v, ms = 30) => new Promise((r) => setTimeout(() => r(v), ms));
const refused = () => later({ data: null, error: { message: 'Failed to fetch' } });
const names = (...n) => () => later({ data: n.map((name) => ({ id: name, name })), error: null });
const online = (onLine) => Object.defineProperty(globalThis, 'navigator', { value: { userAgent: 'Chrome', onLine }, configurable: true });

let dom; let root; let act; let out; let seen;
beforeEach(async () => {
  copy.length = 0; seen = [];
  vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'warn').mockImplementation(() => {});
  dom = installMiniDom(); online(true);
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.useRealTimers(); vi.restoreAllMocks(); });
const Probe = ({ shop }) => { out = useStaffNames(shop); seen.push([out.staff.length, out.error]); return null; };
const wait = (ms) => act(async () => { await new Promise((r) => setTimeout(r, ms)); });
const mount = async (shop = 't1', ms = 120) => { await act(async () => { root.render(<Probe shop={shop} />); }); await wait(ms); };

describe('staff names on a local-first install', () => {
  it('an empty copy and a read that fails afterwards is an error, not an empty shop', async () => {
    net.answer = refused;
    await mount();
    expect(seen[0]).toEqual([0, null]);   // the empty copy came first
    expect(out.staff).toEqual([]);
    expect(out.error).toBe('Failed to fetch');
  });

  it('trying again brings the names and takes the error away', async () => {
    net.answer = refused;
    await mount();
    net.answer = names('Asha', 'Binu');
    await act(async () => { await out.refetch(); });
    expect(out.error).toBe('Failed to fetch');   // not taken back before the server has answered
    await wait(120);
    expect(out.staff.map((s) => s.name)).toEqual(['Asha', 'Binu']);
    expect(out.error).toBe(null);
  });

  it('a saved copy keeps its names when the read fails', async () => {
    copy.push({ id: 'e1', name: 'Asha', tenant_id: 't1' });
    net.answer = refused;
    await mount();
    expect(out.staff.map((s) => s.name)).toEqual(['Asha']);
    expect(out.error).toBe('Failed to fetch');
  });

  it('a shop with no staff is not an error', async () => {
    net.answer = names();
    await mount();
    expect(out.staff).toEqual([]);
    expect(out.error).toBe(null);
  });

  it('without internet and with nothing saved it says so', async () => {
    online(false); net.answer = vi.fn(names('Asha'));
    await mount();
    expect(net.answer).not.toHaveBeenCalled();
    expect(out.error).toMatch(/No internet connection/);
  });

  it('a server that never answers is an error after 15 seconds', async () => {
    vi.useFakeTimers();
    net.answer = () => new Promise(() => {});
    await act(async () => { root.render(<Probe shop="t1" />); });
    await act(async () => { await vi.advanceTimersByTimeAsync(14000); });
    expect(out.error).toBe(null);
    await act(async () => { await vi.advanceTimersByTimeAsync(2000); });
    expect(out.error).toMatch(/no answer/i);
  });

  it("another shop does not get the first one's error", async () => {
    net.answer = refused;
    await mount();
    net.answer = names('Citra');
    await mount('t2');
    expect(out.staff.map((s) => s.name)).toEqual(['Citra']);
    expect(out.error).toBe(null);
  });
});
