import React from 'react';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

/**
 * Stage 2: the core checks SAVED bills where the web prints them.
 *
 * Each print place hands the shadow (through ShadowProbe) the figures it has
 * already worked out for the page. Here ShadowProbe is replaced by a recorder,
 * the real pages are rendered with the repo's print fixtures
 * (components/invoice/legacyPrint.cases.js, the slip's snapshot), and what they
 * hand over is run through the REAL core (./pkg). Sample data is made up.
 */
const { probes } = vi.hoisted(() => ({ probes: [] }));
vi.mock('./ShadowProbe.jsx', () => ({ default: (props) => { probes.push(props); return null; } }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: '3d666d92-f5b4-44c3-a811-270557ad2fc6' }) }));
// The slip and the invoice portal themselves to document.body; here they render in place.
vi.mock('react-dom', async (importOriginal) => ({ ...(await importOriginal()), createPortal: (el) => el }));

globalThis.React = React;
const { default: POSReceipt } = await import('../../components/invoice/POSReceipt.jsx');
const { default: InvoiceTemplate } = await import('../../components/invoice/InvoiceTemplate.jsx');
const { default: CashBillPrint } = await import('../../pages/sales/components/CashBillPrint.jsx');
const { slipSnapshot } = await import('../../pages/sales/lib/slipSnapshot');
const { computePosTotals } = await import('../../pages/sales/lib/posTotals');
const { saleToInvoice } = await import('../saleToInvoice');
const { withSaleDiscount } = await import('../invoiceBillDiscount');
const { LEGACY_INVOICE, LEGACY_CLIENT, LEGACY_SHOPS, LEGACY_SALE } = await import('../../components/invoice/legacyPrint.cases');
const {
  DEMO_TENANT_ID, FLAG_KEY, RING_KEY, comparePrinted, shadowPrintedBill, shadowStats, CLASSES, __resetShadowForTests,
} = await import('./shadow');
const printShadow = await import('./printShadow');
const { shadowPrinted, receiptShadow } = printShadow;
const { runProbe } = await import('./probe');
const realCore = await import('./pkg/bookledger_core_wasm.js');

realCore.initSync({ module: readFileSync(fileURLToPath(new URL('./pkg/bookledger_core_wasm_bg.wasm', import.meta.url))) });

function memoryStorage(init = {}) {
  const m = new Map(Object.entries(init));
  return {
    getItem: (k) => (m.has(k) ? m.get(k) : null),
    setItem: (k, v) => { m.set(k, String(v)); },
    removeItem: (k) => { m.delete(k); },
  };
}

let warn;
beforeEach(() => {
  probes.length = 0;
  __resetShadowForTests();
  warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
});
afterEach(() => warn.mockRestore());

/** Renders `el`, takes the one probe it mounted, and runs its bill through the real core. */
function probeOf(el) {
  renderToStaticMarkup(el);
  expect(probes).toHaveLength(1);
  const p = probes[0];
  const built = p.build(printShadow);
  return { probe: p, built, res: comparePrinted(realCore, p.where, built.bill, built.printed) };
}

const saleRow = (extra = {}) => ({
  id: 'SAL-L1', tenant_id: DEMO_TENANT_ID, discount: 0, delivery_method: 'PICKUP',
  items: [{ name: 'Item one', quantity: 2, price: 250, taxRate: 18 }], ...extra,
});
const receipt = (invoice, biz, sale) => <POSReceipt bare invoice={invoice} businessProfile={biz} client={LEGACY_CLIENT} onClose={() => {}} shadowSale={sale} />;

