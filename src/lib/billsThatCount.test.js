import { describe, it, expect } from 'vitest';
import table from '../../shared/fixtures/bills_that_count.json';
import { countsAsSale, daySales } from './daySales';
import { resolveInvoiceStatus, summarizeInvoices, filterInvoices, invoiceCsvRows } from './invoiceList';

// One table for the web and the phone: mobile_app/test/bills_that_count_test.dart
// reads the same file.
const DAY = '2026-12-20';
const invoices = table.invoices.map((c, i) => ({ id: `I${i}`, invoice_number: `N${i}`, invoice_date: DAY, ...c.row }));

describe('bills that count', () => {
  it.each(table.bills)('$what: $counts', ({ row, counts }) => expect(countsAsSale(row)).toBe(counts));
  it('the total and the number of bills', () => {
    const { revenue, count } = daySales(table.bills.map((b) => ({ date: DAY, ...b.row })), DAY);
    expect({ total: revenue, count }).toEqual(table.sales);
  });
});

describe('invoices', () => {
  it.each(table.invoices)('$what: $shows', ({ row, shows }) => expect(resolveInvoiceStatus(row)).toBe(shows));
  it('a cancelled one is in no figure, and still in the list', () => {
    const s = summarizeInvoices(invoices);
    expect({ billed: s.revenue, count: s.count, collected: s.paidAmt, collectedCount: s.paidCt, outstanding: s.unpaidAmt, unpaidCount: s.unpaidCt })
      .toEqual(table.figures);
    expect(s.allCt).toBe(table.invoices.length);
    expect(filterInvoices(invoices)).toHaveLength(table.invoices.length);
    expect(filterInvoices(invoices, { status: 'PAID' }).map((i) => i.id)).toEqual(['I0']);
    expect(invoiceCsvRows([invoices[4]])[0].status).toBe('CANCELLED');
  });
});
