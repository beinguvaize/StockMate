import React from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

/**
 * A document was sent, the page left, and only then it was saved: the person stays
 * where they are, and is told whose document it was. Every kind of document that
 * opens a list after its save. Invented names only.
 */
const S = {};
const answer = (name) => (...sent) => { S.sent.push([name, ...sent]); return S.come[name] ? new Promise((r) => { S.answer = () => r(S.come[name](...sent)); }) : Promise.resolve({ error: null }); };
vi.mock('../../lib/supabase', () => ({ supabase: { from: () => ({ select: () => ({ eq: () => ({ maybeSingle: async () => ({ data: S.there, error: null }) }) }) }), rpc: async () => ({}) } }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', currentTenant: { plan: 'PRO' }, businessProfile: { state: 'Kerala', tax_mode: 'EXCLUSIVE', name: 'Test Shop' } }) }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: (t) => S.told.push(t) }) }));
vi.mock('../../hooks/useSales', () => ({ useSales: () => ({
  clients: [{ id: 'c1', name: 'Kaveri Caterers', state: 'Kerala' }],
  sales: [{ id: 'S1', shopId: 'c1', date: '2026-12-01', totalAmount: 500, paidAmount: 0, paymentMethod: 'CREDIT', paymentStatus: 'PENDING' }],
  invoices: [{ id: 'inv1', invoice_number: 'INV-1', client_id: 'c1', invoice_date: '2026-12-01', items: [{ productId: 'p1', name: 'Rice', qty: 2, rate: 100, taxRate: 5 }] }],
  placeSale: answer('sale'), addWaitingInvoice: async () => {}, processSalesReturn: answer('return'),
}) }));
vi.mock('../../hooks/useInventory', () => ({ useInventory: () => ({ products: [] }) }));
vi.mock('../../hooks/useEstimates', () => ({ useEstimates: () => ({ create: answer('estimate'), createInvoiceOnly: answer('only') }) }));
vi.mock('../../hooks/usePeople', () => ({ usePeople: () => ({ recordClientPayment: answer('payment') }) }));
vi.mock('../../lib/billSentFirst', () => ({ billSentFirst: async () => null }));
vi.mock('../../lib/offline/mode', async (o) => ({ ...(await o()), localFirstEnabled: () => false, isElectron: () => false }));
vi.mock('../../components/invoice/InvoiceTemplate', () => ({ default: () => null }));

globalThis.React = React;
const { MemoryRouter, Route, Routes, useLocation, useNavigate } = await import('react-router-dom');
const { default: CreateDocument } = await import('./CreateDocument.jsx');

let dom; let root; let act;
const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const find = (pred) => walk(dom.document.body, pred)[0];
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const press = (el) => act(async () => { props(el).onClick({ preventDefault() {}, stopPropagation() {} }); });
const button = (words) => find((n) => n.nodeName === 'BUTTON' && n.textContent.trim() === words);
const saveButton = () => find((n) => n.nodeName === 'BUTTON' && n.getAttribute('aria-disabled') != null);
const Outside = () => { S.go = useNavigate(); S.at = useLocation().pathname; return null; };
const wait = () => act(async () => { await new Promise((r) => { setTimeout(r, 20); }); });

beforeEach(async () => {
  Object.assign(S, { sent: [], told: [], come: {}, there: null });
  vi.spyOn(console, 'error').mockImplementation(() => {});
  dom = installMiniDom();
  ({ act } = await import('react'));
  root = (await import('react-dom/client')).createRoot(dom.container);
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.restoreAllMocks(); });

const DUP = '/documents/new?type=SALES_INVOICE&duplicate=inv1';
/** kind: [address, chip to press, whose answer is waited for, the answer, words, list] */
const KINDS = {
  'a sales invoice': [DUP, null, 'sale', () => ({ id: 'S9' }), 'Sales invoice saved', '/invoices'],
  'a sales invoice kept on this device': [DUP, null, 'sale', () => ({ id: 'S9', queued: true }), 'Sales invoice saved on this device. It gets its number when it syncs.', '/invoices'],
  'a quotation': [DUP, 'Quotation', 'estimate', () => ({ error: null }), 'Quotation saved', '/estimates'],
  'a credit note': [DUP, 'Credit note', 'return', () => ({ error: null }), 'Credit note saved', '/sales'],
  'a payment in': ['/documents/new?type=PAYMENT_IN&client=c1', null, 'payment', () => ({ success: true, answer: { allocated: 300, unallocated: 0, payment_row_amount: 300, on_bills: [{ sale_id: 'S1', amount: 300 }] } }), 'Payment of ₹300.00 recorded', '/clients'],
};
const send = async ([at, chip, name, come]) => {
  S.come = { [name]: come };
  await act(async () => { root.render(<MemoryRouter initialEntries={[at]}><Outside /><Routes><Route path="/documents/new" element={<CreateDocument />} /><Route path="*" element={<p>elsewhere</p>} /></Routes></MemoryRouter>); });
  if (chip) await press(button(chip));
  const amount = find((n) => n.getAttribute?.('id') === 'pay-in-amt');
  if (amount) await act(async () => { props(amount).onChange({ target: { value: '300' } }); });
  await press(saveButton()); await wait();
  expect(S.sent.map(([n]) => n)).toEqual([name]);
};

describe.each(Object.entries(KINDS))('%s', (_n, kind) => {
  const [, , , , words, list] = kind;
  it('saved after the page was left: the person stays, and is told whose it was', async () => {
    await send(kind); await act(async () => S.go('/inventory')); await act(async () => S.answer()); await wait();
    expect(S.at).toBe('/inventory');
    expect(S.told).toEqual([`Kaveri Caterers: ${words}`]);
    expect(S.sent).toHaveLength(1);
  });
  it('saved with the page open: the list opens, with the words as before', async () => {
    await send(kind); await act(async () => S.answer()); await wait();
    expect(S.at).toBe(list); expect(S.told).toEqual([words]);
  });
});

it('Payment in that only repeats an earlier one, after the page was left: said by name', async () => {
  const kind = [...KINDS['a payment in']]; kind[3] = () => ({ success: true, duplicate: true, repeatOf: 300 });
  await send(kind); await act(async () => S.go('/inventory')); await act(async () => S.answer()); await wait();
  expect(S.at).toBe('/inventory');
  expect(S.told).toEqual([expect.stringMatching(/^Kaveri Caterers: The earlier payment of ₹300 had already been saved, so nothing more was recorded\./)]);
});
it('an Invoice only bill created after the page was left: told by name, nothing opens', async () => {
  const party = '/documents/new?type=MANUAL_INVOICE&duplicate=inv1';
  await send([party, null, 'only', () => ({ error: null, number: 'MB-0042', created: true })]);
  await act(async () => S.go('/inventory')); await act(async () => S.answer()); await wait();
  expect(S.at).toBe('/inventory'); expect(S.told).toEqual(['Kaveri Caterers: Invoice MB-0042 created']);
});
