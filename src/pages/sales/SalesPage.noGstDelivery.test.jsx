import React from 'react';
import { describe, it, expect, vi, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

/**
 * The real sales page and register: a delivery with no named customer. The
 * server writes an invoice only for a named one, so the page writes this one
 * (createInvoice). It must be the bill: its discount off, and no GST in a shop
 * that does not file it, whatever rate the product carries.
 */
const shop = vi.hoisted(() => ({ taxMode: 'NONE', invoices: [], sales: [] }));
const chain = vi.hoisted(() => () => new Proxy(() => {}, {
  get: (_t, k) => (k === 'then' ? (res) => res({ data: [], error: null }) : chain()),
  apply: () => chain(),
}));
vi.mock('../../lib/supabase', () => ({ supabase: chain(), restRpc: async () => ({ data: null, error: null }), restInsert: async () => ({}), restUpdate: async () => ({}) }));
vi.mock('../../lib/errorLogger', () => ({ logCodedError: async () => {} }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ hasPermission: () => true, currentUser: { id: 'u1' }, isOwner: true }) }));
vi.mock('../../context/OfflineContext', () => ({ useOffline: () => ({ online: true }) }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {} }) }));
vi.mock('../../context/TenantContext', () => ({
  useTenant: () => ({
    currentTenantId: 'T1', currentTenant: { id: 'T1', plan: 'PRO' }, businessType: 'RETAIL', isModuleOn: () => false,
    businessProfile: { tax_mode: shop.taxMode, state: 'Kerala', currencySymbol: '₹' },
  }),
}));
vi.mock('../../hooks/useSales', () => ({
  useSales: () => ({
    sales: [], clients: [], invoices: [], salesReturns: [], loading: false, refetch: () => {},
    placeSale: async (s) => { shop.sales.push(s); return { success: true, id: s.id }; },
    createInvoice: async (d) => { shop.invoices.push(d); return { success: true }; },
    updateInvoiceDelivery: async () => ({}),
  }),
}));
vi.mock('../../hooks/useInventory', () => ({
  useInventory: () => ({ products: [{ id: 'p', name: 'Rice', stock: 1e6, price: 100, taxRate: 18, unit: 'PCS' }], inventoryBalances: [], inventoryLocations: [], loading: false, refetch: () => {}, refreshStock: async () => ({ ok: true }) }),
}));
vi.mock('../../hooks/usePeople', () => ({ usePeople: () => ({ users: [] }) }));
vi.mock('../../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }) }));
vi.mock('../../hooks/useTables', () => ({ useTables: () => ({ tables: [], openTabs: [] }) }));
vi.mock('../../hooks/useKOT', () => ({ useKOT: () => ({}) }));
vi.mock('../../hooks/useEstimates', () => ({ useEstimates: () => ({}) }));
vi.mock('../../hooks/useOrders', () => ({ useOrders: () => ({}) }));
vi.mock('../../hooks/useFillHeight', () => ({ useFillHeight: () => [{ current: null }, null] }));
vi.mock('../../lib/pos/cameraScan', () => ({ cameraScanSupported: () => false }));
vi.mock('../../components/TopBarSlot', () => ({ default: () => null }));
vi.mock('../../components/sales/TillRefusedBanner', () => ({ default: () => null }));
vi.mock('./components/CashBillPrint', () => ({ default: () => null }));
globalThis.React = React;

const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];

async function sellDelivery({ taxMode, discount }) {
  Object.assign(shop, { taxMode, invoices: [], sales: [] });
  const dom = installMiniDom();
  sessionStorage.setItem('estimate_cart', JSON.stringify({ items: [{ id: 'p', name: 'Rice', rate: 100, qty: 1, taxRate: 18 }] }));
  const { act } = await import('react');
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter } = await import('react-router-dom');
  const { default: SalesPage } = await import('./index.jsx');
  const root = createRoot(dom.container);
  const wait = (ms = 5) => act(async () => { await new Promise((r) => setTimeout(r, ms)); });
  const key = (k) => act(async () => { window.dispatchEvent({ type: 'keydown', key: k, code: k, preventDefault() {}, defaultPrevented: false }); });
  const byId = (id) => walk(dom.container, (n) => n.id === id || n.getAttribute?.('id') === id)[0];
  await act(async () => { root.render(<MemoryRouter><SalesPage /></MemoryRouter>); });
  await wait();
  await key('F6'); await wait();
  await act(async () => { props(byId('pos-discount')).onChange({ target: { value: String(discount) } }); });
  await key('F10'); await wait();
  const delivery = walk(dom.container, (n) => n.getAttribute?.('role') === 'radio' && /Delivery/.test(n.textContent))[0];
  await act(async () => { props(delivery).onClick({}); });
  await key('Enter');
  for (let i = 0; i < 200 && !shop.invoices.length; i += 1) await wait();
  await act(async () => root.unmount());
  dom.cleanup();
  return { sale: shop.sales[0], invoice: shop.invoices[0] };
}
afterEach(() => vi.restoreAllMocks());

describe('a delivery with no named customer: the invoice the page writes', () => {
  it('a shop with no GST: the discount is off and there is no GST', async () => {
    const { sale, invoice } = await sellDelivery({ taxMode: 'NONE', discount: 10 });
    expect(sale).toMatchObject({ clientId: 'WALKIN', totalAmount: 90, discount: 10 });
    expect(invoice).toMatchObject({ sale_id: sale.id, taxable_amount: 90, tax_total: 0, cgst_amount: 0, sgst_amount: 0, igst_amount: 0, round_off: 0, grand_total: 90, paid_amount: 90 });
    expect(invoice.items[0]).toMatchObject({ rate: 100, taxRate: 0, totalTax: 0, taxable: 90 });
  });
  it('a shop with GST: as before', async () => {
    const { invoice } = await sellDelivery({ taxMode: 'EXCLUSIVE', discount: 10 });
    expect(invoice).toMatchObject({ taxable_amount: 90, tax_total: 16.2, grand_total: 106.2 });
  });
});
