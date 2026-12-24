import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import { computePosTotals } from '../../pages/sales/lib/posTotals';
import { shadowBillTotals, shadowPrintedBill, __resetShadowForTests } from './shadow';
import * as shadow from './shadow';
import * as flag from './flag';
import * as realCore from './pkg/bookledger_core_wasm.js';

/** The check in real shops: counts only, no figure kept anywhere. */
const SHOP = '11111111-2222-3333-4444-555555555555';
const OPTS = { taxMode: 'EXCLUSIVE', discount: '' };
const SAME = [{ name: 'Rice', price: 100, quantity: 2, taxRate: 18 }];
const DIFFERENT = [{ name: 'Rice', clientName: 'Someone', price: 1.005, quantity: 1, taxRate: 0 }];

realCore.initSync({ module: readFileSync(fileURLToPath(new URL('./pkg/bookledger_core_wasm_bg.wasm', import.meta.url))) });

function memoryStorage() {
  const m = new Map();
  return { getItem: (k) => (m.has(k) ? m.get(k) : null), setItem: (k, v) => { m.set(k, String(v)); }, removeItem: (k) => { m.delete(k); }, _map: m };
}
const run = (cart, deps, opts = OPTS) => shadowBillTotals(SHOP, cart, opts, computePosTotals(cart, opts), { shopCheckOn: true, loadCore: () => realCore, ...deps });

let warn;
beforeEach(() => { __resetShadowForTests(); warn = vi.spyOn(console, 'warn').mockImplementation(() => {}); });
afterEach(() => { warn.mockRestore(); vi.unstubAllGlobals(); });

describe('the check in real shops', () => {
  it('is switched off in the code', async () => {
    expect(flag.SHOP_CHECK_ON).toBe(false);
    const loadCore = vi.fn(() => realCore);
    const storage = memoryStorage();
    expect(await shadowBillTotals(SHOP, SAME, OPTS, computePosTotals(SAME, OPTS), { storage, loadCore })).toEqual({ status: 'off' });
    expect(loadCore).not.toHaveBeenCalled();
    expect(storage._map.size).toBe(0);
  });

  it('on: counts a bill that agrees and one that does not, and keeps nothing else', async () => {
    const storage = memoryStorage();
    expect(await run(SAME, { storage })).toEqual({ status: 'same' });
    expect(await run(DIFFERENT, { storage })).toEqual({ status: 'different', cls: 'float-half-paisa' });
    expect([...storage._map.keys()]).toEqual([shadow.SHOP_STATS_KEY, 'bl.rustCheck.days']);
    // The day's counts: whole numbers under a shop, a day and a random id.
    const day = Object.values(JSON.parse(storage.getItem('bl.rustCheck.days'))[SHOP].days)[0];
    expect(day).toEqual({ key: expect.stringMatching(/^[0-9a-f-]{36}$/), bills: { same: 1, known_diff: 1, unknown_diff: 0, skipped: 0, failed: 0 }, edited: { same: 0, known_diff: 0, unknown_diff: 0, skipped: 0, failed: 0 } });
    const kept = JSON.parse(storage.getItem(shadow.SHOP_STATS_KEY));
    expect(Object.keys(kept).sort()).toEqual(['since', 'where']);
    expect(kept.where).toEqual({
      'pos-screen': { compared: 2, same: 1, different: 1, coreError: 0, failed: 0, skipped: {}, classes: { 'float-half-paisa': 1 } },
    });
    expect(shadow.shadowDifferences(storage)).toEqual([]);
    expect(warn).not.toHaveBeenCalled();
  });

  it('a core that fails says so once, with nothing of the bill', async () => {
    const storage = memoryStorage();
    const bad = { bill_totals: (json) => { throw new Error(json); } };
    expect(await run(SAME, { storage, loadCore: () => bad })).toEqual({ status: 'failed' });
    expect(JSON.stringify(warn.mock.calls)).not.toMatch(/qty_milli|1000000|Rice/);
    expect(JSON.parse(storage.getItem(shadow.SHOP_STATS_KEY)).where['pos-screen'].failed).toBe(1);
  });

  it('an empty bill, or a data-saving line, does not fetch the core', async () => {
    const loadCore = vi.fn(() => realCore);
    expect(await run([], { storage: memoryStorage(), loadCore })).toEqual({ status: 'empty' });
    vi.stubGlobal('navigator', { connection: { saveData: true } });
    expect(await run(SAME, { storage: memoryStorage(), loadCore })).toEqual({ status: 'off' });
    expect(loadCore).not.toHaveBeenCalled();
  });

  it('leaves the web\'s figures alone', async () => {
    const totals = computePosTotals(DIFFERENT, OPTS);
    const before = JSON.stringify(totals);
    await shadowBillTotals(SHOP, DIFFERENT, OPTS, totals, { storage: memoryStorage(), loadCore: () => realCore, shopCheckOn: true });
    expect(JSON.stringify(totals)).toBe(before);
  });

  it('is for the sales screen only, and the demo shop keeps its own switch', async () => {
    const storage = memoryStorage();
    expect(await shadowPrintedBill('receipt', SHOP, { lines: SAME }, {}, { storage, loadCore: () => realCore, shopCheckOn: true })).toEqual({ status: 'off' });
    expect(flag.shopCheckEnabled(flag.DEMO_TENANT_ID, true)).toBe(false);
    expect(flag.shopCheckEnabled(null, true)).toBe(false);
  });
});
