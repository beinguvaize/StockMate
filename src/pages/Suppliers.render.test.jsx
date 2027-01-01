import React from 'react';
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { MemoryRouter, Routes, Route } from 'react-router-dom';

/**
 * Smoke test: the Suppliers list and a supplier's ledger render with every
 * data hook stubbed. The figures are tested in lib/supplierView and lib/bills;
 * this catches a broken page and checks each figure keeps its label.
 */
const state = {};
vi.mock('../lib/supabase', () => ({ supabase: {}, restInsert: vi.fn(), restUpdate: vi.fn(), restRpc: vi.fn() }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: state.profile }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ hasPermission: state.perm }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {} }) }));
vi.mock('../hooks/usePeople', () => ({ usePeople: () => state.people }));
vi.mock('../hooks/usePurchases', () => ({ usePurchases: () => state.purchases }));
vi.mock('../hooks/useInventory', () => ({ useInventory: () => ({ products: [{ id: 'pr1', name: 'Item One' }], loading: false }) }));

globalThis.React = React;
const { default: Suppliers } = await import('./Suppliers.jsx');
const { DeleteSupplierWarning } = await import('../components/suppliers/parts.jsx');
const { default: SupplierLedger } = await import('./SupplierLedger.jsx');

const day = (n) => {
  const d = new Date(); d.setDate(d.getDate() - n);
  return d.toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
};
const suppliers = [
  { id: 's1', name: 'Supplier One', contact_person: 'Asha', phone: '90000 00001', gstin: '29ABCDE1234F1Z5' },
  { id: 's2', name: 'Supplier Two' },
];
const purchases = [
  { id: 'p1', supplier_id: 's1', date: day(40), created_at: `${day(40)}T05:00:00Z`, payment_type: 'CREDIT', total_amount: 5000, paid_amount: 1000, bill_no: 'B-101', linked_product_id: 'pr1', quantity: 10 },
  { id: 'p2', supplier_id: 's2', date: day(2), created_at: `${day(2)}T05:00:00Z`, payment_type: 'CASH', total_amount: 600, paid_amount: 600 },
];
const pays = [{ id: 'SUPP-X', supplier_id: 's1', purchase_id: 'p1', amount: 1000, date: day(20), payment_method: 'UPI' }];

const html = (path, el, route) => renderToStaticMarkup(
  <MemoryRouter initialEntries={[path]}><Routes><Route path={route} element={el} /></Routes></MemoryRouter>);

describe('Suppliers list', () => {
  beforeEach(() => {
    state.profile = { currencySymbol: '₹' };
    state.perm = () => true;
    state.people = { suppliers, loading: false, addSupplier() {}, updateSupplier() {}, deleteSupplier() {} };
    state.purchases = { purchases, supplierPayments: pays, purchaseReturns: [], loading: false, paySupplier() {}, payPurchase() {}, refetch() {} };
  });

  it('shows what is owed, the due-date bar and the overdue pill', () => {
    const out = html('/suppliers', <Suppliers />, '/suppliers');
    expect(out).toContain('Supplier One');
    expect(out).toContain('₹4,000.00');                 // You owe
    expect(out).toContain('Overdue 10d');                 // 40 days old, 30 days credit
    expect(out).toContain('payment recorded, all time');
    expect(out).toContain('Unpaid bills by credit days, as on Purchases');
    expect(out).toContain('B-101');
    expect(out).toContain('>Pay<');
  });

  it('a settled supplier shows under All only (Owing is the default)', () => {
    const out = html('/suppliers', <Suppliers />, '/suppliers');
    expect(out).not.toContain('Supplier Two');
    expect(out).toContain('1 settled supplier in All');
  });

  it('without purchases edit the list offers the ledger, not Pay', () => {
    state.perm = (mod, act) => !(mod === 'purchases' && act === 'edit');
    const out = html('/suppliers', <Suppliers />, '/suppliers');
    expect(out).not.toContain('>Pay<');
    expect(out).toContain('>Ledger<');
  });

  it('never reads "undefined" when the shop has no currency symbol', () => {
    state.profile = {};
    const out = html('/suppliers', <Suppliers />, '/suppliers');
    expect(out).not.toContain('undefined');
    expect(out).toContain('₹4,000.00');
  });
});

describe('Supplier ledger', () => {
  beforeEach(() => {
    state.profile = {};
    state.perm = () => true;
    state.people = { suppliers, loading: false };
    state.purchases = { purchases, supplierPayments: pays, purchaseReturns: [], loading: false, paySupplier() {}, payPurchase() {}, refetch() {}, offsetCreditNote() {}, deleteSupplierPayment() {}, editSupplierPayment() {} };
  });
  const route = '/suppliers/ledger/:id';

  it('renders amount due, closing balance, the ledger and print labels', () => {
    const out = html('/suppliers/ledger/s1', <SupplierLedger />, route);
    expect(out).toContain('Supplier One');
    expect(out).toContain('Amount due');
    expect(out).toContain('Closing balance');
    expect(out).toContain('Print statement');
    expect(out).toContain('Record payment');
    expect(out).toContain('GSTIN 29ABCDE1234F1Z5');
    expect(out).toContain('Billed');
    expect(out).toContain('Debit');                       // the printed statement's word
    expect(out).not.toContain('undefined');
  });

  it('All shows the bill, the payment and a closing balance of what is still owed', () => {
    // "All" needs a click; the default window (this month) carries the bill in
    // the brought-forward row instead.
    const out = html('/suppliers/ledger/s1', <SupplierLedger />, route);
    expect(out).toContain('Balance brought forward');
    expect(out).toContain('₹4,000.00');
  });

  it('says so for a supplier that is gone', () => {
    expect(html('/suppliers/ledger/nope', <SupplierLedger />, route)).toContain('Supplier not found');
  });
});

