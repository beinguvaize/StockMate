import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import { DEMO_TENANT_ID, FLAG_KEY, RING_KEY, shadowStats, __resetShadowForTests } from './shadow';
import { shadowReturn, toCoreReturn } from './returnShadow';
import * as realCore from './pkg/bookledger_core_wasm.js';

realCore.initSync({ module: readFileSync(fileURLToPath(new URL('./pkg/bookledger_core_wasm_bg.wasm', import.meta.url))) });
const loadCore = () => realCore;

function memoryStorage(init = {}) {
  const m = new Map(Object.entries(init));
  return { getItem: (k) => (m.has(k) ? m.get(k) : null), setItem: (k, v) => { m.set(k, String(v)); }, removeItem: (k) => { m.delete(k); }, _map: m };
}
const SALE = {
  id: 'SAL-1', client_name: 'Someone', discount: 100, gst_after_discount: true,
  items: [{ productId: 'prod-a', name: 'Rice', quantity: 2, rate: 250, taxRate: 18 }, { productId: 'prod-b', name: 'Oil', quantity: 1, rate: 500, taxRate: 5 }],
};
const BACK = [{ id: 'prod-a', name: 'Rice', quantity: 1, rate: 250, taxRate: 18 }];

let warn;
beforeEach(() => { __resetShadowForTests(); warn = vi.spyOn(console, 'warn').mockImplementation(() => {}); });
afterEach(() => warn.mockRestore());