describe('receipt (POSReceipt on a saved sale)', () => {
  it('hands over the figures it prints; a plain GST bill is the same as the core', () => {
    const { probe, built, res } = probeOf(receipt(LEGACY_SALE, LEGACY_SHOPS.registered, saleRow()));
    expect(probe).toMatchObject({ where: 'receipt', tenantId: DEMO_TENANT_ID, billId: 'SAL-L1' });
    // 2 x 250 at 18% EXCLUSIVE: taxable 500.00, CGST = SGST 45.00, TOTAL 590.00 (as printed)
    expect(built.printed).toEqual({ taxable: 50000, cgst: 4500, sgst: 4500, discount: 0, total: 59000 });
    expect(built.bill).toEqual({ taxMode: 'EXCLUSIVE', lines: [{ quantity: 2, price: 250, taxRate: 18 }], discount: 0 });
    expect(res.status).toBe('same');
  });

  it('the legacy fixtures, shop by shop', () => {
    const out = {};
    for (const [k, biz] of Object.entries(LEGACY_SHOPS)) {
      probes.length = 0;
      const { res } = probeOf(receipt(LEGACY_SALE, biz, saleRow()));
      out[k] = res.status === 'different' ? `${res.cls}: ${res.fields.join(',')}` : res.status;
    }
    // The fixture sale stores a total of 590 (2 x 250 + 18%) whatever the shop's
    // mode, so on the NONE and INCLUSIVE shops the printed total is not the lines'.
    expect(out).toEqual({
      registered: 'same',
      noGstin: 'same',
      taxModeNone: 'total-not-from-lines: total',
      // The GST halves now add up (odd paisa on CGST, splitGst): only the total.
      inclusiveSavedOther: 'total-not-from-lines: total',
    });
  });

  it('a bill discount the receipt is not told how to print (an invoice object, not saleToInvoice): still labelled', () => {
    // Saved bill: 500 - 50 off = 450 taxable + 81 GST = 531 stored.
    const sale = saleRow({ discount: 50 });
    const { res } = probeOf(receipt({ ...LEGACY_SALE, grand_total: 531, paid_amount: 531 }, LEGACY_SHOPS.registered, sale));
    expect(res.status).toBe('different');
    expect(res.fields.sort()).toEqual(['cgst', 'discount', 'sgst', 'taxable']);
    expect(res.cls).toBe('print-ignores-bill-discount');
    expect(CLASSES[res.cls].known).toBe(false);
  });

  // A saved sale with a bill discount, printed through saleToInvoice (the sales
  // list and /embed/receipt): the receipt prints the discount and GST after it,
  // and hands the shadow those printed figures.
  const discountedSale = (taxMode, flagged = true) => {
    const items = [
      { name: 'Item one', quantity: 1, price: 1320, taxRate: 5 },
      { name: 'Item two', quantity: 1, price: 35, taxRate: 5 },
      { name: 'Item three', quantity: 1, price: 85, taxRate: 18 },
    ];
    const t = computePosTotals(items, { taxMode, discount: '550' });
    const total = Math.round(t.total * 100) / 100;
    return saleRow({ items, discount: 550, gst_after_discount: flagged && taxMode !== 'NONE', totalAmount: total, paidAmount: total, status: 'COMPLETED' });
  };
  const shopFor = { EXCLUSIVE: LEGACY_SHOPS.registered, INCLUSIVE: { ...LEGACY_SHOPS.registered, tax_mode: 'INCLUSIVE' }, NONE: LEGACY_SHOPS.taxModeNone };

  it('a saved discounted bill, GST after the discount: hands over what it prints and is the same as the core', () => {
    const sale = discountedSale('EXCLUSIVE');
    const { built, res } = probeOf(receipt(saleToInvoice(sale), shopFor.EXCLUSIVE, sale));
    // Subtotal 1440.00, Discount 550.00, CGST 25.67, SGST 25.66, TOTAL 941.33
    expect(built.printed).toEqual({ subtotal: 144000, discount: 55000, cgst: 2567, sgst: 2566, total: 94133 });
    expect(built.bill).toMatchObject({ taxMode: 'EXCLUSIVE', discount: 550 });
    expect(res.status).toBe('same');
  });

  it('a saved discounted bill, INCLUSIVE and NONE: the same as the core', () => {
    for (const m of ['INCLUSIVE', 'NONE']) {
      probes.length = 0;
      const sale = discountedSale(m);
      const { built, res } = probeOf(receipt(saleToInvoice(sale), shopFor[m], sale));
      expect(built.printed.discount).toBe(55000);
      expect(built.printed.total).toBe(89000);
      expect(res.status, m).toBe('same');
    }
  });

  it('a saved discounted bill made before GST-after-discount is skipped with its reason', () => {
    const sale = discountedSale('EXCLUSIVE', false);
    const { built, res } = probeOf(receipt(saleToInvoice(sale), shopFor.EXCLUSIVE, sale));
    expect(built.bill).toEqual({ skip: 'gst-before-discount-rule' });
    expect(res).toEqual({ status: 'skipped', reason: 'gst-before-discount-rule' });
  });

  it('a GST of half a paisa: the receipt splits the rounded GST, odd paisa on CGST (as the server)', () => {
    // 1 x 100.10 at 5%: GST 5.005, the server's 5.01 = 2.51 + 2.50. The receipt
    // used to print 2.50 + 2.50 (each half rounded on its own); now 2.51 + 2.50.
    const sale = saleRow({ items: [{ quantity: 1, price: 100.1, taxRate: 5 }] });
    const inv = { ...LEGACY_SALE, grand_total: 105.11, items: [{ name: 'x', quantity: 1, rate: 100.1, taxRate: 5 }] };
    const { built, res } = probeOf(receipt(inv, LEGACY_SHOPS.registered, sale));
    expect(built.printed).toMatchObject({ cgst: 251, sgst: 250, total: 10511 });
    expect(res.status).toBe('same');
  });

  it('skips what the saved row cannot tell: a delivery fee, cess', () => {
    expect(receiptShadow(saleRow({ delivery_method: 'DELIVERY' }), {}).bill).toEqual({ skip: 'delivery-fee-not-stored' });
    expect(receiptShadow(saleRow({ items: [{ quantity: 1, price: 10, taxRate: 28, cess: 12 }] }), {}).bill).toEqual({ skip: 'cess' });
  });

  it('a receipt printed with no saved sale (settings preview, invoices list) mounts no probe', () => {
    renderToStaticMarkup(<POSReceipt bare invoice={LEGACY_SALE} businessProfile={LEGACY_SHOPS.registered} client={LEGACY_CLIENT} onClose={() => {}} />);
    expect(probes).toHaveLength(0);
  });
});

