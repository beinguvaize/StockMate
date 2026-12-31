import React from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';
import { calm } from '../../test/calm';

/**
 * A document was sent, the page left, and only then it was saved: the person stays
 * where they are, and is told whose document it was. Every kind of document that
 * opens a list after its save. Invented names only.
 */
const S = {};
const answer = (name) => (...sent) => { S.sent.push([name, ...sent]); return S.come[name] ? new Promise((r) => { S.answer = () => r(S.come[name](...sent)); }) : Promise.resolve({ error: null }); };
vi.mock('../../lib/supabase', () => ({ supabase: { from: () => ({ select: () => ({ eq: () => ({ maybeSingle: async () => { if (S.gate) await S.gate; return { data: S.there, error: S.readError || null }; } }) }) }), rpc: async () => ({}) } }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', currentTenant: { plan: 'PRO' }, businessProfile: { state: 'Kerala', tax_mode: 'EXCLUSIVE', name: 'Test Shop' } }) }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: (t, kind, ms) => { S.told.push(t); S.how.push([kind, ms]); } }) }));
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
const wait = () => calm(() => act(async () => { await new Promise((r) => { setTimeout(r, 4); }); }), 20);

beforeEach(async () => {
  Object.assign(S, { sent: [], told: [], how: [], come: {}, there: null, gate: null, readError: null });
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

/** What was refused or lost after the page was left is said by name and kind, and stays until it is closed. */
const REFUSED = Object.assign(new Error('Credit limit is reached'), { status: 400, code: 'P0001' });
const LOST = Object.assign(new Error('upstream request timeout'), { status: 504 });
const KIND_WORD = { 'a sales invoice': 'sales invoice', 'a quotation': 'quotation', 'a credit note': 'credit note', 'a payment in': 'payment in' };
describe.each(Object.entries(KIND_WORD))('%s that did not save, or gave no answer, after the page was left', (name, word) => {
  const fails = (error) => { const k = [...KINDS[name]]; k[3] = () => (word === 'payment in' ? { success: false, error: error.message, cause: error } : { error }); return k; };
  const late = async (error) => { await send(fails(error)); await act(async () => S.go('/inventory')); await act(async () => S.answer()); await wait(); expect(S.at).toBe('/inventory'); expect(S.sent).toHaveLength(1); };
  it('refused: not saved, with the reason', async () => {
    await late(REFUSED);
    expect(S.told).toEqual([expect.stringMatching(new RegExp(`^Kaveri Caterers, ${word}: Not saved\\. .*Credit limit is reached`, 'i'))]);
    expect(S.how).toEqual([['error', 0]]);
  });
  it('no answer: it may have been saved', async () => {
    await late(LOST);
    expect(S.told).toEqual([expect.stringMatching(new RegExp(`^Kaveri Caterers, ${word}: Couldn't confirm this .*may have been saved`, 'i'))]);
    expect(S.told[0]).not.toMatch(/not saved/i); expect(S.how).toEqual([['error', 0]]);
  });
  it('with the page open it is said on the page only, as before', async () => {
    await send(fails(REFUSED)); await act(async () => S.answer()); await wait();
    expect(S.told).toEqual([]); expect(dom.document.body.textContent).toContain('Credit limit is reached');
  });
});
it('"Check if it saved" answered after the page was left: not there is said', async () => {
  const k = [...KINDS['a quotation']]; k[3] = () => ({ error: LOST });
  await send(k); await act(async () => S.answer()); await wait();
  let land; S.gate = new Promise((r) => { land = r; });
  await press(button('Check if it saved')); await act(async () => S.go('/inventory')); await act(async () => land()); await wait();
  expect(S.told).toEqual([expect.stringMatching(/^Kaveri Caterers, quotation: It did not save/)]);
});
it('"Check if it saved" that fails after the page was left: still not known is said', async () => {
  const k = [...KINDS['a quotation']]; k[3] = () => ({ error: LOST });
  await send(k); await act(async () => S.answer()); await wait();
  let land; S.gate = new Promise((r) => { land = r; }); S.readError = LOST;
  await press(button('Check if it saved')); await act(async () => S.go('/inventory')); await act(async () => land()); await wait();
  expect(S.told).toEqual([expect.stringMatching(/^Kaveri Caterers, quotation: It is still not known whether it saved/)]);
});

/** The till's own sentences speak of its screen and its Complete button: true there, not in a notice on another page. */
describe('a sales invoice whose connection was lost after the page was left', () => {
  const late = async (res) => { const k = [...KINDS['a sales invoice']]; k[3] = () => res; await send(k); await act(async () => S.go('/inventory')); await act(async () => S.answer()); await wait(); expect(S.told).toHaveLength(1); return S.told[0]; };
  it('no answer: the notice ends with what is true there', async () => {
    expect(await late({ error: new TypeError('Failed to fetch'), unconfirmed: true }))
      .toBe("Kaveri Caterers, sales invoice: Couldn't confirm this sales invoice. It may have been saved: check the list before saving it again. The connection dropped before the server answered.");
  });
  it('kept nowhere: not saved, and to be entered again', async () => {
    expect(await late({ error: Object.assign(new Error('disk'), { code: 'LOCAL_WRITE_FAILED' }), notSaved: true }))
      .toBe('Kaveri Caterers, sales invoice: Not saved. This computer could not store it and there is no internet connection. Enter it again when you are connected.');
  });
  it('with the page open the words are as before', async () => {
    const k = [...KINDS['a sales invoice']]; k[3] = () => ({ error: new TypeError('Failed to fetch'), unconfirmed: true });
    await send(k); await act(async () => S.answer()); await wait();
    expect(S.told).toEqual([]);
    expect(dom.document.body.textContent).toContain('The bill is still on screen');
    expect(dom.document.body.textContent).toContain('check Sales history before pressing "Save sales invoice" again');
  });
});

/** Offline, and this computer could not store it either: nothing left it, so "may have been saved" is not true. */
describe('a sales invoice kept nowhere, with no connection', () => {
  const offline = (off) => Object.defineProperty(globalThis.navigator, 'onLine', { configurable: true, get: () => !off });
  beforeEach(() => offline(true)); afterEach(() => offline(false));
  const nowhere = () => { const k = [...KINDS['a sales invoice']]; k[3] = () => ({ error: Object.assign(new Error('disk'), { code: 'LOCAL_WRITE_FAILED' }), notSaved: true }); return k; };
  it('after the page was left: not saved, and to be entered again', async () => {
    await send(nowhere()); await act(async () => S.go('/inventory')); await act(async () => S.answer()); await wait();
    expect(S.told).toEqual(['Kaveri Caterers, sales invoice: Not saved. This computer could not store it and there is no internet connection. Enter it again when you are connected.']);
  });
  it('with the page open: not saved, and Save is offered again', async () => {
    await send(nowhere()); await act(async () => S.answer()); await wait();
    const text = dom.document.body.textContent;
    expect(text).toContain('This computer could not store it'); expect(text).not.toMatch(/may have been saved|Couldn't confirm/);
    expect(text).toContain('press "Save sales invoice" again'); expect(text).not.toMatch(/Complete/);
    expect(button('Check if it saved')).toBeFalsy(); expect(saveButton().getAttribute('aria-disabled')).toBe('false');
  });
  // Written to this computer's queue, and only the check of it failed: it may be sent later.
  const unchecked = () => { const k = nowhere(); k[3] = () => ({ error: Object.assign(new Error('disk'), { code: 'LOCAL_WRITE_FAILED', reason: 'not-read-back' }), notSaved: true }); return k; };
  it('stored but not read back, after the page was left: it may have been saved, and nobody is told to enter it again', async () => {
    await send(unchecked()); await act(async () => S.go('/inventory')); await act(async () => S.answer()); await wait();
    expect(S.told).toEqual(["Kaveri Caterers, sales invoice: Couldn't confirm this sales invoice. It may have been saved: check the list before saving it again. This computer may have stored it, but could not read it back, and there is no internet connection."]);
  });
  it('stored but not read back, with the page open: the same, and Save waits for the check', async () => {
    await send(unchecked()); await act(async () => S.answer()); await wait();
    const text = dom.document.body.textContent;
    expect(text).toContain("Couldn't confirm this sales invoice"); expect(text).toContain('It may have been saved: check the list before saving again. This computer may have stored it');
    expect(text).not.toMatch(/not saved|enter it again|Complete/i);
    expect(button('Check if it saved')).toBeTruthy();
  });
  it('the same while the browser believes it is connected', async () => {
    offline(false); await send(unchecked()); await act(async () => S.go('/inventory')); await act(async () => S.answer()); await wait();
    expect(S.told[0]).toMatch(/It may have been saved/); expect(S.told[0]).not.toMatch(/not saved|enter it again/i);
  });
});