describe('the check on a saved return', () => {
  it('is off for a real shop, and for the demo shop without the switch', async () => {
    const load = vi.fn(loadCore);
    expect(await shadowReturn('11111111-2222-3333-4444-555555555555', SALE, BACK, 'EXCLUSIVE', { storage: memoryStorage({ [FLAG_KEY]: '1' }), loadCore: load })).toEqual({ status: 'off' });
    expect(await shadowReturn(DEMO_TENANT_ID, SALE, BACK, 'EXCLUSIVE', { storage: memoryStorage(), loadCore: load })).toEqual({ status: 'off' });
    expect(load).not.toHaveBeenCalled();
  });

  it('agrees on the DEV sample (265.50, GST 40.50) and counts it', async () => {
    const storage = memoryStorage({ [FLAG_KEY]: '1' });
    const before = JSON.stringify([SALE, BACK]);
    const r = await shadowReturn(DEMO_TENANT_ID, SALE, BACK, 'EXCLUSIVE', { storage, loadCore });
    expect(r).toMatchObject({ status: 'same', core: { total: 26550, gst: 4050 } });
    expect(shadowStats(storage).where.return).toMatchObject({ compared: 1, same: 1 });
    expect(JSON.stringify([SALE, BACK])).toBe(before);
  });

  it('records a difference with no name and no product id', async () => {
    const storage = memoryStorage({ [FLAG_KEY]: '1' });
    const wrong = { return_totals: () => '{"ok":true,"refund":{"total":"1","gst":"4050","shares":["0"],"limit":"1"}}' };
    expect(await shadowReturn(DEMO_TENANT_ID, SALE, BACK, 'EXCLUSIVE', { storage, loadCore: () => wrong })).toMatchObject({ status: 'different', cls: 'unexplained', fields: ['total'] });
    expect(JSON.parse(storage.getItem(RING_KEY))[0]).toMatchObject({ where: 'return', known: false });
    expect(storage.getItem(RING_KEY)).not.toMatch(/Someone|Rice|Oil|prod-|SAL-/);
  });

  it('never throws at the caller', async () => {
    const deps = () => ({ storage: memoryStorage({ [FLAG_KEY]: '1' }), loadCore });
    for (const args of [[null, null, null], [SALE, [{}], 'EXCLUSIVE'], [{}, BACK, 'WEIRD'], [{ gst_after_discount: true, items: 'x' }, BACK, 'NONE']]) {
      __resetShadowForTests();
      const r = await shadowReturn(DEMO_TENANT_ID, ...args, deps());
      expect(['skipped', 'same', 'different']).toContain(r.status);
    }
    __resetShadowForTests();
    expect(await shadowReturn(DEMO_TENANT_ID, SALE, BACK, 'EXCLUSIVE', { ...deps(), loadCore: () => Promise.reject(new Error('no wasm')) })).toEqual({ status: 'failed' });
  });

  describe('the figure the form showed', () => {
    const run = async (sale, back, taxMode, told) => {
      __resetShadowForTests();
      const storage = memoryStorage({ [FLAG_KEY]: '1' });
      const r = await shadowReturn(DEMO_TENANT_ID, sale, back, taxMode, { storage, loadCore, ...told });
      return { r, counted: shadowStats(storage).where.return };
    };
    // 0.125 kg at 45.50 with 5% on top: 5.69 + 0.28 a time, and 11.94 was paid for both.
    const TWICE = { gst_after_discount: true, discount: 0, items: [{ productId: 'prod-a', quantity: 0.25, rate: 45.5, taxRate: 5 }] };
    const ONE = [{ id: 'prod-a', quantity: 0.125, rate: 45.5, taxRate: 5 }];
    const before = (back, returned) => ({ way: 'EXCLUSIVE', paid: 11.94, back: new Map(back), returned });

    it('the last return of a bill closes on what was paid, for the core as on the form', async () => {
      const { r, counted } = await run(TWICE, ONE, 'EXCLUSIVE', { known: before([['prod-a', 0.125]], 5.98), shown: 5.96 });
      expect(r).toMatchObject({ status: 'same', core: { total: 596, gst: 28 } });
      expect(counted).toMatchObject({ compared: 1, same: 1 });
      // A form that did not close it is a difference.
      expect((await run(TWICE, ONE, 'EXCLUSIVE', { known: before([['prod-a', 0.125]], 5.98), shown: 5.97 })).r.status).toBe('different');
      // The whole bill in one go closes it too.
      expect((await run(SALE, SALE.items.map((i) => ({ ...i, id: i.productId })), 'EXCLUSIVE', { known: { way: 'EXCLUSIVE', paid: 1003.6, back: new Map(), returned: 0 } })).r).toMatchObject({ status: 'same', core: { total: 100360 } });
      // A bill line without a product is never known to be back, as on the server.
      const loose = { ...TWICE, items: [...TWICE.items, { quantity: 1, rate: 0, taxRate: 0 }] };
      expect((await run(loose, ONE, 'EXCLUSIVE', { known: before([['prod-a', 0.125]], 5.98) })).r).toMatchObject({ status: 'same', core: { total: 597 } });
    });

    it('a part of it, or a bill whose payment is not known, is compared', async () => {
      expect((await run(TWICE, ONE, 'EXCLUSIVE', { known: before([], 0), shown: 5.97 })).r).toMatchObject({ status: 'same', core: { total: 597, gst: 28 } });
      const unread = { way: null, paid: null, unsure: 'failed', back: new Map([['prod-a', 0.125]]), returned: 0 };
      expect((await run(TWICE, ONE, 'EXCLUSIVE', { known: unread, shown: 5.97 })).r.status).toBe('same');
      expect((await run(TWICE, ONE, 'EXCLUSIVE', { known: null, shown: 5.97 })).r.status).toBe('same');
    });

    it('goes by the way the bill was made in, not the shop\'s setting today', async () => {
      const known = { way: 'INCLUSIVE', paid: 900, back: new Map(), returned: 0 };
      expect((await run(SALE, BACK, 'EXCLUSIVE', { known, shown: 225 })).r).toMatchObject({ status: 'same', core: { total: 22500, gst: 3432 } });
    });

    it('a discounted bill without GST goes back less its part of the discount, also when the shop charges GST today', async () => {
      const old = { ...SALE, gst_after_discount: false };
      const { r, counted } = await run(old, BACK, 'EXCLUSIVE', { known: { way: 'NONE', paid: 900, back: new Map(), returned: 0 } });
      expect(r).toMatchObject({ status: 'same', core: { total: 22500 } });
      expect(counted).toMatchObject({ compared: 1, same: 1 });
    });

    it('the form showed something else than the rule gives: a difference, never "same"', async () => {
      expect((await run(SALE, BACK, 'EXCLUSIVE', { shown: 265.5 })).r.status).toBe('same');
      expect((await run(SALE, BACK, 'EXCLUSIVE', { shown: 270 })).r).toMatchObject({ status: 'different', cls: 'unexplained', web: { total: 27000 }, core: { total: 26550 } });
    });
  });

  it('what went before: null is as left out, and nothing odd in it is taken', () => {
    const { ret } = toCoreReturn(SALE, BACK, 'EXCLUSIVE');
    const ask = (more) => realCore.return_totals(JSON.stringify({ ...ret, ...more }));
    const before = { paid_paise: 100350, returned_paise: 0, back: [] };
    const fine = ask({});
    expect(JSON.parse(fine).ok).toBe(true);
    expect(ask({ before: null })).toBe(fine);
    expect(ask({ before })).toBe(fine); // a part of the bill: nothing closes
    const entries = (n) => Array.from({ length: n }, () => [99, 1]);
    expect(ask({ before: { ...before, back: entries(2000) } })).toBe(fine);
    expect(JSON.parse(ask({ before: { ...before, back: entries(2001) } }))).toMatchObject({ ok: false, error: { code: 'BAD_INPUT' } });
    expect(JSON.parse(ask({ before: { ...before, closes: true } }))).toMatchObject({ ok: false, error: { code: 'BAD_JSON' } });
  });

  it('an unmarked bill with GST: the core trusts the caller on what was paid, and the web sends nothing then', () => {
    const old = { ...SALE, gst_after_discount: false };
    const all = SALE.items.map((i) => ({ ...i, id: i.productId }));
    // sale_gst_way gives no `paid` for such a bill
    const { ret } = toCoreReturn(old, all, 'EXCLUSIVE', { way: 'EXCLUSIVE', paid: null, back: new Map(), returned: 0 });
    expect(ret).not.toHaveProperty('before');
    const total = (r) => Number(JSON.parse(realCore.return_totals(JSON.stringify(r))).refund.total);
    expect(total(ret)).toBe(100000);
    // Given it, the core closes: a caller must know that.
    const { bill } = toCoreReturn(SALE, all, 'EXCLUSIVE').ret;
    expect(total({ ...ret, bill, before: { paid_paise: 100050, returned_paise: 0, back: [] } })).toBe(100050);
  });

  it('skips only what the core cannot take exactly', () => {
    expect(toCoreReturn(SALE, [], 'EXCLUSIVE')).toEqual({ skip: 'empty' });
    expect(toCoreReturn(SALE, [{ ...BACK[0], quantity: 0.0000005 }], 'EXCLUSIVE')).toEqual({ skip: 'quantity' });
    expect(toCoreReturn(SALE, [{ ...BACK[0], quantity: 0.0005 }], 'EXCLUSIVE').ret.back[0].qty_micro).toBe(500);
    // A bill made before the rule: units x rate, its lines are not needed.
    expect(toCoreReturn({ ...SALE, gst_after_discount: false }, BACK, 'EXCLUSIVE').ret).toMatchObject({ after_discount: false, bill_discount_paise: 0, bill: [] });
  });
});
