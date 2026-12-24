import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * A client payment the server's gateway answered with a bare 504 (no words of
 * its own) may have saved. Every screen that records one says so, keeps what
 * was typed, and takes no second payment until it has been checked.
 * Invented names only. Collect Payments has its own file.
 */
const GATEWAY = Object.assign(new Error('settle_client_payment failed (504)'), { status: 504 });
const REFUSED = Object.assign(new Error('Amount is more than the client owes'), { status: 400, code: 'P0001' });
// What usePeople.recordClientPayment gives back for a failed call.
const answer = (cause) => ({ success: false, error: cause.message, cause });

const state = {};
const chain = () => {
  const q = new Proxy({}, { get: (_, k) => (k === 'then' ? (res) => Promise.resolve({ data: [], error: null }).then(res) : () => q) });
  return q;
};
vi.mock('../lib/supabase', () => ({ supabase: { from: () => chain(), rpc: () => chain(), auth: { getSession: async () => ({ data: {} }) } }, restInsert: vi.fn(), restUpdate: vi.fn(), restRpc: vi.fn() }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', currentTenant: { plan: 'PRO' }, businessProfile: { currencySymbol: '₹', state: 'Kerala' } }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1', roles: ['OWNER'] }, hasPermission: () => true }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {} }) }));
vi.mock('../hooks/usePeople', () => ({ usePeople: () => state.people }));
vi.mock('../hooks/useSales', () => ({ useSales: () => state.sales }));
vi.mock('../hooks/useInventory', () => ({ useInventory: () => ({ products: [] }) }));
vi.mock('../hooks/useEstimates', () => ({ useEstimates: () => ({}) }));

globalThis.React = React;
const { MemoryRouter, Routes, Route } = await import('react-router-dom');
const { default: ClientSettlement } = await import('./ClientSettlement.jsx');
const { default: CreateDocument } = await import('./documents/CreateDocument.jsx');
const { default: CollectPaymentDialog } = await import('../components/clients/CollectPaymentDialog.jsx');
const { default: OutstandingPromptModal } = await import('./sales/components/pos/OutstandingPromptModal.jsx');

const CLIENT = { id: 'c1', name: 'Kaveri Caterers', state: 'Kerala', outstanding_balance: 3000 };
let dom; let root; let act; let record; let reread; let closed;

beforeEach(async () => {
  dom = installMiniDom();
  ({ act } = await import('react'));
  vi.spyOn(console, 'error').mockImplementation(() => {});
  record = vi.fn(async () => answer(GATEWAY));
  reread = vi.fn(async () => {});
  closed = vi.fn();
  state.people = { clients: [CLIENT], loading: false, recordClientPayment: (...a) => record(...a), refetch: (...a) => reread(...a) };
  state.sales = {
    clients: [CLIENT], invoices: [], salesReturns: [], loading: false, refetch: async () => {}, settleSale: vi.fn(),
    sales: [{ id: 'S1', shopId: 'c1', date: '2026-12-01', totalAmount: 3000, paidAmount: 0, paymentMethod: 'CREDIT', paymentStatus: 'UNPAID' }],
  };
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
});
afterEach(async () => { await act(async () => root?.unmount()); root = null; dom.cleanup(); vi.restoreAllMocks(); });

const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const find = (pred) => walk(dom.document.body, pred)[0];
const text = () => dom.document.body.textContent;
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const ev = { preventDefault() {}, stopPropagation() {} };
const button = (starts) => find((n) => n.nodeName === 'BUTTON' && n.textContent.trim().startsWith(starts));
const byId = (id) => find((n) => n.getAttribute?.('id') === id);
const press = (b) => act(async () => { await props(typeof b === 'string' ? button(b) : b).onClick(ev); });
const type = (id, value) => act(async () => { props(byId(id)).onChange({ target: { value } }); });
const submitForm = (id) => act(async () => {
  let n = byId(id); while (n && n.nodeName !== 'FORM') n = n.parentNode;
  await props(n).onSubmit(ev);
});
const show = (ui) => act(async () => { root.render(ui); });

