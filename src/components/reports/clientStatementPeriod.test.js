import { readFileSync } from 'node:fs';
import { describe, it, expect } from 'vitest';
import { clientStatementRows, statementPeriod } from './clientStatementFigures';

/** A bill belongs in the period of its invoice date. Made-up figures. */
const C = 'C1';
const NOV = { start: '2026-11-01', end: '2026-11-30' };
const DEC = { start: '2026-12-01', end: '2026-12-31' };
const BOTH = { start: NOV.start, end: DEC.end };

const sale = (id, date, total, paid = 0) => ({ id, shopId: C, date, totalAmount: total, paidAmount: paid, paymentMethod: 'CREDIT', paymentStatus: paid >= total ? 'PAID' : 'UNPAID', status: 'COMPLETED' });
const invoice = (saleId, total, over) => ({ id: `INV-${saleId}`, client_id: C, sale_id: saleId, grand_total: total, paid_amount: 0, payment_status: 'UNPAID', status: 'DRAFT', ...over });

// The sales the report reads for a period are those dated in it.
const inDates = (rows, { start, end }) => rows.filter((r) => r.date.slice(0, 10) >= start && r.date.slice(0, 10) <= end);
const statement = (sales, invoices, range) => {
  const read = statementPeriod(inDates(sales, range), invoices, range);
  return clientStatementRows(C, read.sales, read.invoices);
};
const refs = (s) => s.ledgerRows.map((r) => r.ref);

// Entered on 30 Nov, invoiced for 2 Dec; and the other way round.
const sales = [sale('S1', '2026-11-30', 100), sale('S2', '2026-12-05', 40), sale('S3', '2026-11-10', 7, 7), sale('S4', '2026-12-31', 9)];
const invoices = [
  invoice('S1', 100, { date: '2026-11-30T18:00:00+00:00', invoice_date: '2026-12-02' }),
  invoice('S2', 40, { date: '2026-12-05T09:00:00+00:00', invoice_date: '2026-11-28' }),
  invoice('S4', 9, { date: '2026-12-31T16:00:00+00:00', invoice_date: null }),
];

describe('the report dates an invoice by its invoice date', () => {
  it('lists it in the month of the invoice date and nowhere else', () => {
    const nov = statement(sales, invoices, NOV);
    const dec = statement(sales, invoices, DEC);
    expect(refs(nov)).toEqual(['S3', 'Paid · S3', 'INV-S2']);
    expect(refs(dec)).toEqual(['INV-S1', 'INV-S4']);
    expect(dec.ledgerRows[0].date).toBe('2026-12-02');
    expect(nov.ledgerRows.at(-1).date).toBe('2026-11-28');
  });

  it('two adjoining periods join up: no bill twice, none dropped', () => {
    const [nov, dec, both] = [NOV, DEC, BOTH].map((r) => statement(sales, invoices, r));
    expect([...refs(nov), ...refs(dec)].sort()).toEqual(refs(both).sort());
    expect(nov.kpis.outstanding + dec.kpis.outstanding).toBe(both.kpis.outstanding);
    expect(nov.kpis.billed + dec.kpis.billed).toBe(both.kpis.billed);
    expect(both.kpis.billed).toBe(156);
  });

  it.each([null, '', undefined])('an invoice with invoice_date %j goes by its date, to the end of the day', (invoice_date) => {
    const inv = [invoice('S4', 9, { date: '2026-12-31T16:00:00+00:00', invoice_date })];
    expect(refs(statement([], inv, DEC))).toEqual(['INV-S4']);
    expect(statement([], inv, DEC).ledgerRows[0].date).toBe('2026-12-31');
    expect(refs(statement([], inv, NOV))).toEqual([]);
  });

  it('a voided bill and its invoice stay off, whatever the dates', () => {
    const dead = [{ ...sale('S5', '2026-12-03', 50), voided_at: 'x', status: 'VOIDED' }];
    const inv = [invoice('S5', 50, { date: '2026-12-03', invoice_date: '2026-12-03', status: 'CANCELLED' })];
    expect(refs(statement(dead, inv, DEC))).toEqual([]);
  });

  it('the report reads every invoice of the client, with its invoice date', () => {
    const src = readFileSync(new URL('./ClientStatementReport.jsx', import.meta.url), 'utf8');
    const read = src.split('\n').find((l) => l.includes("table: 'invoices'"));
    expect(read).toContain('invoice_date');
    expect(read).not.toContain('dateFilters');
    expect(src).toContain('statementPeriod(salesRaw, invoicesRaw, range)');
  });
});

describe('the reference of an invoice', () => {
  it('is its number, on the bill and on its payment; without a number, the id as before', () => {
    const inv = [
      invoice('S1', 100, { id: 'INV-ab12-INV-2026-27-0007', invoice_number: 'INV/2026-27/0007', invoice_date: '2026-12-02', paid_amount: 30 }),
      invoice('S4', 9, { invoice_number: null, invoice_date: '2026-12-31' }),
    ];
    expect(refs(statement([], inv, DEC))).toEqual(['INV/2026-27/0007', 'Paid · INV/2026-27/0007', 'INV-S4']);
  });

  it('the report reads the number', () => {
    const src = readFileSync(new URL('./ClientStatementReport.jsx', import.meta.url), 'utf8');
    expect(src).toMatch(/table: 'invoices',\s+select: 'id, invoice_number,/);
  });
});