const fromSale = (extra = {}) => ({
  id: 'INV-s2', tenant_id: DEMO_TENANT_ID, invoice_number: 'INV-0002', sale_id: 's2', invoice_date: '2026-12-01',
  items: [
    { name: 'Item a', quantity: 3, price: 100 / 3, taxRate: 5 },
    { name: 'Item b', quantity: 1.5, price: 45.75, taxRate: 18 },
  ],
  grand_total: 186.98, paid_amount: 0, payment_status: 'UNPAID', ...extra,
});

describe('invoice (InvoiceTemplate on an invoice that follows a sale)', () => {
  const inv = (invoice, biz, theme = null) => <InvoiceTemplate previewMode invoice={invoice} businessProfile={biz} client={LEGACY_CLIENT} onClose={() => {}} themeOverride={theme} />;

  // 3 x 33.333333333333336 = 100.00 at 5% (5.00) + 1.5 x 46 = 69.00 at 18% (12.42): GST 17.42, total 186.42
  const even = (extra = {}) => fromSale({ items: [fromSale().items[0], { name: 'Item b', quantity: 1.5, price: 46, taxRate: 18 }], grand_total: 186.42, ...extra });

  it('classic layout: a packet price and a weighed line, the same as the core', () => {
    const { probe, built, res } = probeOf(inv(even(), LEGACY_SHOPS.registered));
    expect(probe).toMatchObject({ where: 'invoice', tenantId: DEMO_TENANT_ID, billId: 'INV-s2' });
    expect(built.bill.lines[0].price).toBeCloseTo(33.3333333, 6);
    expect(res.status).toBe('same');
  });

  it('a model layout also compares the GST per rate it prints', () => {
    const { built, res } = probeOf(inv(even(), LEGACY_SHOPS.registered, 'model-modern'));
    expect(Object.keys(built.printed).filter((k) => k.startsWith('rate:')).sort()).toEqual(['rate:1800:gst', 'rate:1800:taxable', 'rate:500:gst', 'rate:500:taxable']);
    expect(res.status).toBe('same');
  });

  it('an odd paisa of GST: the invoice prints 8.68 + 8.67 for 17.35 (it used to print 8.68 + 8.68)', () => {
    // 1.5 x 45.75 = 68.625 at 18% = 12.3525: GST 17.3525 -> 17.35; total 185.9775 -> 185.98
    const { built, res } = probeOf(inv(fromSale({ grand_total: 185.98 }), LEGACY_SHOPS.registered));
    expect(built.printed).toMatchObject({ cgst: 868, sgst: 867 });
    expect(res.status).toBe('same');
  });

  it('an invoice whose bill discount the screen was not given: shows as total-not-from-lines', () => {
    const { res } = probeOf(inv(even({ grand_total: 176.42 }), LEGACY_SHOPS.registered));
    expect(res).toMatchObject({ status: 'different', fields: ['total'], cls: 'total-not-from-lines' });
    // the GST halves add up now, so only the total differs
    probes.length = 0;
    const r2 = probeOf(inv(fromSale({ grand_total: 175.98 }), LEGACY_SHOPS.registered)).res;
    expect([r2.fields.sort(), r2.cls]).toEqual([['total'], 'total-not-from-lines']);
  });

  // The bill's discount copied on to its invoice (lib/invoiceBillDiscount), as
  // the Invoices page, the invoice screen and /embed/invoice now do.
  const discountedInvoice = (taxMode, flagged = true) => {
    const items = [
      { name: 'Item one', quantity: 1, price: 1320, taxRate: 5 },
      { name: 'Item two', quantity: 1, price: 35, taxRate: 5 },
      { name: 'Item three', quantity: 1, price: 85, taxRate: 18 },
    ];
    const t = computePosTotals(items, { taxMode, discount: '550' });
    const total = Math.round(t.total * 100) / 100;
    return withSaleDiscount(
      fromSale({ items, grand_total: total }),
      { id: 's2', discount: 550, gst_after_discount: flagged && taxMode !== 'NONE', delivery_method: 'PICKUP' },
    );
  };

  it('an invoice of a discounted bill (GST after the discount): prints the discount and is the same as the core', () => {
    for (const theme of [null, 'model-modern']) {
      probes.length = 0;
      const { built, res } = probeOf(inv(discountedInvoice('EXCLUSIVE'), LEGACY_SHOPS.registered, theme));
      // Subtotal 1440.00, Discount 550.00, CGST 25.67, SGST 25.66, TOTAL 941.33
      expect(built.printed, String(theme)).toMatchObject({ subtotal: 144000, discount: 55000, cgst: 2567, sgst: 2566, total: 94133 });
      expect(built.bill).toMatchObject({ taxMode: 'EXCLUSIVE', discount: 550 });
      expect(res.status, String(theme)).toBe('same');
    }
  });

  it('an invoice of a discounted bill made before GST-after-discount is skipped with its reason', () => {
    const { res } = probeOf(inv(discountedInvoice('EXCLUSIVE', false), LEGACY_SHOPS.registered));
    expect(res).toEqual({ status: 'skipped', reason: 'gst-before-discount-rule' });
  });

  it('an invoice of a discounted bill, every model and INCLUSIVE too: the same as the core, lines after the discount', () => {
    for (const m of ['EXCLUSIVE', 'INCLUSIVE']) {
      for (const theme of [null, 'model-classic', 'model-modern', 'model-bold', 'model-compact']) {
        probes.length = 0;
        const { built, res } = probeOf(inv(discountedInvoice(m), { ...LEGACY_SHOPS.registered, tax_mode: m }, theme));
        expect(res.status, `${m} ${theme}`).toBe('same');
        if (theme) {
          // the tax by rate it prints adds up to the GST it prints
          const rates = Object.entries(built.printed).filter(([k]) => /^rate:\d+:gst$/.test(k)).reduce((a, [, v]) => a + v, 0);
          expect(rates).toBe(built.printed.cgst + built.printed.sgst);
        }
      }
    }
  });

  it('many discounted bills through a model: the same as the core, or a tax-by-rate table trued up to add up (a known print choice)', () => {
    let seed = 11;
    const rnd = () => { seed = (seed * 1103515245 + 12345) % 2147483648; return seed / 2147483648; };
    const rates = [0, 5, 12, 18, 28];
    const seen = {};
    for (let n = 0; n < 600; n += 1) {
      const items = Array.from({ length: 1 + Math.floor(rnd() * 6) }, (_, i) => ({
        name: `L${i}`, quantity: 1 + Math.floor(rnd() * 4), price: Math.round(rnd() * 99999) / 100 + 0.01, taxRate: rates[Math.floor(rnd() * 5)],
      }));
      const m = rnd() < 0.5 ? 'EXCLUSIVE' : 'INCLUSIVE';
      const disc = Math.round(rnd() * items.reduce((a, l) => a + l.quantity * l.price, 0) * 0.6 * 100) / 100;
      const t = computePosTotals(items, { taxMode: m, discount: String(disc) });
      const invoice = withSaleDiscount(fromSale({ items, grand_total: Math.round(t.total * 100) / 100 }),
        { id: 's2', discount: disc, gst_after_discount: true, delivery_method: 'PICKUP' });
      probes.length = 0;
      const { built, res } = probeOf(inv(invoice, { ...LEGACY_SHOPS.registered, tax_mode: m }, 'model-modern'));
      const k = res.status === 'same' ? 'same' : res.cls;
      seen[k] = (seen[k] || 0) + 1;
      // (a float-half-paisa total is the stage 1 class: the stored total, not this fix)
      if (res.cls === 'print-rate-table-adds-up') {
        expect(res.fields.every((f) => f.startsWith('rate:')), JSON.stringify(res)).toBe(true);
        const rateGst = Object.entries(built.printed).filter(([f]) => /^rate:\d+:gst$/.test(f)).reduce((a, [, v]) => a + v, 0);
        expect(rateGst).toBe(built.printed.cgst + built.printed.sgst);
      }
    }
    // a float-half-paisa total (stage 1 class) can come with the rest; nothing unexplained
    expect(Object.keys(seen).filter((c) => !['same', 'print-rate-table-adds-up', 'float-half-paisa'].includes(c))).toEqual([]);
    expect(CLASSES['print-rate-table-adds-up'].known).toBe(true);
    expect(seen.same).toBeGreaterThan(300);
  }, 120000);

  it('the legacy fixture invoice: its stored taxable (11,035) is not its lines (12,035): unexplained', () => {
    const { res } = probeOf(inv({ ...LEGACY_INVOICE, tenant_id: DEMO_TENANT_ID }, LEGACY_SHOPS.registered));
    expect(res.status).toBe('different');
    expect(res.cls).toBe('unexplained');
    expect(res.fields).toContain('taxable');
  });

  it('skips a manual invoice and one with its own stored line figures', () => {
    let r = probeOf(inv(fromSale({ sale_id: null }), LEGACY_SHOPS.registered));
    expect(r.res).toEqual({ status: 'skipped', reason: 'invoice-not-from-a-bill' });
    probes.length = 0;
    r = probeOf(inv(fromSale({ items: [{ qty: 1, rate: 10, taxRate: 5, taxable: 10, cgst: 0.25, sgst: 0.25 }] }), LEGACY_SHOPS.registered));
    expect(r.res).toEqual({ status: 'skipped', reason: 'stored-line-figures' });
  });

  it('the customise page (editable) mounts no probe', () => {
    renderToStaticMarkup(<InvoiceTemplate previewMode editable invoice={fromSale()} businessProfile={LEGACY_SHOPS.registered} client={LEGACY_CLIENT} onClose={() => {}} />);
    expect(probes).toHaveLength(0);
  });
});

