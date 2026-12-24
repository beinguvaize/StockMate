import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import { computePosTotals } from '../../pages/sales/lib/posTotals';
import {
  DEMO_TENANT_ID, FLAG_KEY, RING_KEY, RING_MAX,
  shadowEnabled, shadowBillTotals, shadowDifferences, recordDifference, toCoreBill, compareBill,
  __resetShadowForTests,
} from './shadow';
import * as realCore from './pkg/bookledger_core_wasm.js';

const OTHER_SHOP = '11111111-2222-3333-4444-555555555555';

function memoryStorage(init = {}) {
  const m = new Map(Object.entries(init));
  return {
    getItem: (k) => (m.has(k) ? m.get(k) : null),
    setItem: (k, v) => { m.set(k, String(v)); },
    removeItem: (k) => { m.delete(k); },
    _map: m,
  };
}

const CART = [{ name: 'A customer-facing name', price: 100, quantity: 2, taxRate: 18 }];
const OPTS = { taxMode: 'EXCLUSIVE', discount: '10' };

let warn;
beforeEach(() => {
  __resetShadowForTests();
  warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
});
afterEach(() => warn.mockRestore());

describe('the switch', () => {
  it('is off for every other shop, flag or not', () => {
    expect(shadowEnabled(OTHER_SHOP, memoryStorage({ [FLAG_KEY]: '1' }))).toBe(false);
    expect(shadowEnabled(null, memoryStorage({ [FLAG_KEY]: '1' }))).toBe(false);
    expect(shadowEnabled(undefined, memoryStorage({ [FLAG_KEY]: '1' }))).toBe(false);
  });

  it('is off for the demo shop without the flag, or with any other value', () => {
    expect(shadowEnabled(DEMO_TENANT_ID, memoryStorage())).toBe(false);
    expect(shadowEnabled(DEMO_TENANT_ID, memoryStorage({ [FLAG_KEY]: 'true' }))).toBe(false);
    expect(shadowEnabled(DEMO_TENANT_ID, memoryStorage({ [FLAG_KEY]: '0' }))).toBe(false);
    expect(shadowEnabled(DEMO_TENANT_ID, null)).toBe(false);
  });

  it('is on only for the demo shop with the flag set to 1', () => {
    expect(shadowEnabled(DEMO_TENANT_ID, memoryStorage({ [FLAG_KEY]: '1' }))).toBe(true);
  });

  it('a storage that throws reads as off', () => {
    const bad = { getItem: () => { throw new Error('blocked'); } };
    expect(shadowEnabled(DEMO_TENANT_ID, bad)).toBe(false);
  });

  it('when off, the core is never loaded', async () => {
    const loadCore = vi.fn();
    const t = computePosTotals(CART, OPTS);
    expect(await shadowBillTotals(OTHER_SHOP, CART, OPTS, t, { storage: memoryStorage({ [FLAG_KEY]: '1' }), loadCore })).toEqual({ status: 'off' });
    expect(await shadowBillTotals(DEMO_TENANT_ID, CART, OPTS, t, { storage: memoryStorage(), loadCore })).toEqual({ status: 'off' });
    expect(loadCore).not.toHaveBeenCalled();
  });
});

