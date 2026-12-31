import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom';

/** A bill is saved line by line. Save pressed again books no line twice. */
globalThis.React = React;
const server = vi.hoisted(() => ({ rows: null, refuse: null, lose: null, unread: false, calls: null, prices: null, dated: null, told: [], pays: null, payAnswer: null, late: false, reads: null, hold: null }));

vi.mock('../../lib/supabase', () => ({
  supabase: {
    from: () => ({
      select: () => ({
        eq: (_c, id) => ({ maybeSingle: async () => (server.unread
          ? { data: null, error: { message: 'down' } } : { data: server.rows.has(id) ? { id } : null, error: null }) }),
        in: async (_c, ids) => ({ data: ids.filter((id) => server.rows.has(id)).map((id) => ({ id, bill_id: server.rows.get(id).bill_id })), error: null }),
      }),
      update: (v) => ({ eq: (_c, id) => ({ eq: async () => {
        if (v.bill_id) { server.rows.get(id).bill_id = v.bill_id; server.reads = 0; } else server.dated.push([id, v.expiry_date]);
        return { error: null, count: 1 };
      } }) }),
    }),
  },
}));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: server.business }) }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: (t) => server.told.push(t) }) }));
vi.mock('../../lib/offline/hookAdapter', async (real) => ({ ...(await real()), isElectron: () => !!server.desktop }));
vi.mock('../../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => null }));
const INWARD = { data: null, loading: false, refetch() {} };
vi.mock('../../components/reports/useGstr3bOutward', () => ({ useGstr3bInward: () => INWARD }));
vi.mock('../../lib/rustcore/purchaseShadow', () => ({ shadowPurchase() {} }));
const PRODUCTS = [
  { id: 'rice', name: 'Rice', unit: 'KG', stock: 1 }, { id: 'oil', name: 'Oil', unit: 'L', stock: 1 }, { id: 'salt', name: 'Salt', unit: 'KG', stock: 1 },
];
vi.mock('../../hooks/useInventory', () => ({ useInventory: () => ({ products: PRODUCTS, inventoryLocations: [], loading: false, setSellingPrice: async (...a) => { server.prices.push(a); return server.priceAnswer || {}; } }) }));
const paidOn = (r) => r.paid_amount ?? (r.payment_type === 'CREDIT' ? 0 : r.total_amount);
const LISTS = { purchases: [], purchaseReturns: [], supplierPayments: [], suppliers: [{ id: 'sup', name: 'Supplier' }] };
vi.mock('../../hooks/usePurchases', () => ({ usePurchases: () => ({
  ...LISTS, loading: false,
  taxColumns: server.gst, billGst: server.gst, refetch() { server.reads += 1; }, setSupplierGstin: async () => ({}),
  // process_purchase: the id is the row's primary key.
  add: async (p) => {
    server.calls.push(p);
    if (server.hold) await server.hold;
    if (server.queue?.(p)) return { success: true, queued: true };
    if (server.refuse?.(p)) return { error: { code: 'P0001', message: server.refuse(p) } };
    if (server.rows.has(p.id)) return { error: { code: '23505', message: 'duplicate key value violates unique constraint "purchases_pkey"' } };
    const lost = server.lose?.(p);
    // purchases_assign_bill_id: joins the newest bill of the same payment type, for ten minutes.
    const near = server.late ? null : [...server.rows.values()].reverse().find((r) => r.payment_type === p.payment_type);
    if (lost !== 'before') server.rows.set(p.id, { ...p, bill_id: near ? near.bill_id : p.id });
    if (lost === 'refused') return { error: { code: 'P0001', message: 'signed out' } };
    return lost ? { error: { message: 'Failed to fetch' } } : { success: true };
  },
  // settle_purchase_payment: never more than the line still owes.
  payPurchase: async ({ purchaseId, amount }) => {
    server.pays.push([server.rows.get(purchaseId)?.linked_product_id, amount]);
    if (server.payAnswer) return { error: server.payAnswer };
    const r = server.rows.get(purchaseId);
    if (!r || amount > r.total_amount - paidOn(r) + 0.005) return { error: { code: 'P0001', message: 'more than this bill still owes' } };
    r.paid_amount = paidOn(r) + amount;
    return { success: true };
  },
}) }));

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c) || {}, c)) out.push(c); all(c, test, out); } } return out; };
let dom; let root; let go;
const find = (test) => all(dom.container, test);
const text = () => dom.container.textContent;
const wait = () => act(async () => { await new Promise((r) => { setTimeout(r, 15); }); });
const set = (label, value, i = 0) => act(async () => props(find((p) => p['aria-label'] === label || p.id === label)[i]).onChange({ target: { value } }));
const save = async () => { await act(async () => { await props(find((p) => p.onSubmit)[0]).onSubmit({ preventDefault() {} }); }); await wait(); };
const removeLine = (i) => act(async () => props(find((p) => p['aria-label'] === 'Remove this line')[i]).onClick());
const button = (word) => find((p, el) => el.nodeName === 'BUTTON' && el.textContent.includes(word))[0];
const code = async (id, i) => {
  await act(async () => props(find((p) => p['aria-label'] === 'Barcode')[i]).onChange({ target: { value: id } }));
  await act(async () => props(find((p) => p['aria-label'] === 'Barcode')[i]).onKeyDown({ key: 'Enter', preventDefault() {} }));
};
/** [product, total] for each line, quantity 1. */
const fill = async (lines) => {
  await set('pf-supplier', 'sup');
  for (const [i, [id, total]] of lines.entries()) {
    if (i) await act(async () => props(button('Add another product')).onClick());
    await code(id, i); await set('Quantity', '1', i); await set('Line total', String(total), i);
  }
};
const booked = () => [...server.rows.values()].map((p) => `${p.linked_product_id} ${p.total_amount}`).sort();
/** What the books say: money paid, and what the supplier is owed. */
const books = () => { const r = [...server.rows.values()]; const sum = (f) => Math.round(r.reduce((s, x) => s + f(x), 0) * 100) / 100; return { paid: sum(paidOn), owed: sum((x) => x.total_amount - paidOn(x)) }; };
const bills = () => new Set([...server.rows.values()].map((r) => r.bill_id)).size;
const shown = (id) => find((p) => p['data-testid'] === id).map((e) => e.textContent)[0];
const states = () => find((p) => p['data-testid'] === 'line-state').map((e) => e.textContent);
const open = async () => {
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter, Routes, Route, useNavigate } = await import('react-router-dom');
  const Menu = () => { const nav = useNavigate(); React.useEffect(() => { go = nav; }, [nav]); return null; };
  const { default: Page } = await import('./index.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter initialEntries={['/purchases?new=1']}><Menu /><Routes><Route path="/purchases" element={<Page />} /><Route path="*" element={null} /></Routes></MemoryRouter>); });
  await wait();
};

