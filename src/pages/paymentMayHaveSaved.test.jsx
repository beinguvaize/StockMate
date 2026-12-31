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
// What the server holds, asked for by id: `paid` is the payment, `gate` a slow answer.
const server = { paid: null, balance: 3000, down: false, gate: null };
const answerFor = async (table, asked) => {
  if (!asked) return { data: [], error: null };
  if (server.gate) await server.gate;
  if (server.down) return { data: null, error: Object.assign(new Error('upstream request timeout'), { status: 503 }) };
  if (table === 'clients') return { data: [{ id: 'c1', tenant_id: 't1', outstanding_balance: server.balance }], error: null };
  return { data: table === 'client_payments' && server.paid ? [{ id: 'p1', amount: server.paid, deleted_at: null }] : [], error: null };
};
const chain = (table) => {
  let asked = false;
  const q = new Proxy({}, { get: (_, k) => (k === 'then' ? (res, rej) => answerFor(table, asked).then(res, rej) : () => { if (k === 'in') asked = true; return q; }) });
  return q;
};
vi.mock('../lib/supabase', () => ({ supabase: { from: (t) => chain(t), rpc: () => chain(), auth: { getSession: async () => ({ data: {} }) } }, restInsert: vi.fn(), restUpdate: vi.fn(), restRpc: vi.fn() }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', currentTenant: { plan: 'PRO' }, businessProfile: { currencySymbol: '₹', state: 'Kerala' } }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1', roles: ['OWNER'] }, hasPermission: () => true }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {} }) }));
vi.mock('../hooks/usePeople', () => ({ usePeople: () => state.people }));
vi.mock('../hooks/useSales', () => ({ useSales: () => state.sales }));
vi.mock('../hooks/useInventory', () => ({ useInventory: () => ({ products: [] }) }));
vi.mock('../hooks/useEstimates', () => ({ useEstimates: () => ({}) }));

globalThis.React = React;
const { supabase } = await import('../lib/supabase');
const doubt = { ...await import('../lib/clientPaymentCheck'), ...await import('../lib/unsurePayments') };
const { MemoryRouter, Routes, Route } = await import('react-router-dom');
const { default: ClientSettlement } = await import('./ClientSettlement.jsx');
const { default: CreateDocument } = await import('./documents/CreateDocument.jsx');
const { default: CollectPaymentDialog } = await import('../components/clients/CollectPaymentDialog.jsx');
const { default: OutstandingPromptModal } = await import('./sales/components/pos/OutstandingPromptModal.jsx');

const CLIENT = { id: 'c1', name: 'Kaveri Caterers', state: 'Kerala', outstanding_balance: 3000 };
const unsurePayment = (id) => doubt.unsurePayment('t1', id);
const checkClientPayment = (id) => doubt.checkPayment(supabase, 't1', id);
let dom; let root; let act; let record; let reread; let closed;

beforeEach(async () => {
  dom = installMiniDom();
  ({ act } = await import('react'));
  vi.spyOn(console, 'error').mockImplementation(() => {});
  // As usePeople: a payment that may have saved is kept, with its id.
  record = vi.fn(async (clientId, amount) => {
    doubt.keepPending('t1', clientId, { id: 'p1', amount, method: 'CASH', date: '2026-12-01', error: GATEWAY });
    return answer(GATEWAY);
  });
  doubt.clearAllPending();
  Object.assign(server, { paid: 1000, balance: 2000, down: false, gate: null });
  reread = vi.fn(async () => {});
  closed = vi.fn();
  state.people = { clients: [CLIENT], loading: false, recordClientPayment: (...a) => record(...a), refetch: (...a) => reread(...a), unsurePayment, checkClientPayment };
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

/** Down, then slow, then found: the block holds until the server has answered. */
const checksForReal = async (word, stillHeld) => {
  server.down = true;
  await press(word);
  saysMayHaveSaved();
  expect(text()).toContain('The check failed');
  stillHeld();
  server.down = false;
  let land; server.gate = new Promise((r) => { land = r; });
  let checking;
  await act(async () => { checking = props(button(word)).onClick(ev); await Promise.resolve(); });
  saysMayHaveSaved();
  stillHeld();
  await act(async () => { land(); await checking; });
  expect(text()).not.toContain("Couldn't confirm");
};

/** A payment to this client left in doubt on another screen or in another tab. */
const leftInDoubt = () => doubt.keepPending('t1', 'c1', { id: 'p0', amount: 1000, method: 'CASH', date: '2026-12-01', error: GATEWAY });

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
    await checksForReal('Check again', () => expect(props(button('Record ₹')).disabled).toBe(true));
    expect(text()).toContain('Payment found: ₹1,000 was saved. Balance now ₹2,000.');
    expect(props(byId('acct-amount')).value).toBe('');
    expect(record).toHaveBeenCalledTimes(1);
  });

  it('not there: says so, and the amount can be sent again; leaving first does not forget it', async () => {
    Object.assign(server, { paid: null, balance: 3000 });
    await open();
    await act(async () => { root.render(null); });
    await show(<MemoryRouter initialEntries={['/clients/settle/c1']}><Routes><Route path="/clients/settle/:id" element={<ClientSettlement />} /></Routes></MemoryRouter>);
    saysMayHaveSaved();
    await type('acct-amount', '1000');
    await press('Check again');
    expect(text()).toContain('No payment found, so it was not saved. Balance now ₹3,000. You can try again.');
    expect(props(button('Record ₹')).disabled).toBeFalsy();
  });

  it('a refusal is still "Not saved", with the reason', async () => {
    record = vi.fn(async () => answer(REFUSED));
    await open();
    expect(text()).toContain('Not saved');
    expect(text()).toContain('Amount is more than the client owes');
    expect(props(button('Record ₹')).disabled).toBeFalsy();
  });
});

