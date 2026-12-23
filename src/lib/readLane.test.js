import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { createReadLane, laneOf, listKeyOf, MAX_BULK, HOLD_MS } from './readLane.js';
import { createRequestShare } from './requestShare.js';

const U = 'https://x.supabase.co/rest/v1';
const LIST = (t, o = 0) => `${U}/${t}?select=*&tenant_id=eq.A&order=name.asc&offset=${o}&limit=1000`;
const DELTA = (t) => `${U}/${t}?select=*&tenant_id=eq.A&updated_at=gt.2026-01-01&order=updated_at.asc&limit=1000`;
const ids = (n) => Array.from({ length: n }, (_, i) => `S${i}`).join(',');

describe('which reads may wait', () => {
  it('whole lists and the small extras', () => {
    expect(laneOf(LIST('sales'))).toBe('list');
    expect(laneOf(`${U}/sales?select=*,sale_items(*)&id=in.(${ids(150)})`)).toBe('list');
    expect(laneOf(`${U}/rpc/backup_status`)).toBe('later');
    expect(laneOf(`${U}/rpc/get_dashboard_kpis`)).toBe('first');
  });
  it('never a look-up, a read-back after a save, a sale, sign-in or anything unknown', () => {
    for (const u of [
      `${U}/sales?select=*&tenant_id=eq.A&id=in.(S1,S2)`,
      `${U}/users?select=*&id=eq.u1`, `${U}/tenants?select=*&id=eq.A`,
      `${U}/products?select=*&tenant_id=eq.A&barcode=eq.890&limit=1`,
      `${U}/expenses?select=id&or=(and(date.gte.2026-01-01))&offset=0&limit=1000`,
      // the sync engine sends waiting bills between two rounds of these
      DELTA('clients'), `${U}/clients?select=*&tenant_id=eq.A&order=id.asc&offset=0&limit=1000`,
      `${U}/rpc/process_sale`, `${U}/rpc/edit_sale`, `${U}/rpc/get_gstr3b`,
      'https://x.supabase.co/auth/v1/token?grant_type=refresh_token',
      'https://x.supabase.co/functions/v1/payroll-run', 'not a url',
    ]) expect(laneOf(u)).toBe(null);
  });
});

