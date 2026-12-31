import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import React from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';

vi.mock('../supabase', () => ({ supabase: { rpc: vi.fn() }, restRpc: vi.fn() }));
const { computePosTotals } = await import('../../pages/sales/lib/posTotals');
const { shadowBillTotals, shadowStats, SHOP_STATS_KEY, __resetShadowForTests } = await import('./shadow');
const { countShopDay, sendShopDays, DAYS_KEY, KEEP_DAYS } = await import('./shopCounts');
const { RustCheckTable, pct } = await import('../../components/admin/RustCheckPanel');
const realCore = await import('./pkg/bookledger_core_wasm.js');
globalThis.React = React;
realCore.initSync({ module: readFileSync(fileURLToPath(new URL('./pkg/bookledger_core_wasm_bg.wasm', import.meta.url))) });

const SHOP = '11111111-2222-3333-4444-555555555555';
const OTHER = '99999999-2222-3333-4444-555555555555';
const memory = () => {
  const m = new Map();
  return { getItem: (k) => (m.has(k) ? m.get(k) : null), setItem: (k, v) => { m.set(k, String(v)); }, removeItem: (k) => { m.delete(k); } };
};
/** The server's rule (record_rust_check): one row per shop+day+key+edited, the larger figure kept. */
const server = () => {
  const rows = new Map();
  const send = async (p) => {
    const k = [p.p_tenant_id, p.p_day, p.p_day_key, p.p_edited].join('|');
    const was = rows.get(k) || {};
    rows.set(k, Object.fromEntries(['p_same', 'p_known_diff', 'p_unknown_diff', 'p_skipped', 'p_failed'].map((f) => [f, Math.max(was[f] || 0, p[f])])));
    return { data: true, error: null };
  };
  return { rows, send, sum: (f) => [...rows.values()].reduce((a, r) => a + r[f], 0) };
};
let warn;
beforeEach(() => { __resetShadowForTests(); warn = vi.spyOn(console, 'warn').mockImplementation(() => {}); });
afterEach(() => { warn.mockRestore(); });

describe('the day\'s counts', () => {
  it('sends a finished day once, as totals, and forgets it', async () => {
    const storage = memory(); const s = server();
    for (let i = 0; i < 3; i += 1) countShopDay(SHOP, { status: 'same' }, { storage, today: '2026-12-01' });
    countShopDay(SHOP, { status: 'different', known: true }, { storage, today: '2026-12-01' });
    countShopDay(SHOP, { status: 'different', edited: true }, { storage, today: '2026-12-01' });
    countShopDay(SHOP, { status: 'core-error' }, { storage, today: '2026-12-01' });
    expect(await sendShopDays(SHOP, { storage, today: '2026-12-01', send: s.send })).toEqual({ sent: 0 }); // not over yet
    expect(await sendShopDays(SHOP, { storage, today: '2026-12-02', send: s.send })).toEqual({ sent: 1 });
    expect([s.sum('p_same'), s.sum('p_known_diff'), s.sum('p_unknown_diff'), s.sum('p_failed'), s.rows.size]).toEqual([3, 1, 1, 1, 2]);
    expect(JSON.parse(storage.getItem(DAYS_KEY))[SHOP].days).toEqual({});
  });

  it('a lost answer: sent again the next day, counted once', async () => {
    const storage = memory(); const s = server();
    for (let i = 0; i < 5; i += 1) countShopDay(SHOP, { status: 'same' }, { storage, today: '2026-12-01' });
    const lost = vi.fn(async (p) => { await s.send(p); return { data: null, error: new Error('no answer') }; });
    expect(await sendShopDays(SHOP, { storage, today: '2026-12-02', send: lost })).toEqual({ sent: 0, failed: true });
    expect(warn).toHaveBeenCalledTimes(1);
    expect(await sendShopDays(SHOP, { storage, today: '2026-12-02', send: lost })).toEqual({ sent: 0 }); // one try a day
    expect(lost).toHaveBeenCalledTimes(1);
    expect(await sendShopDays(SHOP, { storage, today: '2026-12-03', send: s.send })).toEqual({ sent: 1 });
    expect(s.sum('p_same')).toBe(5);
  });

  it('two browsers of one shop add up, two shops in one browser stay apart', async () => {
    const s = server(); const a = memory(); const b = memory();
    for (const st of [a, b]) countShopDay(SHOP, { status: 'same' }, { storage: st, today: '2026-12-01' });
    countShopDay(OTHER, { status: 'skipped' }, { storage: a, today: '2026-12-01' });
    for (const st of [a, b]) await sendShopDays(SHOP, { storage: st, today: '2026-12-02', send: s.send });
    expect(s.sum('p_same')).toBe(2);
    expect(s.sum('p_skipped')).toBe(0); // the other shop's day waits for the other shop
  });

  it('offline: nothing is tried and nothing is lost; old days are dropped', async () => {
    const storage = memory(); const send = vi.fn();
    for (let i = 1; i <= KEEP_DAYS + 3; i += 1) countShopDay(SHOP, { status: 'same' }, { storage, today: `2026-12-${String(i).padStart(2, '0')}` });
    expect(await sendShopDays(SHOP, { storage, today: '2026-12-30', online: false, send })).toEqual({ sent: 0 });
    expect(send).not.toHaveBeenCalled();
    const kept = Object.keys(JSON.parse(storage.getItem(DAYS_KEY))[SHOP].days);
    expect([kept.length, kept[0]]).toEqual([KEEP_DAYS, '2026-12-04']);
  });

  it('blocked storage never throws', async () => {
    const storage = { getItem: () => { throw new Error('x'); }, setItem: () => { throw new Error('x'); } };
    expect(() => countShopDay(SHOP, { status: 'same' }, { storage, today: '2026-12-01' })).not.toThrow();
    expect(await sendShopDays(SHOP, { storage, today: '2026-12-02', send: vi.fn() })).toEqual({ sent: 0 });
  });
});