describe('pos (the slip printed right after a POS sale)', () => {
  // The snapshot as InvoiceBuilder builds it: the POS's own figures (computePosTotals).
  const slipFor = (cart, opts, extra = {}) => {
    const t = computePosTotals(cart, opts);
    return slipSnapshot({
      saleData: {
        id: 'SAL-P1', clientId: 'WALKIN', items: cart, tax: Math.round(t.tax * 100) / 100, discount: t.discountAmt,
        gstAfterDiscount: t.gstAfterDiscount, totalAmount: t.total, paidAmount: t.total, paymentMethod: 'CASH',
        fulfillmentType: opts.deliveryFee ? 'DELIVERY' : 'PICKUP', deliveryFee: opts.deliveryFee || 0, serviceCharge: t.serviceChargeAmt, ...extra,
      },
      taxMode: opts.taxMode,
    });
  };
  const slip = (sale) => <CashBillPrint sale={sale} business={{ name: 'Shop' }} onClose={() => {}} />;
  // The slip names document.body for its portal (mocked above to render in place).
  beforeEach(() => { globalThis.document = { body: {} }; });
  afterEach(() => { delete globalThis.document; });

  it('a packet price, a discount and a delivery fee: the same as the core', () => {
    const cart = [{ name: 'Pack', quantity: 6, price: 100 / 3, taxRate: 5 }, { name: 'Loose', quantity: 1.25, price: 41, taxRate: 0 }];
    const { probe, built, res } = probeOf(slip(slipFor(cart, { taxMode: 'EXCLUSIVE', discount: '20', deliveryFee: 30 })));
    expect(probe).toMatchObject({ where: 'pos', tenantId: DEMO_TENANT_ID, billId: 'SAL-P1' });
    expect(built.printed).toMatchObject({ discount: 2000, delivery: 3000 });
    expect(res.status).toBe('same');
  });

  it('a service charge: the slip keeps only its rounded amount, so it is skipped with that reason', () => {
    const cart = [{ name: 'Dish', quantity: 1, price: 250, taxRate: 5 }];
    const { res } = probeOf(slip(slipFor(cart, { taxMode: 'INCLUSIVE', discount: '', serviceChargePct: 10 })));
    expect(res).toEqual({ status: 'skipped', reason: 'slip-service-charge-amount-only' });
  });

  it('the settings preview (previewMode) mounts no probe', () => {
    renderToStaticMarkup(<CashBillPrint sale={slipFor([{ quantity: 1, price: 10, taxRate: 0 }], { taxMode: 'NONE' })} business={{}} previewMode onClose={() => {}} />);
    expect(probes).toHaveLength(0);
  });
});