describe('a shadow failure never reaches the caller', () => {
  const on = () => memoryStorage({ [FLAG_KEY]: '1' });

  it('a core that fails to load: resolves, logs once, stays off after', async () => {
    const loadCore = vi.fn(() => Promise.reject(new Error('no wasm')));
    const t = computePosTotals(CART, OPTS);
    const before = JSON.stringify(t);
    const storage = on();
    await expect(shadowBillTotals(DEMO_TENANT_ID, CART, OPTS, t, { storage, loadCore })).resolves.toEqual({ status: 'failed' });
    await expect(shadowBillTotals(DEMO_TENANT_ID, [...CART, ...CART], OPTS, t, { storage, loadCore })).resolves.toEqual({ status: 'off' });
    expect(loadCore).toHaveBeenCalledTimes(1);
    expect(warn).toHaveBeenCalledTimes(1);
    expect(JSON.stringify(t)).toBe(before);
  });

  it('a loader that throws synchronously, a core that throws, a core that answers nonsense', async () => {
    const t = computePosTotals(CART, OPTS);
    const throwsNow = () => { throw new Error('sync'); };
    await expect(shadowBillTotals(DEMO_TENANT_ID, CART, OPTS, t, { storage: on(), loadCore: throwsNow })).resolves.toEqual({ status: 'failed' });
    __resetShadowForTests();
    const explodes = { bill_totals: () => { throw new Error('boom'); } };
    await expect(shadowBillTotals(DEMO_TENANT_ID, CART, OPTS, t, { storage: on(), loadCore: () => explodes })).resolves.toEqual({ status: 'failed' });
    __resetShadowForTests();
    const nonsense = { bill_totals: () => 'not json' };
    await expect(shadowBillTotals(DEMO_TENANT_ID, CART, OPTS, t, { storage: on(), loadCore: () => nonsense })).resolves.toEqual({ status: 'failed' });
  });

  it('garbage from the caller is not an error for the caller', async () => {
    const core = { bill_totals: () => '{"ok":false,"error":{"code":"BAD_INPUT","message":"x"}}' };
    for (const [cart, opts, t] of [[null, null, null], [[{ price: 'abc', quantity: {} }], {}, {}], [[{ price: 1, quantity: 1 }], { taxMode: 'WEIRD' }, undefined]]) {
      __resetShadowForTests();
      const res = await shadowBillTotals(DEMO_TENANT_ID, cart, opts, t, { storage: on(), loadCore: () => core });
      expect(['skipped', 'failed', 'core-error']).toContain(res.status);
    }
  });

  it('a storage that refuses writes still keeps the difference in memory', () => {
    const full = { getItem: () => null, setItem: () => { throw new Error('quota'); } };
    expect(() => recordDifference({ fields: ['total'] }, full)).not.toThrow();
    expect(shadowDifferences(full)).toEqual([{ fields: ['total'] }]);
  });
});

describe('with the real core', () => {
  const wasm = readFileSync(fileURLToPath(new URL('./pkg/bookledger_core_wasm_bg.wasm', import.meta.url)));
  realCore.initSync({ module: wasm });
  const loadCore = () => realCore;

  it('the same bill records nothing', async () => {
    const storage = memoryStorage({ [FLAG_KEY]: '1' });
    const res = await shadowBillTotals(DEMO_TENANT_ID, CART, OPTS, computePosTotals(CART, OPTS), { storage, loadCore });
    expect(res.status).toBe('same');
    expect(storage.getItem(RING_KEY)).toBeNull();
    expect(warn).not.toHaveBeenCalled();
  });

  it('a difference is recorded once, with numbers only, and the ring keeps 50', async () => {
    const storage = memoryStorage({ [FLAG_KEY]: '1' });
    const cart = [{ name: 'Someone', clientName: 'Someone else', price: 1.005, quantity: 1, taxRate: 0 }];
    const opts = { taxMode: 'EXCLUSIVE', discount: '' };
    const res = await shadowBillTotals(DEMO_TENANT_ID, cart, opts, computePosTotals(cart, opts), { storage, loadCore });
    expect(res.status).toBe('different');
    // The same bill again (a re-render) is not compared or recorded twice.
    expect((await shadowBillTotals(DEMO_TENANT_ID, cart, opts, computePosTotals(cart, opts), { storage, loadCore })).status).toBe('unchanged');
    const saved = JSON.parse(storage.getItem(RING_KEY));
    expect(saved).toHaveLength(1);
    expect(saved[0]).toMatchObject({ fields: ['subtotal', 'total', 'taxable'], web: { total: 100 }, core: { total: 101 } });
    expect(JSON.stringify(saved[0])).not.toMatch(/Someone/);
    expect(Object.keys(saved[0]).sort()).toEqual(['appVersion', 'at', 'cls', 'core', 'fields', 'input', 'known', 'web', 'where']);
    expect(saved[0]).toMatchObject({ where: 'pos-screen', cls: 'float-half-paisa', known: true });
    expect(warn).toHaveBeenCalledTimes(1);
    for (let i = 0; i < RING_MAX + 5; i++) recordDifference({ n: i }, storage);
    const ring = JSON.parse(storage.getItem(RING_KEY));
    expect(ring).toHaveLength(RING_MAX);
    expect(ring[RING_MAX - 1]).toEqual({ n: RING_MAX + 4 });
  });
});