describe('its own payment on its way is not in doubt', () => {
  const sent = { id: 'p1', amount: 1000, method: 'CASH', date: '2026-12-01' };
  /** As usePeople: written before it is sent, taken back when the server refuses. */
  const sendThenRefuse = () => {
    let go; const gate = new Promise((r) => { go = r; });
    record = vi.fn(async () => { const refused = doubt.keepSending('t1', 'c1', sent); await gate; refused(); return answer(REFUSED); });
    return go;
  };

  it('client account page: "Saving…" and no doubt; then the refusal', async () => {
    const go = sendThenRefuse();
    await show(<MemoryRouter initialEntries={['/clients/settle/c1']}><Routes><Route path="/clients/settle/:id" element={<ClientSettlement />} /></Routes></MemoryRouter>);
    await type('acct-amount', '1000');
    await submitForm('acct-amount');
    let saving;
    await act(async () => { saving = props(button('Confirm ₹')).onClick(ev); await Promise.resolve(); });
    expect(text()).toContain('Saving…');
    expect(text()).not.toContain("Couldn't confirm");
    await act(async () => { go(); await saving; });
    expect(text()).toContain('Not saved');
    expect(props(button('Record ₹')).disabled).toBeFalsy();
  });
});

describe('Clients list: Collect Payment dialog', () => {
  const dialog = (client) => (
    <CollectPaymentDialog client={client} recordClientPayment={(...a) => record(...a)} unsurePayment={unsurePayment} checkClientPayment={checkClientPayment} onReread={() => reread()} onClose={closed} onDone={() => {}} />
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

    await checksForReal('Check again', () => expect(props(button('Record')).disabled).toBe(true));
    expect(text()).toContain('Payment found: ₹1,000 was saved. Balance now ₹2,000.');
    await show(dialog(null));
    await show(dialog(CLIENT));
    expect(text()).not.toContain("Couldn't confirm");
  });
});

