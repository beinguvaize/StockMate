import React from 'react';
import { describe, it, expect, vi, afterEach } from 'vitest';
import { installMiniDom } from '../../../test/miniDom.js';
import { editMetaOf } from '../lib/editMeta';

/**
 * A credit bill with money on it, edited to Cash (20270315). The real
 * register: the sentence shows as soon as the tile is changed; saving anyway
 * shows the server's own sentence, with the edit still open.
 */
vi.mock('../../../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }) }));
vi.mock('../../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {} }) }));
vi.mock('../../../context/AuthContext', () => ({ useAuth: () => ({ isOwner: true }) }));
vi.mock('../../../context/OfflineContext', () => ({ useOffline: () => ({ online: true }) }));
vi.mock('../../../lib/supabase', () => {
  const chain = () => new Proxy(() => {}, { get: (_t, k) => (k === 'then' ? (res) => res({ data: [], error: null }) : chain()), apply: () => chain() });
  return { supabase: chain() };
});
vi.mock('../../../lib/errorLogger', () => ({ logCodedError: async () => {} }));
vi.mock('../../../hooks/useFillHeight', () => ({ useFillHeight: () => [{ current: null }, null] }));
vi.mock('../../../lib/pos/cameraScan', () => ({ cameraScanSupported: () => false }));
vi.mock('./CashBillPrint', () => ({ default: () => null }));

globalThis.React = React;
const EARLY = '₹100.00 was already received on this credit bill. Keep it on Credit and record the rest with Collect payment.';
const SERVER = 'the server said no, in its own words.';

let dom; let root; let act;
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.restoreAllMocks(); });

async function edit(sale, onPlaceSale) {
  dom = installMiniDom();
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  const { default: InvoiceBuilder } = await import('./InvoiceBuilder.jsx');
  root = createRoot(dom.container);
  const done = vi.fn();
  const meta = editMetaOf(sale);
  await act(async () => {
    root.render(<InvoiceBuilder clients={[{ id: 'C1', name: 'One', outstanding_balance: 400 }]} currentTenantId="T1" taxMode="NONE"
      onPlaceSale={onPlaceSale} onEditDone={done} editId="S1" editMeta={meta}
      products={[{ id: 'p', name: 'Soap', stock: 100, price: 50, unit: 'PCS' }]}
      initialCart={[{ uid: 'u', productId: 'p', name: 'Soap', price: 50, quantity: 10, taxRate: 0, unit: 'PCS' }]} />);
  });
  const key = async (k, more = {}) => {
    await act(async () => { window.dispatchEvent({ type: 'keydown', key: k, code: k, preventDefault() {}, defaultPrevented: false, ...more }); });
    await act(async () => { await new Promise((r) => setTimeout(r, 5)); });
  };
  await key('F10');
  return { key, done, text: () => dom.container.textContent };
}
const SALE = { id: 'S1', shopId: 'C1', paymentMethod: 'CREDIT', totalAmount: 500, paidAmount: 100, receipt_paid: 0, date: '2026-12-29' };

describe('editing a credit bill that has a payment on it', () => {
  it('says it when Cash is chosen, and takes it back with Credit', async () => {
    const { key, text } = await edit(SALE, async () => ({ success: true }));
    expect(text()).toContain('How is it paid');
    expect(text()).not.toContain('already received');
    await key('1', { code: 'Digit1', altKey: true });
    expect(text()).toContain(EARLY);
    await key('4', { code: 'Digit4', altKey: true });
    expect(text()).not.toContain('already received');
  });

  it('saved anyway: the server\'s sentence as it is, the edit still open', async () => {
    const place = vi.fn(async () => ({ error: { code: 'P0001', message: SERVER, hint: 'PAYMENTS_ON_CREDIT_BILL' }, id: 'S1' }));
    const { key, text, done } = await edit(SALE, place);
    await key('1', { code: 'Digit1', altKey: true });
    await key('Enter');
    const end = Date.now() + 10_000;
    while (!text().includes(SERVER) && Date.now() < end) await key('Shift');
    expect(place).toHaveBeenCalledTimes(1);
    expect(text()).toContain(SERVER);
    expect(text()).toContain('Not saved');
    expect(text()).toContain('How is it paid');
    expect(done).not.toHaveBeenCalled();
  });

  it('an unpaid credit bill to Cash: nothing is said', async () => {
    const { key, text } = await edit({ ...SALE, paidAmount: 0 }, async () => ({ success: true }));
    await key('1', { code: 'Digit1', altKey: true });
    expect(text()).not.toContain('already received');
  });
});