const saysMayHaveSaved = () => {
  expect(text()).toMatch(/Couldn't confirm this/);
  expect(text()).toContain('It may have been saved');
  expect(text()).not.toMatch(/Not saved|not recorded/);
};

describe('client account page', () => {
  const open = async () => {
    await show(<MemoryRouter initialEntries={['/clients/settle/c1']}><Routes><Route path="/clients/settle/:id" element={<ClientSettlement />} /></Routes></MemoryRouter>);
    await type('acct-amount', '1000');
    await submitForm('acct-amount');
    await press('Confirm ₹');
  };

  it('a bare 504: may have saved, the amount stays, no second payment until checked', async () => {
    await open();
    saysMayHaveSaved();
    expect(props(byId('acct-amount')).value).toBe('1000');
    expect(props(button('Record ₹')).disabled).toBe(true);
    await submitForm('acct-amount');                       // Enter in a field
    expect(button('Confirm ₹')).toBeUndefined();
    saysMayHaveSaved();
    await press('Check again');
    expect(reread).toHaveBeenCalled();
    expect(text()).not.toContain("Couldn't confirm");
    expect(props(button('Record ₹')).disabled).toBeFalsy();
    expect(record).toHaveBeenCalledTimes(1);
  });

  it('a refusal is still "Not saved", with the reason', async () => {
    record = vi.fn(async () => answer(REFUSED));
    await open();
    expect(text()).toContain('Not saved');
    expect(text()).toContain('Amount is more than the client owes');
    expect(props(button('Record ₹')).disabled).toBeFalsy();
  });
});

describe('Clients list: Collect Payment dialog', () => {
  const dialog = (client) => (
    <CollectPaymentDialog client={client} recordClientPayment={(...a) => record(...a)} onReread={() => reread()} onClose={closed} onDone={() => {}} />
  );

  it('a bare 504: may have saved, and closing the dialog does not forget it', async () => {
    await show(dialog(CLIENT));
    await type('collect-amount', '1000');
    await submitForm('collect-amount');
    saysMayHaveSaved();
    expect(props(byId('collect-amount')).value).toBe('1000');
    expect(props(button('Record ₹')).disabled).toBe(true);

    await press('Cancel');
    expect(reread).toHaveBeenCalledTimes(1);               // balances read on the way out
    await show(dialog(null));
    await show(dialog({ ...CLIENT, id: 'c2', name: 'Sri Ganesh Stores' }));
    expect(text()).not.toContain("Couldn't confirm");      // another client is not held
    await show(dialog(CLIENT));
    saysMayHaveSaved();
    await type('collect-amount', '1000');
    await submitForm('collect-amount');
    expect(record).toHaveBeenCalledTimes(1);

    await press('Check again');
    await show(dialog(null));
    await show(dialog(CLIENT));
    expect(text()).not.toContain("Couldn't confirm");
  });
});

describe('POS: collect older dues after a sale', () => {
  const prompt = (excess) => (
    <OutstandingPromptModal clientId="c1" clientName="Kaveri Caterers" outstanding={3000} excess={excess} paymentMethod="CASH" currency="₹"
      onRecordPayment={(...a) => record(...a)} onReread={() => reread()} onClose={closed} />
  );

  it('a bare 504: may have saved, no second payment, and the re-read closes it', async () => {
    await show(prompt(0));
    await press('Collect ₹');
    saysMayHaveSaved();
    expect(props(button('Collect ₹')).disabled).toBe(true);
    await press('Check again');
    expect(reread).toHaveBeenCalledTimes(1);
    expect(closed).toHaveBeenCalledTimes(1);
    expect(record).toHaveBeenCalledTimes(1);
  });

  it('money paid over the bill: neither applied twice nor handed back as change', async () => {
    await show(prompt(200));
    await press('Apply ₹');
    saysMayHaveSaved();
    expect(props(button('Apply ₹')).disabled).toBe(true);
    expect(props(button('Give ₹')).disabled).toBe(true);
    await press('Cancel');
    expect(reread).toHaveBeenCalledTimes(1);
    expect(closed).toHaveBeenCalledTimes(1);
  });

  it('a refusal keeps today\'s words and can be tried again', async () => {
    record = vi.fn(async () => answer(REFUSED));
    await show(prompt(0));
    await press('Collect ₹');
    expect(text()).toContain('Payment not recorded: Amount is more than the client owes');
    expect(props(button('Collect ₹')).disabled).toBeFalsy();
  });
});

describe('New document: payment in', () => {
  it('a bare 504: may have saved, the amount stays, Save is held', async () => {
    await show(<MemoryRouter initialEntries={['/documents/new?type=PAYMENT_IN&client=c1']}><CreateDocument /></MemoryRouter>);
    const amount = () => find((n) => n.nodeName === 'INPUT' && props(n).type === 'number');
    await act(async () => { props(amount()).onChange({ target: { value: '1000' } }); });
    const save = () => find((n) => n.nodeName === 'BUTTON' && /^(Save|Record)/.test(n.textContent.trim()));
    await press(save());
    expect(record).toHaveBeenCalledTimes(1);
    saysMayHaveSaved();
    expect(props(amount()).value).toBe('1000');
    expect(props(save()).disabled).toBe(true);
  });
});