describe('POS: collect older dues after a sale', () => {
  const prompt = (excess) => (
    <OutstandingPromptModal clientId="c1" clientName="Kaveri Caterers" outstanding={3000} excess={excess} paymentMethod="CASH" currency="₹"
      onRecordPayment={(...a) => record(...a)} unsurePayment={unsurePayment} onCheck={checkClientPayment} onClose={closed} />
  );

  it('a bare 504: no second payment, and the check says whether it was found', async () => {
    await show(prompt(0));
    await press('Collect ₹');
    saysMayHaveSaved();
    expect(props(button('Collect ₹')).disabled).toBe(true);
    await checksForReal('Check again', () => expect(props(button('Collect ₹')).disabled).toBe(true));
    expect(text()).toContain('Payment found: ₹1,000 was saved. Balance now ₹2,000.');
    expect(props(button('Collect ₹')).disabled).toBe(true);
    await press('Done');
    expect(closed).toHaveBeenCalledTimes(1);
    expect(record).toHaveBeenCalledTimes(1);
  });

  it('one already in doubt when the prompt opens: held from the start, whichever button is pressed', async () => {
    leftInDoubt();
    for (const [excess, word] of [[0, 'Collect ₹'], [200, 'Apply ₹']]) {
      await show(null);
      await show(prompt(excess));
      saysMayHaveSaved();
      expect(props(button(word)).disabled).toBe(true);
      await press(word);                                   // a press that got through anyway
    }
    expect(record).not.toHaveBeenCalled();
  });

  it('not found: it can be collected again', async () => {
    Object.assign(server, { paid: null, balance: 3000 });
    await show(prompt(0));
    await press('Collect ₹');
    await press('Check again');
    expect(text()).toContain('No payment found');
    expect(props(button('Collect ₹')).disabled).toBeFalsy();
  });

  it('money paid over the bill: neither applied twice nor handed back as change', async () => {
    await show(prompt(200));
    await press('Apply ₹');
    saysMayHaveSaved();
    expect(props(button('Apply ₹')).disabled).toBe(true);
    expect(props(button('Give ₹')).disabled).toBe(true);
    await press('Check again');
    expect(text()).toContain('Payment found');
    expect(props(button('Give ₹')).disabled).toBe(true);
    await press('Done');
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
    server.down = true;
    await press('Check if it saved');
    expect(text()).toContain("Couldn't check yet");
    expect(props(save()).disabled).toBe(true);
    Object.assign(server, { down: false, paid: null, balance: 3000 });
    await press('Check if it saved');
    expect(text()).toContain('No payment found, so it was not saved');
    expect(props(amount()).value).toBe('1000');
    expect(props(save()).disabled).toBeFalsy();
  });

  const openDoc = () => show(<MemoryRouter initialEntries={['/documents/new?type=PAYMENT_IN&client=c1']}><CreateDocument /></MemoryRouter>);
  const amountBox = () => find((n) => n.nodeName === 'INPUT' && props(n).type === 'number');
  const saveButton = () => find((n) => n.nodeName === 'BUTTON' && /^(Save|Record)/.test(n.textContent.trim()));
  const typeAmount = () => act(async () => { props(amountBox()).onChange({ target: { value: '1000' } }); });

  it('one already in doubt: Save is held from the start, and comes back once checked', async () => {
    leftInDoubt();
    await openDoc();
    await typeAmount();
    expect(props(saveButton()).disabled).toBe(true);
    Object.assign(server, { paid: null, balance: 3000 });
    await press('Check if it saved');
    expect(props(saveButton()).disabled).toBeFalsy();
    expect(record).not.toHaveBeenCalled();
  });

  it('one left in doubt by another tab while this page is open: Save sends nothing and says why', async () => {
    await openDoc();
    await typeAmount();
    leftInDoubt();
    await press(saveButton());
    expect(record).not.toHaveBeenCalled();
    saysMayHaveSaved();
    expect(props(saveButton()).disabled).toBe(true);
  });
});

/**
 * Money coming in at a counter is never held by a server that does not answer: once
 * "Check again" has failed too, the person is asked and may go on. The last payment
 * keeps its id until it is known, so the next one goes under it (usePeople).
 */
