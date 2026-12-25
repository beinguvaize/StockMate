import React from 'react';
import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

/**
 * Nothing a customer sees changes: with the Rust core shadow wired in (the
 * REAL ShadowProbe) and the switch OFF and ON, the receipt and the invoice
 * print byte for byte what they printed before stage 2 — the fixture
 * components/invoice/__fixtures__/legacyPrint.json, rendered from the old
 * components — and the POS slip prints the same with the switch on or off.
 */
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: '3d666d92-f5b4-44c3-a811-270557ad2fc6' }) }));
vi.mock('react-dom', async (importOriginal) => ({ ...(await importOriginal()), createPortal: (el) => el }));

globalThis.React = React;
const fixtures = (await import('../../components/invoice/__fixtures__/legacyPrint.json')).default;
const { LEGACY_INVOICE, LEGACY_CLIENT, LEGACY_SHOPS, LEGACY_SALE } = await import('../../components/invoice/legacyPrint.cases');
const { default: POSReceipt } = await import('../../components/invoice/POSReceipt.jsx');
const { default: InvoiceTemplate } = await import('../../components/invoice/InvoiceTemplate.jsx');
const { default: CashBillPrint } = await import('../../pages/sales/components/CashBillPrint.jsx');
const { default: ShadowProbe } = await import('./ShadowProbe.jsx');
const { slipSnapshot } = await import('../../pages/sales/lib/slipSnapshot');
const { DEMO_TENANT_ID, FLAG_KEY, shadowEnabled } = await import('./shadow');

function memoryStorage(init = {}) {
  const m = new Map(Object.entries(init));
  return { getItem: (k) => (m.has(k) ? m.get(k) : null), setItem: (k, v) => { m.set(k, String(v)); }, removeItem: (k) => { m.delete(k); } };
}

const SWITCH = { off: () => memoryStorage(), on: () => memoryStorage({ [FLAG_KEY]: '1' }) };
const sale = { id: 'SAL-L1', tenant_id: DEMO_TENANT_ID, discount: 0, delivery_method: 'PICKUP', items: [{ quantity: 2, price: 250, taxRate: 18 }] };
const invoice = { ...LEGACY_INVOICE, tenant_id: DEMO_TENANT_ID };

const sheet = (html) => {
  const i = html.indexOf('id="invoice-print-area"');
  return html.slice(html.indexOf('>', i) + 1).replace(/<style>[\s\S]*?<\/style>/, ''); // the window's print rules: legacyPrint.test.jsx
};

afterEach(() => { delete globalThis.localStorage; delete globalThis.document; });

for (const [state, storage] of Object.entries(SWITCH)) {
  describe(`switch ${state}`, () => {
    beforeEach(() => { globalThis.localStorage = storage(); });

    it('the switch really is in that state for the demo shop', () => {
      expect(shadowEnabled(DEMO_TENANT_ID)).toBe(state === 'on');
    });

    for (const [k, biz] of Object.entries(LEGACY_SHOPS)) {
      it(`receipt of a saved sale prints exactly as before: ${k}`, () => {
        const now = renderToStaticMarkup(<POSReceipt bare invoice={LEGACY_SALE} businessProfile={biz} client={LEGACY_CLIENT} tendered={600} onClose={() => {}} shadowSale={sale} />);
        expect(now).toBe(fixtures[`receipt:${k}`]);
      });
      it(`A4 invoice of a saved sale prints exactly as before: ${k}`, () => {
        const now = renderToStaticMarkup(<InvoiceTemplate previewMode invoice={invoice} businessProfile={biz} client={LEGACY_CLIENT} onClose={() => {}} />);
        expect(sheet(now)).toBe(sheet(fixtures[`invoice:${k}`]));
      });
    }
  });
}

describe('the POS slip', () => {
  it('prints the same with the switch on and off', () => {
    globalThis.document = { body: {} };
    const snap = slipSnapshot({
      saleData: { id: 'SAL-1', clientId: 'WALKIN', items: [{ name: 'Soap', quantity: 1, price: 100, taxRate: 18 }], tax: 16.2, discount: 10, gstAfterDiscount: true, totalAmount: 106.2, paidAmount: 106.2, paymentMethod: 'CASH' },
      taxMode: 'EXCLUSIVE',
    });
    const render = () => renderToStaticMarkup(<CashBillPrint sale={snap} business={{ name: 'Shop' }} onClose={() => {}} />);
    globalThis.localStorage = SWITCH.off();
    const off = render();
    globalThis.localStorage = SWITCH.on();
    const on = render();
    expect(on).toBe(off);
    expect(on).toContain('TOTAL');
  });
});

it('the probe itself renders nothing', () => {
  expect(renderToStaticMarkup(<ShadowProbe where="receipt" tenantId={DEMO_TENANT_ID} build={() => { throw new Error('not in render'); }} />)).toBe('');
});
