import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll, beforeEach, afterEach, vi } from 'vitest';
import { computePosTotals, totalsRows } from '../../pages/sales/lib/posTotals';
import { resolvePaid } from '../../pages/sales/lib/posPayment';
import { saleSignature } from '../../pages/sales/lib/saleSaveOutcome';
import { formatCurrency } from '../utils';
import { DEMO_TENANT_ID, DRIVE_FLAG_KEY, FLAG_KEY, driveEnabled } from './flag';
import { driveBill, noteDrive, FALLBACK_REASONS, DRIVE_WHERE } from './drive';
import { shadowStats, shadowDifferences, CLASSES, __resetShadowForTests } from './shadow';
import { summarise, reportText } from './report';
import { rng, genBill, genStage2 } from './genBills';
import * as core from './pkg/bookledger_core_wasm.js';

/**
 * Stage 3a: the core drives what the POS bill pane SHOWS. Over the stage 1
 * and stage 2 generated bills (the 1 paisa classes included):
 *   - the screen prints the very same text with the drive on and off;
 *   - the save's payload is byte-identical with the drive on and off;
 *   - every bill where the core and the web differ falls back to the web's
 *     figure, with a known class.
 */

beforeAll(() => {
  const wasm = readFileSync(fileURLToPath(new URL('./pkg/bookledger_core_wasm_bg.wasm', import.meta.url)));
  core.initSync({ module: wasm });
});

const OTHER_SHOP = '11111111-2222-3333-4444-555555555555';
function memoryStorage(init = {}) {
  const m = new Map(Object.entries(init));
  return {
    getItem: (k) => (m.has(k) ? m.get(k) : null),
    setItem: (k, v) => { m.set(k, String(v)); },
    removeItem: (k) => { m.delete(k); },
  };
}

/**
 * The money part of what InvoiceBuilder.handleCompleteSale hands to the save,
 * built from posTotals' figures exactly as it does (saleData), plus its
 * signature. The drive is given the same objects in between; if it changed
 * one of them by a bit, these bytes would change.
 */
function payloadBytes(cart, opts, totals, { amountReceived = '', method = 'CASH' } = {}) {
  const { tax, taxableAmount, serviceChargeAmt, discountAmt, total } = totals;
  const { paid, status, tendered } = resolvePaid(amountReceived, total, method === 'CREDIT');
  const saleData = {
    id: null, clientId: 'WALKIN', amountReceived: tendered, items: cart,
    totalAmount: total, subtotal: taxableAmount, tax: Math.round(tax * 100) / 100, tax_mode: opts.taxMode,
    paidAmount: paid, paymentMethod: method, status, fulfillmentType: opts.deliveryFee ? 'DELIVERY' : 'PICKUP',
    deliveryFee: parseFloat(opts.deliveryFee) || 0, discount: discountAmt,
    gstAfterDiscount: totals.gstAfterDiscount === true, serviceCharge: serviceChargeAmt, date: null,
  };
  return JSON.stringify(saleData) + '|' + saleSignature(saleData);
}

/** What the bill pane prints: each row's text and the total's text. */
const screenText = (rows, total) => JSON.stringify([rows.map((r) => [r.key, r.label, r.sign || '', formatCurrency(r.amount)]), formatCurrency(total)]);

function oneBill(bill, interstate) {
  const opts = {
    taxMode: bill.taxMode, discount: bill.discount,
    deliveryFee: bill.deliveryFee || 0, serviceChargePct: bill.serviceChargePct || 0,
  };
  const totals = computePosTotals(bill.cart, opts);
  const rows = totalsRows(totals, { taxMode: bill.taxMode, interstate });
  // Blank (paid in full, the common case) or a typed round-up tender.
  const amountReceived = bill.cart.length % 2 ? '' : String(Math.ceil(totals.total / 100) * 100);
  // Drive OFF: nothing runs; the payload and the screen are posTotals'.
  const offPayload = payloadBytes(bill.cart, opts, totals, { amountReceived });
  const offScreen = screenText(rows, totals.total);
  const totalsBefore = JSON.stringify(totals);
  const rowsBefore = JSON.stringify(rows);
  const cartBefore = JSON.stringify(bill.cart);
  // Drive ON.
  const d = driveBill(core, bill.cart, opts, totals, rows);
  const onPayload = payloadBytes(bill.cart, opts, totals, { amountReceived });
  return { d, offPayload, onPayload, offScreen, onScreen: screenText(d.rows, d.total), totals, rows, totalsBefore, rowsBefore, cartBefore };
}

