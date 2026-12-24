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

  it('skips only what the core cannot take exactly', () => {
    expect(toCoreReturn(SALE, [], 'EXCLUSIVE')).toEqual({ skip: 'empty' });
    expect(toCoreReturn(SALE, [{ ...BACK[0], quantity: 0.0000005 }], 'EXCLUSIVE')).toEqual({ skip: 'quantity' });
    expect(toCoreReturn(SALE, [{ ...BACK[0], quantity: 0.0005 }], 'EXCLUSIVE').ret.back[0].qty_micro).toBe(500);
    // A bill made before the rule: units x rate, its lines are not needed.
    expect(toCoreReturn({ ...SALE, gst_after_discount: false }, BACK, 'EXCLUSIVE').ret).toMatchObject({ after_discount: false, bill_discount_paise: 0, bill: [] });
  });
});