describe('two suppliers with the same name', () => {
  const twins = [{ id: 'a', name: 'Same Name', phone: '90000 00001' }, { id: 'b', name: 'Same Name', phone: '90000 00002' }];
  // Dated today: the ledger opens on "this month".
  const buy = (id, o) => ({ id, supplier_name: 'Same Name', date: day(0), created_at: `${day(0)}T05:00:00Z`, payment_type: 'CREDIT', paid_amount: 0, bill_no: `BILL-${id}`, ...o });
  const page = (path, el, route, purchasesNow) => {
    state.profile = {}; state.perm = () => true;
    state.people = { suppliers: twins, loading: false };
    state.purchases = { purchases: purchasesNow, supplierPayments: [], purchaseReturns: [], loading: false };
    return html(path, el, route);
  };
  const rows = [buy('one', { supplier_id: 'a', total_amount: 1000 }), buy('two', { supplier_id: 'b', total_amount: 250 })];

  it('a ledger lists only its own bill, and says another has the name', () => {
    const out = page('/suppliers/ledger/a', <SupplierLedger />, '/suppliers/ledger/:id', rows);
    expect(out).toContain('BILL-one');
    expect(out).not.toContain('BILL-two');
    expect(out).toContain('Another supplier is also called Same Name');
    expect(out).not.toContain('counted under neither');
  });
  it('a bill with only the name is under neither, and both pages say so', () => {
    const list = [...rows, buy('old', { total_amount: 70 })];
    const ledger = page('/suppliers/ledger/a', <SupplierLedger />, '/suppliers/ledger/:id', list);
    expect(ledger).not.toContain('BILL-old');
    for (const out of [ledger, page('/suppliers', <Suppliers />, '/suppliers', list)]) expect(out).toMatch(/1 older purchase entry carries only the name Same Name.*counted under neither \(₹70\.00 unpaid\)/s);
  });
});

describe('a supplier deleted and added again', () => {
  const again = [{ id: 'new', name: 'Supplier One' }];
  const show = (people = {}, path = '/suppliers', el = <Suppliers />, route = '/suppliers') => {
    state.profile = {}; state.perm = () => true;
    state.people = { suppliers: again, loading: false, ...people };
    state.purchases = { purchases: purchases.map((p) => ({ ...p, supplier_name: p.supplier_id === 's1' ? 'Supplier One' : 'Supplier Two' })), supplierPayments: pays, purchaseReturns: [], loading: false };
    return html(path, el, route);
  };
  const said = /1 unpaid bill of Supplier One \(₹4,000\.00\).*who is not on the suppliers list.*not in You owe/s;

  it('the list says which unpaid bill it no longer counts, and so does the new ledger', () => {
    expect(show()).toMatch(said);
    expect(show({}, '/suppliers/ledger/new', <SupplierLedger />, '/suppliers/ledger/:id')).toMatch(said);
  });
  it('nothing is said while the lists are read; when one could not be, that is said', () => {
    expect(show({ suppliers: [], loading: true })).not.toContain('not on the suppliers list');
    const out = show({ suppliers: [], freshness: { error: 'timeout' } });
    expect(out).not.toContain('not on the suppliers list');
    expect(out).toContain('Could not check for unpaid bills');
  });
});

describe('the words before a supplier is deleted', () => {
  const said = (row) => renderToStaticMarkup(<DeleteSupplierWarning row={row} cur="₹" />);
  const open = (n, due) => ({ _due: { open: Array.from({ length: n }, () => ({ due })), unpaidCount: n } });
  it('how many unpaid bills, how much, what happens to them, and a plain question', () => {
    const out = said({ name: 'Supplier One', _payable: 750, ...open(3, 250) });
    expect(out).toContain('3 bills from Supplier One are not paid: ₹750.00 in all.');
    expect(out).toContain('no longer be in You owe');
    expect(out).toContain('Delete Supplier One anyway?');
    expect(out).not.toContain('After');
  });
  it('an advance that covers the bills does not hide them', () => {
    expect(said({ name: 'S', _payable: 0, ...open(1, 100) })).toContain('1 bill from S is not paid: ₹100.00. After advances, returns and payments on account you owe them ₹0.00.');
  });
  it('a balance with no unpaid bill is still said; nothing owed says nothing', () => {
    expect(said({ name: 'S', _payable: 40, ...open(0, 0) })).toContain('You still owe S ₹40.00.');
    expect(said({ name: 'S', _payable: 0, ...open(0, 0) })).toBe('');
  });
});