describe('the switch and the counts', () => {
  const built = { bill: { taxMode: 'EXCLUSIVE', lines: [{ quantity: 2, price: 250, taxRate: 18 }], discount: 0 }, printed: { total: 59000 } };

  it('off: build is never called and the core never loaded (the phone embed has no flag)', async () => {
    const build = vi.fn(() => built);
    expect(await shadowPrinted('receipt', DEMO_TENANT_ID, build)).toEqual({ status: 'off' }); // node: no localStorage
    expect(await shadowPrinted('receipt', 'another-shop', build)).toEqual({ status: 'off' });
    expect(build).not.toHaveBeenCalled();
    const loadCore = vi.fn();
    expect(await shadowPrintedBill('receipt', DEMO_TENANT_ID, built.bill, built.printed, { storage: memoryStorage(), loadCore })).toEqual({ status: 'off' });
    expect(loadCore).not.toHaveBeenCalled();
  });

  it('the probe: off loads nothing and builds nothing; on hands the bill to the shadow', async () => {
    const build = vi.fn(() => built);
    const load = vi.fn(async () => printShadow);
    expect(await runProbe('receipt', DEMO_TENANT_ID, build, 'b1', load)).toEqual({ status: 'off' }); // node: no localStorage = off
    expect(load).not.toHaveBeenCalled();
    expect(build).not.toHaveBeenCalled();
    globalThis.localStorage = memoryStorage({ [FLAG_KEY]: '1' });
    try {
      expect(await runProbe('receipt', 'another-shop', build, 'b1', load)).toEqual({ status: 'off' });
      expect(load).not.toHaveBeenCalled();
      const fakePs = { shadowPrinted: vi.fn((w, t, b, id) => Promise.resolve({ status: 'seen', w, t, id, built: b() })) };
      const r = await runProbe('receipt', DEMO_TENANT_ID, (ps) => { expect(ps).toBe(fakePs); return built; }, 'b1', async () => fakePs);
      expect(r).toMatchObject({ status: 'seen', w: 'receipt', t: DEMO_TENANT_ID, id: 'b1', built });
      expect(await runProbe('receipt', DEMO_TENANT_ID, build, 'b1', () => Promise.reject(new Error('offline')))).toEqual({ status: 'failed' });
    } finally {
      delete globalThis.localStorage;
    }
  });

  it('on: every outcome is counted per place, skips with their reason, differences labelled', async () => {
    const storage = memoryStorage({ [FLAG_KEY]: '1' });
    const loadCore = vi.fn(() => realCore);
    const run = (where, b, p, id) => shadowPrintedBill(where, DEMO_TENANT_ID, b, p, { storage, loadCore, billId: id });
    expect((await run('receipt', built.bill, built.printed, 1)).status).toBe('same');
    expect((await run('receipt', built.bill, built.printed, 1)).status).toBe('unchanged'); // a re-render
    expect((await run('receipt', { skip: 'delivery-fee-not-stored' }, {}, 2)).status).toBe('skipped');
    expect((await run('invoice', built.bill, { total: 58000 }, 3)).status).toBe('different');
    const st = shadowStats(storage);
    expect(st.where.receipt).toMatchObject({ compared: 1, same: 1, different: 0, skipped: { 'delivery-fee-not-stored': 1 } });
    expect(st.where.invoice).toMatchObject({ compared: 1, different: 1, classes: { 'total-not-from-lines': 1 } });
    const ring = JSON.parse(storage.getItem(RING_KEY));
    expect(ring).toHaveLength(1);
    expect(ring[0]).toMatchObject({ where: 'invoice', cls: 'total-not-from-lines', known: false, fields: ['total'] });
    // two comparisons, two loads (the test loader is not cached); the skip loaded nothing
    expect(loadCore).toHaveBeenCalledTimes(2);
  });
});
