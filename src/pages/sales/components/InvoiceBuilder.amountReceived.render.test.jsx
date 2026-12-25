import React from 'react';
import { describe, it, expect, vi, afterEach } from 'vitest';
import { installMiniDom } from '../../../test/miniDom.js';

/**
 * The amount received is saved on the bill just after the sale. When that
 * second save fails online, the person is told in a notice that stays, and
 * the reason is logged under the reference the notice shows. It used to go to
 * the browser console only. The real register, saved with F10 and Enter.
 */

const seen = vi.hoisted(() => ({ notices: [], logs: [], updates: [], fail: null }));
vi.mock('../../../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }) }));
vi.mock('../../../context/NotificationContext', () => ({
  useNotifications: () => ({ addNotification: (...a) => { seen.notices.push(a); } }),
}));
vi.mock('../../../context/AuthContext', () => ({ useAuth: () => ({ isOwner: true }) }));
vi.mock('../../../context/OfflineContext', () => ({ useOffline: () => ({ online: true }) }));
vi.mock('../../../lib/supabase', () => {
  const chain = () => new Proxy(() => {}, {
    get: (_t, k) => {
      if (k === 'then') return (res) => res({ data: [], error: null });
      if (k === 'update') {
        return (fields) => ({
          eq: async (_c, id) => {
            seen.updates.push([id, fields]);
            if (seen.fail === 'throws') throw new Error('network gone');
            return { error: seen.fail ? { code: 'P0001', message: 'closed day' } : null };
          },
        });
      }
      return chain();
    },
    apply: () => chain(),
  });
  return { supabase: chain() };
});
vi.mock('../../../lib/errorLogger', () => ({ logCodedError: async (row) => { seen.logs.push(row); } }));
vi.mock('../../../hooks/useFillHeight', () => ({ useFillHeight: () => [{ current: null }, null] }));
vi.mock('../../../lib/pos/cameraScan', () => ({ cameraScanSupported: () => false }));
vi.mock('./CashBillPrint', () => ({ default: () => null }));

globalThis.React = React;

async function sell(fail, result = { success: true }) {
  Object.assign(seen, { notices: [], logs: [], updates: [], fail });
  const dom = installMiniDom();
  const { act } = await import('react');
  const { createRoot } = await import('react-dom/client');
  const { default: InvoiceBuilder } = await import('./InvoiceBuilder.jsx');
  const root = createRoot(dom.container);
  await act(async () => {
    root.render(<InvoiceBuilder clients={[]} currentTenantId="T1" taxMode="NONE" onPlaceSale={async () => result}
      products={[{ id: 'p', name: 'Soap', stock: 100, price: 40, unit: 'PCS' }]}
      initialCart={[{ uid: 'u', productId: 'p', name: 'Soap', price: 40, quantity: 1, taxRate: 0, unit: 'PCS' }]} />);
  });
  const key = (k) => window.dispatchEvent({ type: 'keydown', key: k, code: k, preventDefault() {}, defaultPrevented: false });
  await act(async () => { key('F10'); });
  await act(async () => { await new Promise((r) => setTimeout(r, 5)); });
  await act(async () => { key('Enter'); });
  const end = Date.now() + 10_000;
  while (!dom.container.textContent.includes('Bill saved') && Date.now() < end) {
    await act(async () => { await new Promise((r) => setTimeout(r, 1)); });
  }
  const text = dom.container.textContent;
  await act(async () => root.unmount());
  dom.cleanup();
  return text;
}

afterEach(() => vi.restoreAllMocks());

describe('the amount received could not be saved on the bill', () => {
  for (const [fail, reason] of [['refused', 'closed day'], ['throws', 'network gone']]) {
    it(`${fail}: a notice that stays, and the reason in the log`, async () => {
      vi.spyOn(console, 'error').mockImplementation(() => {});
      expect(await sell(fail)).toContain('Bill saved'); // the sale itself stands
      expect(seen.updates[0][1]).toEqual({ amount_received: 40 });
      expect(seen.notices).toHaveLength(1);
      const [text, type, duration] = seen.notices[0];
      expect(text).toContain('the amount received may be missing from the bill');
      expect(text).toContain('edit the bill in History, enter the amount received and save');
      expect(text).not.toContain(reason);
      expect([type, duration]).toEqual(['error', 0]);
      expect(seen.logs).toHaveLength(1);
      expect(seen.logs[0]).toMatchObject({ action: 'save_amount_received', tenantId: 'T1' });
      expect(seen.logs[0].error.message).toBe(reason);
      expect(text).toContain(seen.logs[0].reference);
    });
  }

  it('saved: nothing is said', async () => {
    expect(await sell(null)).toContain('Bill saved');
    expect(seen.updates).toHaveLength(1);
    expect(seen.notices).toEqual([]);
    expect(seen.logs).toEqual([]);
  });

  it('queued sale: no second save from here, nothing said', async () => {
    await sell('refused', { success: true, queued: true });
    expect(seen.updates).toEqual([]);
    expect(seen.notices).toEqual([]);
  });
});