beforeEach(async () => {
  for (const p of PRODUCTS) p.barcode = p.id;
  Object.assign(server, { rows: new Map(), refuse: null, lose: null, unread: false, calls: [], prices: [], dated: [], told: [], pays: [], payAnswer: null, late: false, reads: 0, queue: null, gst: false, business: {}, hold: null, desktop: false, priceAnswer: null });
  dom = installMiniDom();
  vi.stubGlobal('alert', vi.fn());
  vi.stubGlobal('confirm', vi.fn(() => true)); window.confirm = globalThis.confirm;
  vi.spyOn(console, 'error').mockImplementation(() => {});
  await open();
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.unstubAllGlobals(); vi.restoreAllMocks(); });

const noOil = (p) => (p.linked_product_id === 'oil' && p.total_amount > 100 ? 'too much' : null);
const THREE = [['rice', 50], ['oil', 200], ['salt', 20]];

describe('one line of a bill is refused', () => {
  it('corrected and saved again: every line once', async () => {
    server.refuse = noOil;
    await fill(THREE); await save();
    expect(booked()).toEqual(['rice 50', 'salt 20']);
    expect(states()).toEqual(['Saved', 'Saved']);
    expect(alert.mock.calls[0][0]).toContain('2 item(s) of this bill are saved');
    await set('Line total', '90', 1); await save();
    expect(booked()).toEqual(['oil 90', 'rice 50', 'salt 20']);
    expect(server.calls).toHaveLength(4);
  });

  it('saved again as it is, twice: refused again, the others stay once', async () => {
    server.refuse = noOil;
    await fill(THREE); await save(); await save(); await save();
    expect(booked()).toEqual(['rice 50', 'salt 20']);
  });

  it('taken off the bill: Finish sends nothing more', async () => {
    server.refuse = noOil;
    await fill(THREE); await save();
    await removeLine(1);
    expect(button('Close')).toBeTruthy();
    expect(text()).not.toContain('Save again');
    await save();
    expect(booked()).toEqual(['rice 50', 'salt 20']);
    expect(server.calls).toHaveLength(3);
  });

  it('what the lines share is locked, and so are the saved lines', async () => {
    server.refuse = noOil;
    await fill(THREE); await save();
    const locked = (label) => { let e = find((p) => p['aria-label'] === label || p.id === label); e = Array.isArray(e) ? e : [e]; return e.map((x) => { for (let n = x; n; n = n.parentNode) if (n.nodeName === 'FIELDSET' && props(n)?.disabled) return true; return false; }); };
    expect(locked('pf-supplier')).toEqual([true]);
    expect(locked('pf-billno')).toEqual([true]);
    expect(locked('Line total')).toEqual([true, false, true]);
  });

  it('a part payment is spread once', async () => {
    server.refuse = noOil;
    await fill(THREE); await set('pf-paidnow', '100'); await save();
    await set('Line total', '90', 1); await save();
    const paid = Object.fromEntries([...server.rows.values()].map((p) => [p.linked_product_id, p.paid_amount]));
    expect(paid).toEqual({ rice: 50, oil: 50, salt: 0 });
    expect([...server.rows.values()].every((p) => p.payment_type === 'CREDIT')).toBe(true);
  });
});