describe('from the sales screen', () => {
  const OPTS = { taxMode: 'EXCLUSIVE', discount: '' };
  const ring = (cart, deps, opts = OPTS) => shadowBillTotals(SHOP, cart, opts, computePosTotals(cart, OPTS), { loadCore: () => realCore, ...deps });
  const bill = (price) => [{ name: 'Rice', price, quantity: 2, taxRate: 18 }];

  it('off in the code: nothing counted, nothing sent', async () => {
    const storage = memory(); const send = vi.fn();
    await ring(bill(100), { storage, days: { today: '2026-12-01', send } });
    expect(storage.getItem(DAYS_KEY)).toBe(null);
    expect(send).not.toHaveBeenCalled();
  });

  it('on: an edited bill is counted apart, and only numbers leave', async () => {
    const storage = memory(); const sent = [];
    const send = async (p) => { sent.push(p); return { error: null }; };
    const on = (today) => ({ storage, shopCheckOn: true, days: { today, send, newKey: () => 'k' } });
    await ring(bill(100), on('2026-12-01'));
    await ring(bill(100), on('2026-12-01'), { ...OPTS, editing: true });
    expect(Object.keys(shadowStats(storage, SHOP_STATS_KEY).where)).toEqual(['pos-screen', 'pos-edit']);
    await ring(bill(50), on('2026-12-02'));
    await vi.waitFor(() => expect(sent).toHaveLength(2));
    const row = (edited) => ({ p_tenant_id: SHOP, p_day: '2026-12-01', p_day_key: 'k', p_edited: edited, p_same: 1, p_known_diff: 0, p_unknown_diff: 0, p_skipped: 0, p_failed: 0 });
    expect(sent).toEqual([row(false), row(true)]);
  });

  it('the sales screen says when a saved bill is being edited', () => {
    const src = readFileSync(fileURLToPath(new URL('../../pages/sales/components/InvoiceBuilder.jsx', import.meta.url)), 'utf8');
    expect(src).toMatch(/shadowBillTotals\(currentTenantId, cart, \{[^}]*editing: !!editId,/);
  });
});

describe('the admin list', () => {
  it('shows each shop\'s figures; a share is never rounded up to 100%', () => {
    const r = { tenant_id: SHOP, shop: 'Shop A', last_day: '2026-12-01', same: 99999, known_diff: 0, unknown_diff: 1, skipped: 4, failed: 0, edited_same: 7, edited_diff: 0 };
    expect(pct(r)).toBe('99.99%');
    expect(pct({ same: 0, known_diff: 0, unknown_diff: 0 })).toBe('—');
    const html = renderToStaticMarkup(<RustCheckTable rows={[r]} />);
    for (const t of ['Shop A', '2026-12-01', '99.99%', '7 / 0']) expect(html).toContain(t);
  });
});