describe('the lane', () => {
  let open; let sent;
  const send = (name) => () => new Promise((res) => { sent.push({ name, done: res }); });
  const names = () => sent.map((s) => s.name);
  const flush = () => vi.advanceTimersByTimeAsync(0);
  beforeEach(() => { vi.useFakeTimers(); open = true; sent = []; });
  afterEach(() => { vi.useRealTimers(); });

  it('holds lists until the figures have answered, then runs them a few at a time, extras last', async () => {
    const lane = createReadLane({ active: () => open });
    lane.run('first', send('kpis'));
    for (let i = 0; i < 8; i++) lane.run('list', send(`list${i}`));
    lane.run('later', send('backup'));
    expect(names()).toEqual(['kpis']);
    expect(lane.busy).toBe(true);
    lane.release();
    expect(names()).toEqual(['kpis', 'list0', 'list1', 'list2', 'list3', 'list4']);
    expect(sent.length - 1).toBe(MAX_BULK);
    sent[1].done(); await flush();
    expect(names().at(-1)).toBe('list5');
    for (let i = 0; i < 12; i++) { sent.forEach((s) => s.done()); await flush(); }
    expect(names().at(-1)).toBe('backup');
    expect(lane.busy).toBe(false);
  });

  it('stops holding by itself when the figures are slow', async () => {
    const lane = createReadLane({ active: () => open });
    lane.run('list', send('a'));
    await vi.advanceTimersByTimeAsync(HOLD_MS - 1);
    expect(names()).toEqual([]);
    await vi.advanceTimersByTimeAsync(1);
    expect(names()).toEqual(['a']);
  });

  it('on another page nothing waits, and what was waiting goes out', () => {
    const lane = createReadLane({ active: () => open });
    for (let i = 0; i < 9; i++) lane.run('list', send(`d${i}`));
    open = false;
    lane.run('list', send('sales page'));
    expect(names()).toHaveLength(10);
  });

  it('leaving the Dashboard sends everything waiting', () => {
    const lane = createReadLane({ active: () => open });
    for (let i = 0; i < 9; i++) lane.run('list', send(`d${i}`));
    lane.leave();
    expect(names()).toHaveLength(9);
  });

  it('holds again the next time the Dashboard opens', () => {
    const lane = createReadLane({ active: () => open });
    lane.release(); lane.arrive();
    lane.run('list', send('a'));
    expect(names()).toEqual([]);
  });

  it('never holds a read past the limit, whatever happened before it', async () => {
    const lane = createReadLane({ active: () => open });
    // Held, sent because the page changed, then held again: a second hold.
    lane.run('list', send('a'));
    await vi.advanceTimersByTimeAsync(1000);
    open = false; lane.run('list', send('b')); expect(names()).toEqual(['a', 'b']);
    open = true; lane.run('list', send('c'));
    expect(names()).not.toContain('c');
    await vi.advanceTimersByTimeAsync(HOLD_MS);
    expect(names()).toContain('c');
  });

  it('a read already let go is not held again by the page opening again', async () => {
    const lane = createReadLane({ active: () => open, max: 1 });
    lane.release();
    lane.run('list', send('a')); lane.run('list', send('b'));
    expect(names()).toEqual(['a']);
    lane.arrive();
    expect(names()).toEqual(['a', 'b']);
    lane.run('list', send('c'));
    await vi.advanceTimersByTimeAsync(HOLD_MS);
    sent.forEach((s) => s.done()); await flush();
    expect(names()).toContain('c');
  });

  it("says how each shop's whole list was answered", async () => {
    const lane = createReadLane({ active: () => open });
    const said = []; lane.onListAnswer((k, ok) => said.push([k, ok]));
    lane.release();
    await lane.run('list', async () => ({ ok: true }), listKeyOf(LIST('clients')));
    await lane.run('list', async () => ({ ok: false }), listKeyOf(LIST('sales')));
    await lane.run('list', async () => ({ ok: true }), listKeyOf(LIST('sales', 1000)));
    expect(said).toEqual([['clients|A', true], ['sales|A', false]]);
  });

  it('hands back the answer or the failure of each read, and a failure frees its place', async () => {
    const lane = createReadLane({ active: () => open, max: 1 });
    lane.release();
    const a = lane.run('list', () => Promise.reject(new Error('no answer')));
    const b = lane.run('list', () => Promise.resolve('rows'));
    await expect(a).rejects.toThrow('no answer');
    await expect(b).resolves.toBe('rows');
  });
});

describe('through the request share', () => {
  it('a save goes out at once while lists are held', () => {
    const calls = [];
    const lane = createReadLane({ active: () => true });
    const s = createRequestShare({ fetchImpl: (u, i) => { calls.push(`${i?.method || 'GET'} ${u}`); return new Promise(() => {}); }, lane });
    s.fetch(LIST('sales'));
    s.fetch(`${U}/rpc/process_sale`, { method: 'POST', body: '{}' });
    s.fetch(`${U}/expenses`, { method: 'POST', body: '{}' });
    expect(calls).toEqual([`POST ${U}/rpc/process_sale`, `POST ${U}/expenses`]);
  });

  it('the same figure asked twice at once is one request; another period or shop is its own', async () => {
    const calls = [];
    const s = createRequestShare({
      fetchImpl: async (u, i) => { calls.push(i.body); return new Response(i.body); }, lane: createReadLane({ active: () => false }),
    });
    const ask = (b, tok = 't') => s.fetch(`${U}/rpc/get_pl_ranged`, { method: 'POST', body: JSON.stringify(b), headers: { Authorization: tok } });
    const [a, b] = await Promise.all([ask({ p: 1 }), ask({ p: 1 }), ask({ p: 2 }), ask({ p: 1 }, 'other')]);
    expect(await a.json()).toEqual({ p: 1 });
    expect(await b.json()).toEqual({ p: 1 });
    expect(calls).toHaveLength(3);
  });
});