describe('what belongs to the whole bill', () => {
  it('the round off is on one line only, whichever line is sent last', async () => {
    await act(async () => root.unmount());
    server.gst = true; server.business = { gst_no: '32CCCCC2222C1Z7', state: 'Kerala', tax_mode: 'EXCLUSIVE' };
    for (const refused of ['oil', 'salt']) {   // salt is the last line: it carries it
      server.rows.clear(); server.calls = [];
      server.refuse = (p) => (p.linked_product_id === refused ? 'no' : null);
      await open();
      await fill(THREE);
      await act(async () => props(find((p) => /round/i.test(p['aria-label'] || p.id || '') && p.onChange)[0]).onChange({ target: { value: '0.4' } }));
      await save();
      server.refuse = null; await save();
      expect([...server.rows.values()].map((p) => p.billGst?.p_round_off).filter(Boolean), refused).toEqual([0.4]);
      expect(server.rows.size).toBe(3);
      if (refused === 'oil') await act(async () => root.unmount());
    }
  });

  it('a new selling price chosen at the first Save is set once the whole bill is in', async () => {
    Object.assign(PRODUCTS[0], { costPrice: 45, sellingPrice: 60 });
    const everywhere = (test) => all(document.body, test);
    server.refuse = noOil;
    await fill(THREE); await save();
    const box = everywhere((p, el) => el.nodeName === 'INPUT' && /selling price/i.test(p['aria-label'] || ''))[0];
    await act(async () => props(box).onChange({ target: { value: '70' } }));
    await act(async () => props(everywhere((p) => p['data-testid'] === 'price-change-confirm')[0]).onClick()); await wait();
    expect(server.prices).toEqual([]);
    await set('Line total', '90', 1); await save();
    expect(server.prices).toEqual([['rice', 70]]);
    delete PRODUCTS[0].costPrice; delete PRODUCTS[0].sellingPrice;
  });
});

describe('a line whose answer was lost', () => {
  it.each([['after it was saved', 'after'], ['before it was saved', 'before']])('%s: Save again books it once', async (_n, when) => {
    let once = true;
    server.lose = (p) => (p.linked_product_id === 'oil' && once ? ((once = false), when) : null);
    await fill(THREE); await save();
    expect(states()).toEqual(['Saved', 'Not confirmed. Press Save again', 'Saved']);
    await save();
    expect(booked()).toEqual(['oil 200', 'rice 50', 'salt 20']);
  });

  it('then refused: the row itself decides; unreadable stays unconfirmed', async () => {
    let once = true;
    server.lose = (p) => (p.linked_product_id === 'oil' && once ? ((once = false), 'after') : null);
    await fill(THREE); await save();
    server.refuse = () => 'signed out'; server.unread = true;
    await save();
    expect(states()).toContain('Not confirmed. Press Save again');
    server.unread = false;
    await save();
    expect(booked()).toEqual(['oil 200', 'rice 50', 'salt 20']);
    expect(new Set(server.calls.filter((p) => p.linked_product_id === 'oil').map((p) => p.id)).size).toBe(1);
  });
});

const FOUR = [['rice', 100], ['oil', 100], ['salt', 120]];
const noOil100 = (p) => (p.linked_product_id === 'oil' && p.total_amount === 100 ? 'no' : null);