function runSet(gen, seed, n) {
  const r = rng(seed);
  const tally = { bills: 0, driven: 0, fellBack: 0, reasons: {}, classes: {}, payloadSame: 0, screenSame: 0, negZero: 0 };
  for (let k = 0; k < n; k++) {
    const bill = gen(r);
    for (const interstate of [false, true]) {
      const o = oneBill(bill, interstate);
      tally.bills += 1;
      // Nothing the save reads was touched.
      expect(JSON.stringify(o.totals)).toBe(o.totalsBefore);
      expect(JSON.stringify(o.rows)).toBe(o.rowsBefore);
      expect(JSON.stringify(bill.cart)).toBe(o.cartBefore);
      if (o.onPayload === o.offPayload) tally.payloadSame += 1;
      if (o.onScreen === o.offScreen) tally.screenSame += 1;
      // The screen never prints a minus zero (formatCurrency, lib/utils noNegZero).
      if (o.offScreen.includes('-0.00') || o.onScreen.includes('-0.00')) tally.negZero += 1;
      if (o.d.source === 'core') {
        tally.driven += 1;
        expect(o.d.rows).not.toBe(o.rows); // new objects from the core
      } else {
        tally.fellBack += 1;
        tally.reasons[o.d.reason] = (tally.reasons[o.d.reason] || 0) + 1;
        expect(o.d.rows).toBe(o.rows); // exactly the JS rows
        expect(o.d.total).toBe(o.totals.total);
        expect(FALLBACK_REASONS[o.d.reason]).toBeTruthy();
        if (o.d.diff) {
          const c = o.d.diff.cls;
          tally.classes[c] = (tally.classes[c] || 0) + 1;
          expect([c, CLASSES[c]?.known]).toEqual([c, true]);
        }
      }
    }
  }
  return tally;
}

describe('stage 3a: the switch', () => {
  it('is off for every other shop and without the drive flag; the shadow flag does not turn it on', () => {
    expect(driveEnabled(OTHER_SHOP, memoryStorage({ [DRIVE_FLAG_KEY]: '1' }))).toBe(false);
    expect(driveEnabled(DEMO_TENANT_ID, memoryStorage())).toBe(false);
    expect(driveEnabled(DEMO_TENANT_ID, memoryStorage({ [FLAG_KEY]: '1' }))).toBe(false);
    expect(driveEnabled(DEMO_TENANT_ID, memoryStorage({ [DRIVE_FLAG_KEY]: 'true' }))).toBe(false);
    expect(driveEnabled(DEMO_TENANT_ID, { getItem: () => { throw new Error('blocked'); } })).toBe(false);
    expect(driveEnabled(DEMO_TENANT_ID, memoryStorage({ [DRIVE_FLAG_KEY]: '1' }))).toBe(true);
  });
});

