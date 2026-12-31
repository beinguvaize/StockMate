import { describe, it, expect } from 'vitest';
import { sharedNames, supplierOf, unplacedRows } from './supplierMatch';
import { supplierLedgerFor, supplierOwedSummary, owedBySupplier } from './supplierOwed';
import { decoratedSupplierBills, supplierRows, dueBands, goneSupplierBills, unpaidBillsOf } from './supplierView';
import { ageCreditBills, bySupplierName } from '../components/reports/apAgingFigures';

// Two suppliers with one name, and a third.
const suppliers = [{ id: 'a', name: 'Sharma Traders', phone: '1' }, { id: 'b', name: 'Sharma Traders', phone: '2' }, { id: 'c', name: 'Other' }];
const bill = (id, o) => ({ id, payment_type: 'CREDIT', date: '2026-11-02', created_at: '2026-11-02T10:00:00Z', paid_amount: 0, ...o });
const purchases = [
  bill('p1', { supplier_id: 'a', supplier_name: 'Sharma Traders', total_amount: 1000 }),
  bill('p2', { supplier_id: 'b', supplier_name: 'Sharma Traders', total_amount: 250 }),
];
const old = bill('p3', { supplier_name: 'Sharma Traders', total_amount: 70 }); // no supplier id at all
const TODAY = '2026-11-26';
const listed = (rows) => {
  const decorated = decoratedSupplierBills({ suppliers, purchases: rows, today: TODAY });
  return { decorated, rows: supplierRows({ suppliers, purchases: rows, decorated }) };
};

describe('which supplier a row belongs to', () => {
  const shared = sharedNames(suppliers);
  it('by id; by name only when the row has no id and one supplier has that name', () => {
    expect(supplierOf(purchases[1], suppliers, shared)?.id).toBe('b');
    expect(supplierOf({ supplier_id: 'gone', supplier_name: 'Other' }, suppliers, shared)).toBe(null);
    expect(supplierOf({ supplier_id: null, supplier_name: 'Other' }, suppliers, shared)?.id).toBe('c');
    expect(supplierOf({ supplier_id: '', supplier_name: 'Other' }, suppliers, shared)?.id).toBe('c');
    expect(supplierOf(old, suppliers, shared)).toBe(null);
    expect(supplierOf({}, [{ id: 'x' }], new Set())).toBe(null); // no name on either side is not a match
  });
  it('the rows no supplier can be told for, with what is unpaid on them', () => {
    expect(unplacedRows([...purchases, old, { ...old, id: 'p4', paid_amount: 70 }], suppliers)).toEqual([{ name: 'Sharma Traders', count: 2, unpaid: 70 }]);
    expect(unplacedRows(purchases, suppliers)).toEqual([]);
    expect(unplacedRows([{ ...old, supplier_name: 'Other' }, { ...old, supplier_name: 'Nobody' }], suppliers)).toEqual([]);
  });
});

describe('two suppliers with the same name stay two', () => {
  it('each ledger has its own bills, payments and returns, so Pay is never offered for the other one\'s bill', () => {
    const data = {
      purchases: [...purchases, old],
      supplierPayments: [{ id: 'x', supplier_id: 'b', supplier_name: 'Sharma Traders', date: '2026-11-05', amount: 50 }],
      purchaseReturns: [{ id: 'r', supplier_id: 'a', supplier_name: 'Sharma Traders', date: '2026-11-06', total_amount: 100 }],
    };
    const shared = sharedNames(suppliers);
    const [a, b] = suppliers.map((s) => supplierLedgerFor(s, data, shared));
    expect(a.bills.flatMap((x) => x.lines.map((l) => l.id))).toEqual(['p1']);
    expect(b.bills.flatMap((x) => x.lines.map((l) => l.id))).toEqual(['p2']);
    expect([a.closing, b.closing]).toEqual([900, 200]);
    expect([...owedBySupplier(suppliers, data).values()].map((o) => o.owed)).toEqual([900, 200, 0]);
    expect(supplierOwedSummary(suppliers, data).total).toBe(1100);
  });
  it('the Suppliers list: bills, due state and bands', () => {
    const { decorated, rows } = listed([...purchases, old]);
    expect(rows.map((r) => [r.id, r._payable, r._f.billCount, r._due.unpaidCount])).toEqual([['a', 1000, 1, 1], ['b', 250, 1, 1], ['c', 0, 0, 0]]);
    expect(decorated.map((d) => d.supplierKey).sort()).toEqual(['a', 'b', null].sort());
    expect(dueBands(decorated).total).toBe(1250);
  });
  it('supplier ageing: a row for each, and a named row for bills that do not say which', () => {
    const table = bySupplierName(ageCreditBills([...purchases, old], suppliers, new Date(2026, 10, 26)).rows);
    expect(table.map((t) => [t.supplier_name, t.phone, t.total])).toEqual([
      ['Sharma Traders', '1', 1000], ['Sharma Traders', '2', 250], ['Sharma Traders (bill does not say which one)', '', 70],
    ]);
  });
  it('an older bill with a name only one supplier has still goes to that supplier, with its phone', () => {
    const rows = [bill('q', { supplier_name: 'Sharma Traders', total_amount: 70 }), purchases[0]];
    const table = bySupplierName(ageCreditBills(rows, [suppliers[0]], new Date(2026, 10, 26)).rows);
    expect(table.map((t) => [t.supplier_name, t.phone, t.total])).toEqual([['Sharma Traders', '1', 1070]]);
  });
});

describe('unpaid bills whose supplier is no longer on the list', () => {
  const again = [{ id: 'new', name: 'Sharma Traders' }];           // deleted as 'a', added again
  const rows = [
    bill('g1', { supplier_id: 'a', supplier_name: 'Sharma Traders', total_amount: 1000, paid_amount: 400 }),
    bill('g2', { supplier_id: 'a', supplier_name: 'Sharma Traders', total_amount: 50, paid_amount: 50 }),
    bill('g3', { supplier_name: 'Typed Name', total_amount: 30, date: '2026-11-03' }),
    bill('g4', { supplier_id: 'new', supplier_name: 'Sharma Traders', total_amount: 5 }),
    bill('g5', { total_amount: 9 }),                                // no supplier on it at all
    bill('g6', { supplier_id: 'a', supplier_name: 'Sharma Traders', total_amount: 7, status: 'CANCELLED', bill_id: 'x' }),
  ];
  it('are named with how many and how much; paid, cancelled and listed ones are not', () => {
    const decorated = decoratedSupplierBills({ suppliers: again, purchases: rows, today: TODAY });
    expect(goneSupplierBills(decorated, again)).toEqual([
      { name: 'Sharma Traders', count: 1, unpaid: 600 }, { name: 'Typed Name', count: 1, unpaid: 30 },
    ]);
  });
  it('a bill under neither of two namesakes keeps its own notice, not this one', () => {
    const decorated = decoratedSupplierBills({ suppliers, purchases: [old], today: TODAY });
    expect(goneSupplierBills(decorated, suppliers)).toEqual([]);
  });
  it('what a supplier still has unpaid, from its bills and not from its balance', () => {
    const decorated = decoratedSupplierBills({ suppliers, purchases, today: TODAY });
    const [row] = supplierRows({ suppliers, purchases, decorated, supplierPayments: [{ id: 'adv', supplier_id: 'a', amount: 1000, date: '2026-11-05' }] });
    expect(row._payable).toBe(0);
    expect(unpaidBillsOf(row)).toEqual({ count: 1, unpaid: 1000 });
  });
});