describe('the money of a bill saved in parts is what the books say', () => {
  it.each([['150', { paid: 150, owed: 70 }], ['250', { paid: 220, owed: 0 }]])('part payment %s, the refused item taken off: its share is recorded on the items that stay', async (typed, want) => {
    server.refuse = noOil100;
    await fill(FOUR); await set('pf-paidnow', typed); await save();
    await removeLine(1);
    expect(shown('after-save')).toContain(`Paid₹${want.paid}.00`);
    expect(shown('after-save')).toContain(`Owed to supplier₹${want.owed}.00`);
    expect(button(' paid and close')).toBeTruthy();
    await save();
    expect(books()).toEqual(want);
  });

  it('part payment, the refused item made smaller: the rest of the money goes to the other items', async () => {
    server.refuse = noOil100;
    await fill(FOUR); await set('pf-paidnow', '250'); await save();
    await set('Line total', '20', 1); await save();
    expect(books()).toEqual({ paid: 240, owed: 0 });
  });

  it('cash bill, the refused item corrected upwards: the screen says what the books will say', async () => {
    server.refuse = noOil100;
    await fill(FOUR); await set('pf-paidnow', '320'); await save();
    await set('Line total', '102.5', 1);
    expect(shown('after-save')).toContain('Paid₹322.50');
    expect(shown('after-save')).toContain('Owed to supplier₹0.00');
    expect(text()).not.toContain('Pending');
    await save();
    expect(books()).toEqual({ paid: 322.5, owed: 0 });
    expect(bills()).toBe(1);
  });

  it('cash bill, less paid for the corrected item: typed again, and said before the press', async () => {
    server.refuse = noOil100;
    await fill(FOUR); await set('pf-paidnow', '320'); await save();
    await set('Line total', '102.5', 1); await set('pf-paidnow', '320');
    expect(shown('after-save')).toContain('Paid₹320.00');
    expect(shown('after-save')).toContain('Owed to supplier₹2.50');
    expect(text()).toContain('The item left is saved as a separate credit bill: ₹102.50, paid ₹100.00, owed ₹2.50.');
    await save();
    expect(books()).toEqual({ paid: 320, owed: 2.5 });
  });

  it('cash bill, two items left and the money covers only one: both go on the credit bill, and that is said', async () => {
    server.refuse = (p) => (p.linked_product_id !== 'rice' ? 'no' : null);
    await fill([['rice', 100], ['oil', 60], ['salt', 120]]); await save();
    await set('pf-paidnow', '210');
    expect(text()).toContain('The 2 items left are saved as a separate credit bill: ₹180.00, paid ₹110.00, owed ₹70.00.');
    server.refuse = null; await save();
    const credit = [...server.rows.values()].filter((x) => x.payment_type === 'CREDIT');
    expect(credit.map((x) => [x.linked_product_id, x.total_amount, x.paid_amount])).toEqual([['oil', 60, 60], ['salt', 120, 50]]);
    expect(new Set(credit.map((x) => x.bill_id)).size).toBe(1);
  });

  it('a second item later: it goes on the credit bill there is, also after more than ten minutes', async () => {
    server.refuse = (p) => (p.linked_product_id !== 'rice' ? 'no' : null);
    await fill([['rice', 100], ['oil', 60], ['salt', 120]]); await save();
    await set('pf-paidnow', '130');
    server.refuse = (p) => (p.linked_product_id === 'salt' ? 'no' : null); await save();
    expect(text()).toContain('The item left is saved on the credit bill: ₹120.00, paid ₹0.00, owed ₹120.00.');
    await set('pf-paidnow', '280');
    expect(text()).toContain('The item left is saved on the credit bill: ₹120.00, paid ₹120.00.');
    server.refuse = null; server.late = true; await save();
    const credit = [...server.rows.values()].filter((x) => x.payment_type === 'CREDIT');
    expect(credit.map((x) => x.linked_product_id)).toEqual(['oil', 'salt']);
    expect(new Set(credit.map((x) => x.bill_id)).size).toBe(1);
    expect(bills()).toBe(2);
    expect(books()).toEqual({ paid: 280, owed: 0 });
  });

  it('less than what is already paid cannot be typed', async () => {
    server.refuse = noOil100;
    await fill(FOUR); await save(); await set('pf-paidnow', '50');
    expect(text()).toContain('₹220.00 of this bill is already paid');
    await save();
    expect(server.calls).toHaveLength(3);
  });

  it('credit bill with the full total typed, one item refused: all of it is recorded', async () => {
    server.refuse = noOil100;
    await fill(FOUR); await act(async () => props(button('Pay the supplier later')).onClick());
    await set('pf-paidnow', '320'); await save();
    server.refuse = null; await save();
    expect(books()).toEqual({ paid: 320, owed: 0 });
  });

  it('credit bill with the full total typed, saved at the first try: it is recorded as paid', async () => {
    await fill(FOUR); await act(async () => props(button('Pay the supplier later')).onClick());
    await set('pf-paidnow', '320'); await save();
    expect(books()).toEqual({ paid: 320, owed: 0 });
    expect([...server.rows.values()].map((p) => p.payment_type)).toEqual(['CREDIT', 'CREDIT', 'CREDIT']);
  });

  it('the same bills without that: credit with nothing typed owes all, cash with the total typed is cash', async () => {
    await fill(FOUR); await act(async () => props(button('Pay the supplier later')).onClick()); await save();
    expect(books()).toEqual({ paid: 0, owed: 320 });
    server.rows.clear();
    await act(async () => root.unmount());
    await open(); await fill(FOUR); await set('pf-paidnow', '320'); await save();
    expect([...server.rows.values()].map((p) => [p.payment_type, p.paid_amount])).toEqual(Array(3).fill(['CASH', undefined]));
  });

  it('the payment gets no answer: it is not sent twice', async () => {
    server.refuse = noOil100; server.payAnswer = { message: 'Failed to fetch' };
    await fill(FOUR); await set('pf-paidnow', '150'); await save();
    await removeLine(1); await save();
    expect(server.pays).toEqual([['salt', 50]]);
    expect(server.told.join(' ')).toContain('could not be confirmed');
  });
});

describe('a refusal is never taken on its word', () => {
  it('booked, but the answer was a refusal: the row decides, and it is not booked again', async () => {
    let once = true;
    server.lose = (p) => (p.linked_product_id === 'oil' && once ? ((once = false), 'refused') : null);
    await fill(THREE); await save();
    expect(booked()).toEqual(['oil 200', 'rice 50', 'salt 20']);
    await save();
    expect(server.rows.size).toBe(3);
  });
});

describe('one bill, also when the rest comes later', () => {
  it('corrected after more than ten minutes: it joins the bill', async () => {
    server.refuse = noOil;
    await fill(THREE); await save();
    server.late = true;
    await set('Line total', '90', 1); await save();
    expect(server.rows.size).toBe(3);
    expect(bills()).toBe(1);
    expect(server.reads, 'the list is read again after the join').toBeGreaterThan(0);
  });
});

describe('the first item was the unconfirmed one', () => {
  it('and it lands after more than ten minutes: still one bill', async () => {
    let once = true;
    server.lose = (p) => (p.linked_product_id === 'rice' && once ? ((once = false), 'before') : null);
    await fill(THREE); await save();
    server.late = true; await save();
    expect(server.rows.size).toBe(3);
    expect(bills()).toBe(1);
  });
});

describe('leaving with half a bill', () => {
  it('asks, and stays when told to; before anything is saved it does not ask', async () => {
    server.refuse = noOil;
    await fill(THREE); await save();
    confirm.mockReturnValue(false);
    await act(async () => props(button('Bills')).onClick());
    expect(confirm.mock.calls.at(-1)[0]).toContain('2 items of this bill are saved');
    expect(states()).toEqual(['Saved', 'Saved']);
    confirm.mockReturnValue(true);
    await act(async () => props(button('Bills')).onClick());
    expect(states()).toEqual([]);
    confirm.mockClear();
  });

  it('nothing saved yet: no question', async () => {
    await fill([['rice', 50]]);
    await act(async () => props(button('Bills')).onClick());
    expect(confirm).not.toHaveBeenCalled();
  });

  it('a menu link asks too', async () => {
    server.refuse = noOil;
    await fill(THREE); await save();
    confirm.mockReturnValue(false);
    await act(async () => { go('/clients'); });
    expect(confirm).toHaveBeenCalled();
    expect(states()).toEqual(['Saved', 'Saved']);
  });
});