describe('stage 3a: generated bills, drive on vs off', () => {
  let warn;
  beforeEach(() => { warn = vi.spyOn(console, 'warn').mockImplementation(() => {}); });
  afterEach(() => warn.mockRestore());

  it('stage 1 bills (5000 x local/other state): payload and screen identical; every difference falls back, known', () => {
    const t = runSet(genBill, 20261213, 5000);
    process.stderr.write(`\n[drive stage1] ${JSON.stringify(t)}\n`);
    expect(t.payloadSame).toBe(t.bills);
    expect(t.screenSame).toBe(t.bills);
    expect(t.driven + t.fellBack).toBe(t.bills);
    expect(t.classes['float-half-paisa']).toBeGreaterThan(0);
    expect(t.classes['none-subpaisa-discount']).toBeGreaterThan(0);
    expect(t.driven).toBeGreaterThan(t.bills * 0.9);
    expect(t.reasons['core-error'] || 0).toBe(0);
    expect(t.reasons.failed || 0).toBe(0);
    // "-0.00" on a fully discounted bill made 408 of these bills fall back as
    // shown-text-differs (412 before the formatter fix). What remains is a
    // NONE bill whose total is an exact half paisa (e.g. 1292.185): toFixed
    // and the screen's toLocaleString round it apart. Not a minus zero.
    expect(t.negZero).toBe(0);
    expect(t.reasons['shown-text-differs'] || 0).toBe(4);
  }, 120_000); // slow build machines: thousands of bills

  it('stage 2 bills (3000 x 2: packet prices, delivery fee, service charge): payload and screen identical', () => {
    const t = runSet(genStage2, 20261214, 3000);
    process.stderr.write(`[drive stage2] ${JSON.stringify(t)}\n`);
    expect(t.payloadSame).toBe(t.bills);
    expect(t.screenSame).toBe(t.bills);
    // The kinds stage 1 never compared are not driven.
    expect(t.reasons['long-decimal-price']).toBeGreaterThan(0);
    expect(t.reasons['delivery-fee']).toBeGreaterThan(0);
    expect(t.reasons['service-charge']).toBeGreaterThan(0);
    expect(t.reasons.failed || 0).toBe(0);
    // 18 fell back for "-0.00" before the formatter fix; none now.
    expect(t.negZero).toBe(0);
    expect(t.reasons['shown-text-differs'] || 0).toBe(0);
  }, 120_000); // slow build machines: thousands of bills

  it('the three known 1 paisa classes fall back to the web figure', () => {
    const cases = [
      [{ cart: [{ price: 1.005, quantity: 1, taxRate: 0 }], taxMode: 'EXCLUSIVE', discount: '' }, 'float-half-paisa'],
      [{ cart: [{ price: 491.9, quantity: 3, taxRate: 5 }, { price: 490, quantity: 2, taxRate: 5 }], taxMode: 'EXCLUSIVE', discount: '' }, 'float-half-paisa'],
      [{ cart: [{ price: 1.007, quantity: 1, taxRate: 0 }], taxMode: 'NONE', discount: '0.003' }, 'none-subpaisa-discount'],
      [{ cart: [{ price: 0.025, quantity: 1, taxRate: 0 }], taxMode: 'INCLUSIVE', discount: '0.03' }, 'whole-bill-discount-half-paisa'],
    ];
    for (const [bill, cls] of cases) {
      const o = oneBill(bill, false);
      expect([cls, o.d.source, o.d.reason, o.d.diff?.cls]).toEqual([cls, 'js', 'differs', cls]);
      expect(o.onScreen).toBe(o.offScreen);
      expect(o.onPayload).toBe(o.offPayload);
    }
  });

  it('a plain bill is driven by the core, and prints the same', () => {
    const o = oneBill({ cart: [{ price: 285, quantity: 2, taxRate: 5 }, { price: 140, quantity: 1, taxRate: 18 }], taxMode: 'INCLUSIVE', discount: '10' }, false);
    expect(o.d.source).toBe('core');
    expect(o.d.rows.map((r) => r.key)).toEqual(['items', 'discount', 'taxable', 'cgst', 'sgst']);
    expect(o.onScreen).toBe(o.offScreen);
  });

  it('no core, a core that throws, or an old GST rule: the JS figures, unchanged', () => {
    const cart = [{ price: 100, quantity: 2, taxRate: 18 }];
    const opts = { taxMode: 'EXCLUSIVE', discount: '' };
    const totals = computePosTotals(cart, opts);
    const rows = totalsRows(totals, opts);
    expect(driveBill(null, cart, opts, totals, rows)).toMatchObject({ source: 'js', reason: 'core-failed', rows, total: totals.total });
    const boom = { bill_totals: () => { throw new Error('boom'); } };
    expect(driveBill(boom, cart, opts, totals, rows)).toMatchObject({ source: 'js', reason: 'failed', rows, total: totals.total });
    const refuse = { bill_totals: () => JSON.stringify({ ok: false, error: 'no' }) };
    expect(driveBill(refuse, cart, opts, totals, rows)).toMatchObject({ source: 'js', reason: 'core-error' });
    const old = { ...totals, gstAfterDiscount: false };
    expect(driveBill(core, cart, opts, old, rows)).toMatchObject({ source: 'js', reason: 'gst-before-discount' });
    expect(driveBill(core, cart, opts, totals, [...rows, { key: 'tip', label: 'Tip', amount: 1 }])).toMatchObject({ source: 'js', reason: 'row-not-covered' });
  });
});

describe('stage 3a: the record and the diagnostics row', () => {
  let warn;
  beforeEach(() => { __resetShadowForTests(); warn = vi.spyOn(console, 'warn').mockImplementation(() => {}); });
  afterEach(() => warn.mockRestore());

  it('counts driven and fell-back bills with reasons, and records a difference in the shared list', () => {
    const storage = memoryStorage();
    noteDrive({ source: 'core' }, {}, storage);
    noteDrive({ source: 'core' }, {}, storage);
    noteDrive({ source: 'js', reason: 'delivery-fee' }, {}, storage);
    const o = oneBill({ cart: [{ price: 1.005, quantity: 1, taxRate: 0 }], taxMode: 'EXCLUSIVE', discount: '' }, false);
    noteDrive(o.d, { lines: [] }, storage);
    expect(shadowStats(storage).drive).toEqual({ driven: 2, fellBack: 2, reasons: { 'delivery-fee': 1, differs: 1 } });
    const diffs = shadowDifferences(storage);
    expect(diffs.at(-1)).toMatchObject({ where: DRIVE_WHERE, cls: 'float-half-paisa', known: true });
    const s = summarise(shadowStats(storage), diffs);
    expect(s.drive.driven).toBe(2);
    expect(s.drive.fellBack).toBe(2);
    expect(s.rows.map((r) => r.where)).not.toContain(DRIVE_WHERE); // not a "place" row
    const text = reportText(shadowStats(storage), diffs, { now: 'x' });
    expect(text).toContain('Drive (stage 3a, POS screen): driven by core 2, fell back to web 2.');
    expect(text).toContain('fell back: delivery-fee 1.');
  });
});