describe('mapping the web bill', () => {
  it('skips only what the core cannot take exactly', () => {
    expect(toCoreBill([], { taxMode: 'EXCLUSIVE' })).toEqual({ skip: 'empty' });
    expect(toCoreBill([{ price: 1, quantity: 0.0005, taxRate: 0 }], {})).toEqual({ skip: 'quantity' });
    // A price whose shortest text is in exponent form is not what the server stores as a rate.
    expect(toCoreBill([{ price: 1e-7, quantity: 1, taxRate: 0 }], {})).toEqual({ skip: 'price' });
    expect(toCoreBill([{ price: 123456789.123456, quantity: 1, taxRate: 0 }], {})).toEqual({ skip: 'price' });
    expect(toCoreBill(CART, { taxMode: 'EXCLUSIVE', deliveryFee: 1e-7 })).toEqual({ skip: 'delivery-fee' });
    expect(toCoreBill(CART, { taxMode: 'EXCLUSIVE', deliveryFee: -5 })).toEqual({ skip: 'delivery-fee' });
    expect(toCoreBill(CART, { taxMode: 'EXCLUSIVE', serviceChargePct: 7.125 })).toEqual({ skip: 'service-charge' });
    expect(toCoreBill(CART, { taxMode: 'EXCLUSIVE', serviceChargePct: 150 })).toEqual({ skip: 'service-charge' });
  });

  it('stage 2: packet prices, a delivery fee and a service charge are mapped, not skipped', () => {
    // ₹100 a packet of 3: the price the server stores is the double's shortest text.
    expect(toCoreBill([{ price: 100 / 3, quantity: 3, taxRate: 5 }], {}).bill.lines[0])
      .toEqual({ qty_milli: 3000, price: '33.333333333333336', line_discount_paise: 0, gst_bp: 500 });
    const b = toCoreBill(CART, { taxMode: 'EXCLUSIVE', deliveryFee: 30, serviceChargePct: 7.5 }).bill;
    expect(b).toMatchObject({ delivery_fee: '30', service_charge_bp: 750 });
    // A bill stage 1 took is sent exactly as before (no new keys).
    expect(Object.keys(toCoreBill(CART, OPTS).bill).sort()).toEqual(['bill_discount_paise', 'lines', 'tax_mode']);
  });

  it('a price a hair off a short one goes as the server stores it, not rounded to 4 decimals', () => {
    expect(toCoreBill([{ price: 67.94500000000001, quantity: 12, taxRate: 28 }], {}).bill.lines[0])
      .toEqual({ qty_milli: 12000, price: '67.94500000000001', line_discount_paise: 0, gst_bp: 2800 });
    expect(toCoreBill([{ price: 67.945, quantity: 12, taxRate: 28 }], {}).bill.lines[0]).toMatchObject({ price_e4: 679450 });
  });

  it('turns rupees, quantities and rates into the core integers', () => {
    expect(toCoreBill([{ price: 0.335, quantity: 1.25, taxRate: 12 }], { taxMode: 'INCLUSIVE', discount: '10.005' })).toEqual({
      bill: { tax_mode: 'INCLUSIVE', bill_discount_paise: 1001, lines: [{ qty_milli: 1250, price_e4: 3350, line_discount_paise: 0, gst_bp: 1200 }] },
    });
    expect(toCoreBill(CART, { taxMode: 'NONE', discount: '-5' }).bill.bill_discount_paise).toBe(0);
  });

  it('compareBill reads the core reply as paise', () => {
    const core = { bill_totals: () => JSON.stringify({ ok: true, totals: { subtotal: '20000', discount: '1000', taxable: '19000', gst: '3420', cgst: '1710', sgst: '1710', total: '22420', shares: ['1000'], rate_e4: ['1000000'] } }) };
    expect(compareBill(core, CART, OPTS, computePosTotals(CART, OPTS)).status).toBe('same');
  });
});