describe('the form closes a moment after "Saved"', () => {
  const pause = (ms) => act(async () => { await new Promise((r) => { setTimeout(r, ms); }); });
  const formOpen = () => find((p) => p.id === 'pf-supplier').length > 0;
  /** Timers of 700 ms still waiting. */
  const spyTimers = () => {
    const waiting = new Set(); const set0 = globalThis.setTimeout; const clear0 = globalThis.clearTimeout;
    vi.stubGlobal('setTimeout', (fn, ms, ...a) => { const id = set0(() => { waiting.delete(id); fn(...a); }, ms); if (ms === 700) waiting.add(id); return id; });
    vi.stubGlobal('clearTimeout', (id) => { waiting.delete(id); clear0(id); });
    return waiting;
  };

  it('by itself', async () => {
    await fill([['rice', 50]]); await save();
    expect(formOpen()).toBe(true);
    await pause(750);
    expect(formOpen()).toBe(false);
  });

  it('the page is left before that: no timer stays behind', async () => {
    const waiting = spyTimers();
    await fill([['rice', 50]]); await save();
    expect(waiting.size).toBe(1);
    await act(async () => { go('/clients'); });
    expect(waiting.size).toBe(0);
  });

  it('closed by hand and opened again at once: the new form stays open', async () => {
    await fill([['rice', 50]]); await save();
    await act(async () => props(button('Bills')).onClick());
    expect(formOpen()).toBe(false);
    await act(async () => { go('/purchases?new=1'); }); await wait();
    expect(formOpen()).toBe(true);
    await pause(750);
    expect(formOpen()).toBe(true);
  });

  /** Save, the answer is slow, "Bills" is pressed; then a new form, being typed in. Returns: the old answer comes. */
  const leaveWhileSaving = async (lines = [['rice', 50]]) => {
    let answer; server.hold = new Promise((r) => { answer = r; });
    await fill(lines); await save();
    await act(async () => props(button('Bills')).onClick());
    expect(window.confirm).toHaveBeenCalledTimes(1);
    expect(window.confirm.mock.calls[0][0]).toContain('still being saved');
    await act(async () => { go('/purchases?new=1'); }); await wait();
    await set('pf-supplier', 'sup');
    return async () => { await act(async () => answer()); await wait(); await pause(750); };
  };
  const typed = () => props(find((p) => p.id === 'pf-supplier')[0]).value;

  it('left while it was being saved: the late answer does not close the new form, and is told', async () => {
    const answer = await leaveWhileSaving();
    await answer();
    expect(booked()).toEqual(['rice 50']);
    expect(formOpen() && typed()).toBe('sup');
    expect(server.told).toContain('The purchase you left is saved.');
  });

  it('left while it was being saved, and refused: said for the purchase that was left', async () => {
    const answer = await leaveWhileSaving();
    server.refuse = () => 'too much';
    await answer();
    expect(formOpen() && typed()).toBe('sup');
    expect(globalThis.alert.mock.calls.at(-1)[0]).toMatch(/too much[^]*purchase you left[^]*enter it again/);
  });

  it('left, and one of three saved: the items that failed are named', async () => {
    const answer = await leaveWhileSaving(THREE);
    server.refuse = (p) => (p.linked_product_id === 'rice' ? null : 'too much');
    await answer();
    const said = globalThis.alert.mock.calls.at(-1)[0];
    expect(said).toContain('2 item(s) failed to save: Oil, Salt.');
    expect(said).toContain('1 item(s) of it are saved. To add the others');
  });

  it('left, and no clear answer for some: those are named too', async () => {
    const answer = await leaveWhileSaving(THREE);
    server.unread = true;
    server.lose = (p) => p.linked_product_id === 'oil';
    server.refuse = (p) => (p.linked_product_id === 'salt' ? 'too much' : null);
    await answer();
    expect(globalThis.alert.mock.calls.at(-1)[0]).toMatch(/could not be confirmed \(Oil/);
  });

  it('left, and it only reached this computer: that is what is said', async () => {
    const answer = await leaveWhileSaving(THREE);
    server.queue = () => true;
    await answer();
    expect(server.told).toContain('The purchase you left is kept on this computer and will be sent.');
    expect(server.told.join(' ')).not.toContain('is saved');
  });

  it('left, and part of it only reached this computer: both are said', async () => {
    const answer = await leaveWhileSaving(THREE);
    server.queue = (p) => p.linked_product_id === 'salt';
    await answer();
    expect(server.told).toContain('The purchase you left is saved, except Salt: kept on this computer and will be sent.');
  });

  /** Rice went into this computer's queue at the first Save, Oil was refused; then Oil goes out again and the form is left. */
  const leaveTheSecondSave = async () => {
    let answer;
    server.queue = (p) => p.linked_product_id === 'rice'; server.refuse = noOil;
    await fill([['rice', 50], ['oil', 200]]); await save();
    expect(states()).toEqual(['Kept on this computer']);
    server.hold = new Promise((r) => { answer = r; });
    await set('Line total', '90', 1); await save();
    await act(async () => props(button('Bills')).onClick());
    return async () => { await act(async () => answer()); await wait(); await pause(750); };
  };

  it('left, and an item of the Save before still waits here: it is named', async () => {
    const answer = await leaveTheSecondSave(); await answer();
    expect(server.told).toContain('The purchase you left is saved, except Rice: kept on this computer and will be sent.');
    expect(server.told).not.toContain('The purchase you left is saved.');
  });

  it('left, and the item of the Save before has reached the server: "saved" as ever', async () => {
    const answer = await leaveTheSecondSave();
    const rice = server.calls[0]; server.rows.set(rice.id, { ...rice, bill_id: rice.id });
    await answer();
    expect(server.told).toContain('The purchase you left is saved.');
  });

  it('left, and now every item waits here: kept, all of it', async () => {
    const answer = await leaveTheSecondSave(); server.queue = () => true; await answer();
    expect(server.told).toContain('The purchase you left is kept on this computer and will be sent.');
  });

  it('left, and refused again: the item that waits here is not counted as only saved', async () => {
    const answer = await leaveTheSecondSave(); server.refuse = (p) => (p.linked_product_id === 'oil' ? 'too much' : null); await answer();
    expect(globalThis.alert.mock.calls.at(-1)[0]).toContain('1 item(s) of it are saved, 1 of them only on this computer until sent.');
  });

  it('the next form says why Save waits, and only while it does', async () => {
    const answer = await leaveWhileSaving();
    expect(text()).toContain('The purchase you left is still being saved.');
    await answer();
    expect(text()).not.toContain('still being saved');
  });

  it('"no" to the question: the form stays and closes after "Saved" as ever', async () => {
    let answer; server.hold = new Promise((r) => { answer = r; });
    window.confirm.mockReturnValue(false);
    await fill([['rice', 50]]); await save();
    await act(async () => props(button('Bills')).onClick());
    expect(formOpen()).toBe(true);
    await act(async () => answer()); await wait(); await pause(750);
    expect(formOpen()).toBe(false);
  });
});

describe('an item that only reached this computer is not called saved', () => {
  const press = () => find((p) => p.type === 'submit')[0].textContent;
  it('the button after the save, and "Saved" as ever when the server has it', async () => {
    server.queue = () => true;
    await fill([['rice', 50]]); await save();
    expect(press()).toBe('Kept on this computer');
  });
  const green = () => String(props(find((p) => p.type === 'submit')[0]).className).includes('save-btn-saved');
  const KEPT = /kept on this computer and will be sent/;
  it('no green button, and a message that stays after the form has closed', async () => {
    server.queue = () => true;
    await fill([['rice', 50]]); await save();
    expect(green()).toBe(false);
    await act(async () => { await new Promise((r) => { setTimeout(r, 750); }); });
    expect(find((p) => p.type === 'submit')).toEqual([]);
    expect(server.told.filter((t) => KEPT.test(t))).toEqual(['The purchase is kept on this computer and will be sent.']);
  });
  it('one item of two: the message says a part', async () => {
    server.queue = (p) => p.linked_product_id === 'salt';
    await fill([['rice', 50], ['salt', 20]]); await save();
    expect(green()).toBe(false);
    expect(server.told.filter((t) => KEPT.test(t))).toEqual(['Part of the purchase is kept on this computer and will be sent.']);
  });
  it('on the desktop app, where everything is queued first: the clock, and no message', async () => {
    server.desktop = true; server.queue = () => true;
    await fill([['rice', 50]]); await save();
    expect([press(), green()]).toEqual(['Kept on this computer', false]);
    expect(server.told.filter((t) => KEPT.test(t))).toEqual([]);
  });
  it('all on the server: "Saved"', async () => {
    await fill([['rice', 50]]); await save();
    expect([press(), green()]).toEqual(['Saved', true]);
    expect(server.told.filter((t) => KEPT.test(t))).toEqual([]);
  });
  it('refused a second time: the item kept at the first Save is still told', async () => {
    server.queue = (p) => p.linked_product_id === 'rice'; server.refuse = noOil;
    await fill([['rice', 50], ['oil', 200]]); await save(); await save();
    expect(alert.mock.calls).toHaveLength(2);
    for (const [words] of alert.mock.calls) expect(words).toContain('1 item(s) of this bill are saved and marked "Saved" or "Kept on this computer"');
  });
  it('beside its line, when another item was refused', async () => {
    server.queue = (p) => p.linked_product_id === 'salt'; server.refuse = noOil;
    await fill(THREE); await save();
    expect(states()).toEqual(['Saved', 'Kept on this computer']);
    expect(alert.mock.calls[0][0]).toContain('marked "Saved" or "Kept on this computer"');
    await set('Line total', '90', 1); await save();
    expect(server.rows.size).toBe(2);   // the queued one is still only here
    expect(press()).toBe('Kept on this computer');
  });
  const told = () => server.told.filter((t) => KEPT.test(t));
  /** Rice waits on this computer, Oil is refused; then the server gets Rice, or not. */
  const riceWaits = async ({ arrives = false } = {}) => {
    server.queue = (p) => p.linked_product_id === 'rice'; server.refuse = noOil;
    await fill([['rice', 50], ['oil', 200]]);
    await save();
    expect(states()).toEqual(['Kept on this computer']);
    const rice = server.calls[0];
    if (arrives) server.rows.set(rice.id, { ...rice, bill_id: rice.id });
    await set('Line total', '90', 1);
  };
  it('one refused, then kept too: every item waits, so it is the purchase, not a part of it', async () => {
    await riceWaits();
    server.queue = () => true; await save();
    expect(told()).toEqual(['The purchase is kept on this computer and will be sent.']);
  });
  it('one refused, then on the server, the other still waiting: a part', async () => {
    await riceWaits(); await save();
    expect(press()).toBe('Kept on this computer');
    expect(told()).toEqual(['Part of the purchase is kept on this computer and will be sent.']);
  });
  it('the waiting item reached the server before Save again: "Saved", and no message', async () => {
    await riceWaits({ arrives: true }); await save();
    expect([press(), green(), states()]).toEqual(['Saved', true, ['Saved', 'Saved']]);
    expect(told()).toEqual([]);
    expect(server.calls.filter((p) => p.linked_product_id === 'rice')).toHaveLength(1);
  });
  it('the waiting item reached the server, the other is kept now: a part', async () => {
    await riceWaits({ arrives: true });
    server.queue = () => true; await save();
    expect(told()).toEqual(['Part of the purchase is kept on this computer and will be sent.']);
    expect(states()).toEqual(['Saved', 'Kept on this computer']);
  });
  it.each([[true, /not recorded yet: open the bill and record/], [false, /not recorded yet: the bill is still waiting to be sent/]])('the rest of "Paid now" is not recorded by itself; the waiting item on the server: %s', async (arrives, words) => {
    server.queue = (p) => p.linked_product_id === 'rice'; server.refuse = noOil;
    await fill([['oil', 200], ['rice', 50]]); await set('pf-paidnow', '100'); await save();
    const rice = server.calls.find((p) => p.linked_product_id === 'rice');
    if (arrives) server.rows.set(rice.id, { ...rice, bill_id: rice.id });
    await set('Line total', '60', 0); await save();
    expect(server.pays).toEqual([]);
    expect(server.told.filter((t) => words.test(t))).toHaveLength(1);
  });

  describe('the button and the box say before the press what the page does with the rest of "Paid now"', () => {
    const CLOSE = 'Close. ₹50.00 paid not recorded';
    const NOTE = '₹50.00 of "Paid now" will not be recorded: an item of this bill was kept on this computer. When the bill is on the server, open it and record the payment there.';
    const idle = () => act(async () => { await new Promise((r) => { setTimeout(r, 1550); }); });
    const unrecorded = () => server.told.filter((t) => /not recorded yet/.test(t));
    const lands = (id) => { const p = server.calls.find((c) => c.linked_product_id === id); server.rows.set(p.id, { ...p, bill_id: p.id }); };
    /** 100 is typed. Oil takes it and is refused; Rice goes through, or waits here. */
    const oilRefused = async ({ waits = true } = {}) => {
      if (waits) server.queue = (p) => p.linked_product_id === 'rice';
      server.refuse = (p) => (p.linked_product_id === 'oil' && p.total_amount > 100 ? 'too much' : null);
      await fill([['oil', 200], ['rice', 50]]); await set('pf-paidnow', '100'); await save();
    };

    it.each([[false], [true]])('browser, the refused item taken off, the other waits here (on the server by now: %s): not recorded, said on both', async (arrives) => {
      await oilRefused(); if (arrives) lands('rice');
      await removeLine(0); await idle();
      expect(press()).toBe(CLOSE);
      expect(shown('not-recorded')).toBe(NOTE);
      expect(shown('after-save')).toBeUndefined();
      expect(shown('in-books')).toContain('Owed to supplier₹50.00');
      expect(text()).not.toContain('all that is recorded as paid');
      await save();
      expect(server.pays).toEqual([]);
      expect(unrecorded()).toHaveLength(1);
    });

    it('browser, the refused item made smaller: the figures after the press leave it out', async () => {
      await oilRefused();
      await set('Line total', '60', 0); await idle();
      expect(press()).toBe('Save again · 1 item left');
      expect(shown('after-save')).toContain('Paid₹60.00');
      expect(shown('after-save')).toContain('Owed to supplier₹50.00');
      expect(shown('not-recorded')).toBe(NOTE.replace('50.00', '40.00'));
      await save();
      expect(server.pays).toEqual([]);
      expect(unrecorded()).toEqual([expect.stringContaining('40')]);
    });

    it('browser, the waiting item was seen on the server at an earlier press: recorded', async () => {
      await oilRefused(); lands('rice'); await save();   // Oil refused again
      await removeLine(0); await idle();
      expect(press()).toBe('Record ₹50.00 paid and close');
      expect(shown('after-save')).toContain('Owed to supplier₹0.00');
      expect(shown('not-recorded')).toBeUndefined();
      await save();
      expect(server.pays).toEqual([['rice', 50]]);
      expect(unrecorded()).toEqual([]);
    });

    it('browser, nothing waits: recorded', async () => {
      await oilRefused({ waits: false });
      await removeLine(0); await idle();
      expect(press()).toBe('Record ₹50.00 paid and close');
      expect(shown('not-recorded')).toBeUndefined();
      await save();
      expect(server.pays).toEqual([['rice', 50]]);
    });

    it('browser, the item waits here and all of "Paid now" went with it: nothing to say', async () => {
      server.queue = (p) => p.linked_product_id === 'rice'; server.refuse = noOil;
      await fill([['rice', 50], ['oil', 200]]); await set('pf-paidnow', '40'); await save();
      await removeLine(1); await idle();
      expect(press()).toBe('Close. Every item is saved');
      expect(shown('not-recorded')).toBeUndefined();
      await save();
      expect(unrecorded()).toEqual([]);
    });

    it('desktop app, the item waits here: the payment goes into the queue behind it', async () => {
      server.desktop = true; await oilRefused();
      await removeLine(0); await idle();
      expect(press()).toBe('Record ₹50.00 paid and close');
      expect(shown('after-save')).toContain('Owed to supplier₹0.00');
      expect(shown('not-recorded')).toBeUndefined();
      await save();
      expect(server.pays.map(([, amount]) => amount)).toEqual([50]);
      expect(unrecorded()).toEqual([]);
    });
  });

  describe('and its new selling price is refused', () => {
    beforeEach(() => { Object.assign(PRODUCTS[0], { costPrice: 45, sellingPrice: 60 }); server.priceAnswer = { error: { message: 'not allowed' } }; });
    afterEach(() => { delete PRODUCTS[0].costPrice; delete PRODUCTS[0].sellingPrice; });
    const saveWithPrice = async (lines) => {
      const everywhere = (test) => all(document.body, test);
      await fill(lines); await save();
      await act(async () => props(everywhere((p, el) => el.nodeName === 'INPUT' && /selling price/i.test(p['aria-label'] || ''))[0]).onChange({ target: { value: '70' } }));
      await act(async () => props(everywhere((p) => p['data-testid'] === 'price-change-confirm')[0]).onClick()); await wait();
      return alert.mock.calls.map(([t]) => t);
    };
    const NOT_UPDATED = 'These selling prices were not updated:\n\nRice: not allowed';
    it('all of it kept here: that is said, not "saved"', async () => {
      server.queue = () => true;
      expect(await saveWithPrice([['rice', 50]])).toEqual([`The purchase is kept on this computer and will be sent. ${NOT_UPDATED}`]);
    });
    it('a part kept here: a part', async () => {
      server.queue = (p) => p.linked_product_id === 'salt';
      expect(await saveWithPrice([['rice', 50], ['salt', 20]])).toEqual([`Part of the purchase is kept on this computer and will be sent. ${NOT_UPDATED}`]);
    });
    it('on the server: "saved" as ever', async () => {
      expect(await saveWithPrice([['rice', 50]])).toEqual(['The purchase is saved, but these selling prices were not updated:\n\nRice: not allowed']);
    });
  });
});

describe('the rest of "Paid now" is paid once, also when "New selling prices" is clicked twice', () => {
  beforeEach(() => { Object.assign(PRODUCTS[1], { costPrice: 45, sellingPrice: 80 }); });
  afterEach(() => { vi.useRealTimers(); delete PRODUCTS[1].costPrice; delete PRODUCTS[1].sellingPrice; });
  const confirm = () => all(document.body, (p) => p['data-testid'] === 'price-change-confirm')[0];
  const pass = (ms) => act(async () => { await vi.advanceTimersByTimeAsync(ms); });
  /** 100 is typed for Oil and Rice. Oil is refused, then made smaller: 40 of the 100 is left for Rice. */
  const lastItem = async () => {
    server.refuse = noOil;
    await fill([['oil', 200], ['rice', 100]]); await set('pf-paidnow', '100');
    await save(); await act(async () => props(confirm()).onClick()); await wait();
    expect(booked()).toEqual(['rice 100']);
    await set('Line total', '60', 0);
    await act(async () => { await new Promise((r) => { setTimeout(r, 1550); }); });
    await save();
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
  };
  const once = () => {
    expect(server.pays).toEqual([['rice', 40]]);
    expect(books()).toEqual({ paid: 100, owed: 60 });
    expect(booked()).toEqual(['oil 60', 'rice 100']);
  };

  describe.each([['an instant server', 0], ['a slow server', 400]])('%s', (_n, slow) => {
    const press = async () => {
      if (slow) server.hold = new Promise((r) => { setTimeout(r, slow); });
      await act(async () => props(confirm()).onClick());
      await pass(slow);
    };
    it('a second click before the screen has changed', async () => {
      await lastItem();
      if (slow) server.hold = new Promise((r) => { setTimeout(r, slow); });
      const { onClick } = props(confirm());
      await act(async () => { onClick(); onClick(); });
      await pass(slow); await pass(slow);
      vi.useRealTimers(); for (let i = 0; i < 10; i += 1) await wait();   // a second save would come a moment later
      once();
    });
    it.each([[0], [300], [699]])('a click %s ms after it was saved: the button says "Saved" and takes none', async (ms) => {
      await lastItem(); await press();
      once();
      expect(shown('in-books')).toContain('Owed to supplier₹60.00');   // the form counts the payment as the bill's
      await pass(ms);
      const again = confirm();
      expect(again.textContent).toBe('Saved');
      expect(props(again).disabled).toBe(true);
      await act(async () => props(again).onClick()); await pass(slow);
      once();
    });
  });
});