describe('the check fails as well: the person may go on, after a question', () => {
  const account = () => show(<MemoryRouter initialEntries={['/clients/settle/c1']}><Routes><Route path="/clients/settle/:id" element={<ClientSettlement />} /></Routes></MemoryRouter>);
  const dialog = () => show(<CollectPaymentDialog client={CLIENT} recordClientPayment={(...a) => record(...a)} unsurePayment={unsurePayment} checkClientPayment={checkClientPayment} onReread={() => reread()} onClose={closed} onDone={() => {}} />);
  const till = (excess) => show(<OutstandingPromptModal clientId="c1" clientName="Kaveri Caterers" outstanding={3000} excess={excess} paymentMethod="CASH" currency="₹" onRecordPayment={(...a) => record(...a)} unsurePayment={unsurePayment} onCheck={checkClientPayment} onClose={closed} />);
  const doc = () => show(<MemoryRouter initialEntries={['/documents/new?type=PAYMENT_IN&client=c1']}><CreateDocument /></MemoryRouter>);
  const SCREENS = [
    ['the client\'s account', account, 'Record ₹', 'Check again', () => type('acct-amount', '1000')],
    ['the Clients list', dialog, 'Record ₹', 'Check again', () => type('collect-amount', '1000')],
    ['the till, older dues', () => till(0), 'Collect ₹', 'Check again'],
    ['the till, money paid over the bill', () => till(200), 'Apply ₹', 'Check again'],
    ['New document', doc, 'Save payment', 'Check if it saved', () => type('pay-in-amt', '1000')],
  ];
  const ON = 'Go on without the check';
  const asked = () => window.confirm.mock.calls.map(([t]) => t);
  beforeEach(() => { globalThis.confirm = window.confirm = vi.fn(() => true); leftInDoubt(); server.down = true; });

  it.each(SCREENS)('%s', async (_n, open, word, again, fill) => {
    await open(); await fill?.();
    expect(button(ON)).toBeUndefined();                     // not before it was checked
    await press(again);
    expect(props(button(word)).disabled).toBe(true);
    window.confirm.mockImplementation(() => false); await press(ON);
    expect(asked()).toHaveLength(1);
    expect(asked()[0]).toMatch(/^An earlier payment of ₹1,000 may already be saved, and the server cannot be asked about it now\. The next one takes its place: if the earlier one is saved, the next one is not recorded as well\. Go on\?$/);
    expect(props(button(word)).disabled).toBe(true); expect(unsurePayment('c1')).toBeTruthy();
    window.confirm.mockImplementation(() => true); await press(ON);
    expect(props(button(word)).disabled).toBeFalsy();
    expect(text()).not.toMatch(/was not saved|No payment found/);
    expect(doubt.pendingPayment('t1', 'c1')).toMatchObject({ id: 'p0', checked: true });   // still the id of the next one
    expect(record).not.toHaveBeenCalled();
  });
  it('New document changed to another kind and back: checked again before one can go on', async () => {
    await doc(); await press('Check if it saved'); expect(button(ON)).toBeTruthy();
    await press('Sales invoice'); await press('Payment in');
    expect(button(ON)).toBeUndefined(); expect(button('Check if it saved')).toBeTruthy();
  });
  it('a check that never answers ends, and then offers the same', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
    try {
      server.gate = new Promise(() => {}); await dialog();
      act(() => { props(button('Check again')).onClick(ev); });
      await act(async () => { await vi.advanceTimersByTimeAsync(15_100); });
      expect(button(ON)).toBeTruthy();
    } finally { vi.useRealTimers(); }
  });
  it('a plain answer needs no question: found, and not there', async () => {
    server.down = false; await dialog(); await press('Check again');
    expect(button(ON)).toBeUndefined(); expect(text()).toContain('Payment found');
    leftInDoubt(); server.paid = null; await show(null); await dialog(); await press('Check again');
    expect(button(ON)).toBeUndefined(); expect(text()).toContain('No payment found'); expect(window.confirm).not.toHaveBeenCalled();
  });
  it('one that is still on its way is not gone past', async () => {
    doubt.keepSending('t1', 'c1', { id: 'p2', amount: 500, method: 'CASH', date: '2026-12-01' });
    await dialog(); await press('Check again');
    expect(text()).toContain('The check failed'); expect(button(ON)).toBeUndefined();
  });
  const none = () => {}; const out = async (word) => { await press(word); };
  const STATES = {
    'nothing in doubt': () => doubt.clearAllPending(),
    'in doubt': none,
    'the check failed': () => out('Check again'),
    'gone on without the check': async () => { await out('Check again'); await out(ON); },
    'checked, not there': async () => { Object.assign(server, { down: false, paid: null }); await out('Check again'); },
    'checked, found': async () => { server.down = false; await out('Check again'); },
    'lost just now': async (go) => { await go(GATEWAY); },
    'refused': async (go) => { await go(REFUSED); },
    'only repeated an earlier one': async (go) => { await go(null); },
  };
  it.each(Object.keys(STATES))('the till\'s Skip and Cancel close the window: %s', async (name) => {
    for (const [excess, word, pay] of [[0, 'Skip', 'Collect ₹'], [200, 'Cancel', 'Apply ₹']]) {
      const own = ['nothing in doubt', 'lost just now', 'refused', 'only repeated an earlier one'].includes(name);
      doubt.clearAllPending(); if (!own) leftInDoubt();
      server.down = true; closed.mockClear();
      await show(null); await till(excess);
      await STATES[name](async (cause) => {
        record = vi.fn(async () => (cause ? answer(cause) : { success: true, duplicate: true, repeatOf: 1000 }));
        await press(pay);
      });
      const leave = button(word) || button('Done');
      expect(props(leave).disabled, `${name}, ${word}`).toBeFalsy(); await press(leave);
      expect(closed).toHaveBeenCalledTimes(1);
    }
  });

  const send = async (word) => {
    const form = ['acct-amount', 'collect-amount'].find(byId);
    if (form) await submitForm(form); else await press(word);
    if (button('Confirm ₹')) await press('Confirm ₹');
  };
  const REPEAT = /The earlier payment of ₹1,000 had already been saved, so nothing more was recorded\. If this was a second payment, record it again now\./;
  it.each(SCREENS)('%s: the server only repeats the earlier one, and it says what to do', async (_n, open, word, again, fill) => {
    doubt.clearAllPending(); record = vi.fn(async () => ({ success: true, duplicate: true, repeatOf: 1000 }));
    await open(); await fill?.(); await send(word);
    expect(text()).toMatch(REPEAT); expect(text()).not.toMatch(/Payment recorded/); expect(closed).not.toHaveBeenCalled();
    await fill?.();
    expect(props(button(word)).disabled).toBeFalsy();
    await send(word);
    expect(record).toHaveBeenCalledTimes(2);
  });
});
