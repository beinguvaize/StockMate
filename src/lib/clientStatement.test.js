import { describe, it, expect } from 'vitest';
import { buildClientStatement, closingBalance, parseItems, runningTotalOfShown } from './clientStatement';
import { ledgerWindow } from './clientView';

/**
 * One customer's bills and receipts.
 *
 * Chosen because it is the client whose stored outstanding (₹206) does NOT
 * equal its unpaid invoices (₹238): a ₹32 receipt sits unallocated against no
 * particular invoice. That gap must not be "corrected":
 * it is a genuine advance. A statement that cannot reproduce ₹206
 * from these rows is wrong, so this is the case worth pinning.
 */
const CID = 'CLI-T1';
const client = { id: CID, name: 'Example customer' };

const sale = (id, date, total, paid, method, status) => ({
  id, date, created_at: `${date}T10:00:00Z`,
  shopId: CID, clientId: CID,
  totalAmount: total, paidAmount: paid,
  paymentMethod: method, paymentStatus: status, items: [],
});

const sales = [
  sale('SAL-T1', '2026-06-29', 440, 440, 'CASH', 'PAID'),
  sale('SAL-T2', '2026-06-29', 320, 320, 'CREDIT', 'PAID'),
  sale('SAL-T3', '2026-07-06', 57.5, 57.5, 'CASH', 'PAID'),
  sale('SAL-T4', '2026-07-13', 374, 200, 'CASH', 'PARTIAL'),
  sale('SAL-T5', '2026-07-20', 168, 168, 'CASH', 'PAID'),
  sale('SAL-T6', '2026-07-27', 320, 320, 'CASH', 'PAID'),
  sale('SAL-T7', '2026-08-03', 414, 350, 'CASH', 'PARTIAL'),
];

const invoices = [
  { id: 'INV-SAL-T2', client_id: CID, sale_id: 'SAL-T2', invoice_number: 'INV-0039',
    invoice_date: '2026-06-29', created_at: '2026-06-29T10:00:00Z',
    grand_total: 320, paid_amount: 320, payment_status: 'PAID', items: [] },
  { id: 'INV-SAL-T4', client_id: CID, sale_id: 'SAL-T4', invoice_number: 'INV-0052',
    invoice_date: '2026-07-13', created_at: '2026-07-13T10:00:00Z',
    grand_total: 374, paid_amount: 200, payment_status: 'PARTIAL', items: [] },
  { id: 'INV-SAL-T7', client_id: CID, sale_id: 'SAL-T7', invoice_number: 'INV-0095',
    invoice_date: '2026-08-03', created_at: '2026-08-03T10:00:00Z',
    grand_total: 414, paid_amount: 350, payment_status: 'PARTIAL', items: [] },
];

const paymentHistory = [
  { id: 'r1', date: '2026-06-30', amount: 200, payment_method: 'CASH' },
  { id: 'r2', date: '2026-07-06', amount: 120, payment_method: 'CASH' },
  { id: 'r3', date: '2026-07-20', amount: 32,  payment_method: 'CASH' },
];

const build = (over = {}) =>
  buildClientStatement({ client, sales, invoices, paymentHistory, ...over });

describe('buildClientStatement — one customer, bills and receipts', () => {
  it('closes at the stored outstanding balance', () => {
    // 1,108 billed − 902 credited = 206, which is clients.outstanding_balance.
    expect(closingBalance(build())).toBeCloseTo(206, 2);
  });

  it('bills 1,108 and credits 902', () => {
    const rows = build();
    expect(rows.reduce((s, r) => s + r.debit, 0)).toBeCloseTo(1108, 2);
    expect(rows.reduce((s, r) => s + r.credit, 0)).toBeCloseTo(902, 2);
  });

  it('does NOT credit a credit sale twice', () => {
    // INV-0039 is a CREDIT sale carrying paid_amount 320, and its money also
    // arrives as receipts. Crediting the invoice as well would close at -114
    // instead of 206 -- the same double-credit that got through on the supplier
    // side and was only caught when a closing balance disagreed with the debt.
    const rows = build();
    expect(rows.filter(r => r.id === 'INV-SAL-T2-orphan')).toHaveLength(0);
    expect(rows.find(r => r.id === 'INV-SAL-T2').debit).toBeCloseTo(320, 2);
  });

  it('DOES credit money taken at the counter on a cash sale', () => {
    // A cash sale has no receipt row, so without this the statement would show
    // a debt that was already partly settled.
    const rows = build();
    const orphans = rows.filter(r => String(r.id).endsWith('-orphan'));
    expect(orphans.map(r => r.credit).sort((a, b) => a - b)).toEqual([200, 350]);
  });

  it('leaves fully paid cash sales off the statement entirely', () => {
    // They never entered the credit ledger. Four of the seven sales are these.
    const rows = build();
    for (const id of ['SAL-T1', 'SAL-T3', 'SAL-T5', 'SAL-T6']) {
      expect(rows.some(r => String(r.id).startsWith(id))).toBe(false);
    }
  });

  it('does not bill an invoiced sale twice', () => {
    // Each of the three invoiced sales appears once, as its invoice.
    const rows = build();
    expect(rows.filter(r => r.type === 'INVOICE')).toHaveLength(3);
    expect(rows.filter(r => r.type === 'SALE')).toHaveLength(0);
  });

  it('keeps the unallocated ₹32 receipt as a credit', () => {
    // This is the whole reason 206 and 238 differ. Dropping it would report
    // ₹32 more owed than the client actually owes.
    const rows = build();
    expect(rows.find(r => r.id === 'r3').credit).toBeCloseTo(32, 2);
  });

  it('runs oldest first with a balance that only moves by its own row', () => {
    const rows = build();
    let running = 0;
    for (const r of rows) {
      running += r.debit - r.credit;
      expect(r.balance).toBeCloseTo(running, 2);
    }
    const dates = rows.map(r => r.date);
    expect([...dates].sort()).toEqual(dates);
  });
});

describe('buildClientStatement — edges', () => {
  it('returns nothing without a client, rather than throwing', () => {
    expect(buildClientStatement({})).toEqual([]);
    expect(buildClientStatement()).toEqual([]);
    expect(closingBalance([])).toBe(0);
  });

  it('ignores another client\'s rows', () => {
    const rows = build({
      sales: [...sales, sale('SAL-OTHER', '2026-07-01', 999, 0, 'CREDIT', 'UNPAID')].map(
        s => (s.id === 'SAL-OTHER' ? { ...s, shopId: 'OTHER', clientId: 'OTHER' } : s)),
      invoices: [...invoices, { id: 'INV-OTHER', client_id: 'OTHER', grand_total: 999,
                                paid_amount: 0, payment_status: 'UNPAID', invoice_date: '2026-07-01' }],
    });
    expect(closingBalance(rows)).toBeCloseTo(206, 2);
  });

  it('drops a cash-at-POS invoice that was settled at checkout', () => {
    // PAID with paid_amount 0 never entered the credit ledger.
    const rows = build({
      invoices: [...invoices, { id: 'INV-CASH', client_id: CID, grand_total: 500,
                                paid_amount: 0, payment_status: 'PAID',
                                invoice_date: '2026-07-02' }],
    });
    expect(rows.some(r => r.id === 'INV-CASH')).toBe(false);
    expect(closingBalance(rows)).toBeCloseTo(206, 2);
  });

  it('shows a part-paid cash sale that has no invoice, both sides of it', () => {
    const rows = build({
      sales: [...sales, sale('SAL-NOINV', '2026-08-04', 500, 120, 'CASH', 'PARTIAL')],
    });
    expect(rows.find(r => r.id === 'SAL-NOINV-cash-debit').debit).toBeCloseTo(500, 2);
    expect(rows.find(r => r.id === 'SAL-NOINV-cash-credit').credit).toBeCloseTo(120, 2);
    expect(closingBalance(rows)).toBeCloseTo(206 + 380, 2);
  });

  it('parses items whether they arrive as an array or a string', () => {
    expect(parseItems([{ n: 1 }])).toEqual([{ n: 1 }]);
    expect(parseItems('[{"n":1}]')).toEqual([{ n: 1 }]);
    expect(parseItems('not json')).toEqual([]);
    expect(parseItems(null)).toEqual([]);
  });
});

describe('a sale collected in more than one go', () => {
  // A 5,745 bill on 10 Aug, 3,775 taken at the till, 1,185
  // collected on 31 Aug. The statement used to show one 4,960 payment on the
  // 10th — money credited three weeks before it was handed over.
  const client = { id: 'CLI-1', name: 'Example store' };
  const sale = {
    id: 'SAL-LATE1', shopId: 'CLI-1', date: '2026-08-10',
    paymentMethod: 'CASH', paymentStatus: 'PARTIAL',
    totalAmount: 5745, paidAmount: 4960, items: [],
  };
  const receipts = [
    { id: 'ATX-1', ref_type: 'SALE', ref_id: 'SAL-LATE1', date: '2026-08-10',
      amount: 3775, note: 'POS sale (edited)' },
    { id: 'ATX-2', ref_type: 'SALE', ref_id: 'SAL-LATE1', date: '2026-08-31',
      amount: 1185, note: 'Collection on sale' },
  ];

  it('credits each part on the day it arrived', () => {
    const rows = buildClientStatement({ client, sales: [sale], saleReceipts: receipts });
    const pays = rows.filter(r => r.type === 'PAYMENT');
    expect(pays.map(p => [p.date, p.credit])).toEqual([
      ['2026-08-10', 3775],
      ['2026-08-31', 1185],
    ]);
  });

  it('still totals the same money — only its dates moved', () => {
    const rows = buildClientStatement({ client, sales: [sale], saleReceipts: receipts });
    const credited = rows.reduce((t, r) => t + r.credit, 0);
    expect(credited).toBe(4960);
    // Closing balance is unchanged: 5745 billed - 4960 paid.
    expect(rows[rows.length - 1].balance).toBe(785);
  });

  it('marks the later one so the two are tellable apart', () => {
    const rows = buildClientStatement({ client, sales: [sale], saleReceipts: receipts });
    const later = rows.find(r => r.date === '2026-08-31');
    expect(later.description).toMatch(/collected later/i);
    const atTill = rows.find(r => r.type === 'PAYMENT' && r.date === '2026-08-10');
    expect(atTill.description).not.toMatch(/collected later/i);
  });

  it('falls back to the old single credit when no ledger rows are given', () => {
    // Offline, or any caller that has not fetched them. Still correct whenever
    // nothing was collected late, which is the ordinary case.
    const rows = buildClientStatement({ client, sales: [sale] });
    const pays = rows.filter(r => r.type === 'PAYMENT');
    expect(pays.map(p => [p.date, p.credit])).toEqual([['2026-08-10', 4960]]);
  });

  it('ignores ledger rows belonging to another sale or another ref type', () => {
    const noise = [
      { id: 'X1', ref_type: 'SALE',    ref_id: 'SAL-OTHER', date: '2026-08-31', amount: 999 },
      { id: 'X2', ref_type: 'EXPENSE', ref_id: 'SAL-LATE1', date: '2026-08-31', amount: 500 },
    ];
    const rows = buildClientStatement({ client, sales: [sale], saleReceipts: [...receipts, ...noise] });
    expect(rows.reduce((t, r) => t + r.credit, 0)).toBe(4960);
  });
});

describe('showing every bill, settled or not', () => {
  // A customer who always pays at the counter had a nearly empty statement:
  // settled cash sales were dropped, so there was no record of what they had
  // bought. The balance must not move — a paid bill is a debit and a credit.
  const client = { id: 'CLI-1', name: 'Walk-in regular' };
  const paidSale = {
    id: 'SAL-PAID1', shopId: 'CLI-1', date: '2026-08-05',
    paymentMethod: 'CASH', paymentStatus: 'PAID',
    totalAmount: 1200, paidAmount: 1200, items: [],
  };
  const partSale = {
    id: 'SAL-PART1', shopId: 'CLI-1', date: '2026-08-09',
    paymentMethod: 'CASH', paymentStatus: 'PARTIAL',
    totalAmount: 800, paidAmount: 300, items: [],
  };

  it('hides settled bills by default, as before', () => {
    const rows = buildClientStatement({ client, sales: [paidSale, partSale] });
    expect(rows.some(r => String(r.id).startsWith('SAL-PAID1'))).toBe(false);
    expect(rows.some(r => String(r.id).startsWith('SAL-PART1'))).toBe(true);
  });

  it('shows them when asked, as a bill and its payment', () => {
    const rows = buildClientStatement({ client, sales: [paidSale, partSale], includeSettled: true });
    const paidRows = rows.filter(r => String(r.id).startsWith('SAL-PAID1'));
    expect(paidRows.map(r => [r.debit, r.credit])).toEqual([[1200, 0], [0, 1200]]);
  });

  it('leaves the closing balance exactly where it was', () => {
    // The whole risk of this change: a settled bill that credits less than it
    // debits would invent a debt the customer does not owe.
    const without = buildClientStatement({ client, sales: [paidSale, partSale] });
    const withAll = buildClientStatement({ client, sales: [paidSale, partSale], includeSettled: true });
    expect(withAll[withAll.length - 1].balance).toBe(without[without.length - 1].balance);
    expect(withAll[withAll.length - 1].balance).toBe(500); // 800 billed - 300 paid
  });

  it('credits a POS-settled invoice from the sale, which is where the money is', () => {
    // invoices.paid_amount is 0 on these; the sale row holds the payment.
    // Crediting the invoice's own 0 would show the full total as owed.
    const sale = { id: 'SAL-INV1', shopId: 'CLI-1', clientId: 'CLI-1', date: '2026-08-07',
                   paymentMethod: 'CASH', paymentStatus: 'PAID', totalAmount: 900, paidAmount: 900, items: [] };
    const inv  = { id: 'INV-1', client_id: 'CLI-1', sale_id: 'SAL-INV1', invoice_number: '0007',
                   invoice_date: '2026-08-07', grand_total: 900, paid_amount: 0,
                   payment_status: 'PAID', items: [] };
    const rows = buildClientStatement({ client, sales: [sale], invoices: [inv], includeSettled: true });
    expect(rows.reduce((t, r) => t + r.debit, 0)).toBe(900);
    expect(rows.reduce((t, r) => t + r.credit, 0)).toBe(900);
    expect(rows[rows.length - 1].balance).toBe(0);
  });

  it('does not double-bill a sale that has an invoice', () => {
    const sale = { id: 'SAL-INV2', shopId: 'CLI-1', clientId: 'CLI-1', date: '2026-08-08',
                   paymentMethod: 'CASH', paymentStatus: 'PAID', totalAmount: 500, paidAmount: 500, items: [] };
    const inv  = { id: 'INV-2', client_id: 'CLI-1', sale_id: 'SAL-INV2', invoice_number: '0008',
                   invoice_date: '2026-08-08', grand_total: 500, paid_amount: 500,
                   payment_status: 'PAID', items: [] };
    const rows = buildClientStatement({ client, sales: [sale], invoices: [inv], includeSettled: true });
    expect(rows.reduce((t, r) => t + r.debit, 0)).toBe(500);
    expect(rows[rows.length - 1].balance).toBe(0);
  });
});


describe('runningTotalOfShown', () => {
  // The rows a filtered statement shows. Balances are the WHOLE-ledger
  // figures each row carries -- deliberately jumping around, because bills
  // sit between these payments and are not on screen. That jumping is the
  // thing this function exists to stop showing.
  const payments = [
    { id: 'p1', credit: 2030, debit: 0, balance: 3175 },
    { id: 'p2', credit: 1145, debit: 0, balance: 2030 },
    { id: 'p3', credit: 1700, debit: 0, balance: 5825 },
    { id: 'p4', credit: 20,   debit: 0, balance: 5805 },
  ];

  it('accumulates only the column the filter is about', () => {
    const { byId } = runningTotalOfShown(payments, 'PAYMENT');
    expect(byId.get('p1')).toBe(2030);
    expect(byId.get('p2')).toBe(3175);
    expect(byId.get('p3')).toBe(4875);
    expect(byId.get('p4')).toBe(4895);
  });

  it('never goes backwards, which the balance column did', () => {
    // p2 -> p3 rose from 2,030 to 5,825 on the balance because a bill landed
    // in between. A total of what is shown cannot do that.
    const { byId } = runningTotalOfShown(payments, 'PAYMENT');
    const seq = payments.map(r => byId.get(r.id));
    for (let i = 1; i < seq.length; i++) expect(seq[i]).toBeGreaterThanOrEqual(seq[i - 1]);
  });

  it('totals what was shown', () => {
    expect(runningTotalOfShown(payments, 'PAYMENT').total).toBe(4895);
  });

  it('accumulates debits for the bills filter', () => {
    const bills = [
      { id: 'b1', debit: 500, credit: 0 },
      { id: 'b2', debit: 250, credit: 0 },
    ];
    const { byId, total } = runningTotalOfShown(bills, 'SALE');
    expect(byId.get('b1')).toBe(500);
    expect(byId.get('b2')).toBe(750);
    expect(total).toBe(750);
  });

  it('is keyed by id so newest-first does not run the totals backwards', () => {
    const { byId } = runningTotalOfShown(payments, 'PAYMENT');
    // Rendering reversed must still show p4 as the largest cumulative figure.
    const reversed = [...payments].reverse();
    expect(byId.get(reversed[0].id)).toBe(4895);
    expect(byId.get(reversed[reversed.length - 1].id)).toBe(2030);
  });

  it('is safe on empty and malformed rows', () => {
    expect(runningTotalOfShown([], 'PAYMENT').total).toBe(0);
    expect(runningTotalOfShown().total).toBe(0);
    expect(runningTotalOfShown([{ id: 'x' }], 'PAYMENT').total).toBe(0);
    expect(runningTotalOfShown([{ id: 'y', credit: '250' }], 'PAYMENT').total).toBe(250);
  });
});


describe('a sale receipt names the method the customer actually used', () => {
  const client = { id: 'C1' };
  const saleOn = (method) => ([{
    id: 'SALE-77', shopId: 'C1', clientId: 'C1', date: '2026-09-03',
    totalAmount: 500, paidAmount: 500,
    paymentMethod: method, paymentStatus: 'PAID', items: '[]',
  }]);
  const creditRowFor = (method) =>
    buildClientStatement({ client, sales: saleOn(method), includeSettled: true })
      .find(r => r.type === 'PAYMENT');

  it('says UPI for a UPI sale', () => {
    // It said "Payment (Cash)" for every counter sale regardless of method,
    // so a card or UPI sale appeared on the customer's own statement as cash.
    expect(creditRowFor('UPI').description).toContain('Payment (UPI)');
  });

  it('says Card for a card sale', () => {
    expect(creditRowFor('CARD').description).toContain('Payment (Card)');
  });

  it('still says Cash for a cash sale', () => {
    expect(creditRowFor('CASH').description).toContain('Payment (Cash)');
  });

  it('renders an unmapped method as a word, not a constant', () => {
    expect(creditRowFor('CREDIT_SALE').description).toContain('Payment (Credit sale)');
  });

  it('falls back to Cash when the sale carries no method at all', () => {
    expect(creditRowFor(undefined).description).toContain('Payment (Cash)');
  });
});

describe('an invoice whose sale is no longer loaded', () => {
  // Both sales and invoices arrive capped at the 500 most recent rows, and
  // there are far more sales than invoices, so an old invoice routinely
  // outlives its sale. The statement then knew the bill and not the payment.
  const client = { id: 'C1', name: 'Example store' };

  const paidInvoice = (id, total) => ({
    id, client_id: 'C1', sale_id: `SAL-${id}`, invoice_number: id,
    invoice_date: '2026-05-16', grand_total: total,
    paid_amount: 0, payment_status: 'PAID',
  });

  it('credits a counter-settled bill even with no sale to read it from', () => {
    const rows = buildClientStatement({
      client,
      sales: [],                       // the 500-row window has moved past May
      invoices: [paidInvoice('INV-A', 12340)],
      paymentHistory: [],
      saleReceipts: [],
      includeSettled: true,
    });
    const debit  = rows.reduce((s, r) => s + (r.debit || 0), 0);
    const credit = rows.reduce((s, r) => s + (r.credit || 0), 0);
    expect(debit).toBe(12340);
    expect(credit).toBe(12340);
    expect(rows[rows.length - 1].balance).toBe(0);
  });

  it('leaves the closing balance at what is genuinely owed', () => {
    // The shape of the bug: five settled bills (27,970) plus one
    // later credit sale part-paid, which is the only real debt.
    const settled = [
      paidInvoice('INV-1', 360), paidInvoice('INV-2', 12340),
      paidInvoice('INV-3', 650), paidInvoice('INV-4', 1500),
      paidInvoice('INV-5', 13120),
    ];
    const open = {
      id: 'INV-6', client_id: 'C1', sale_id: 'SAL-6', invoice_number: 'INV-0171',
      invoice_date: '2026-09-19', grand_total: 9480,
      paid_amount: 2125, payment_status: 'PARTIAL',
    };
    const rows = buildClientStatement({
      client, sales: [], invoices: [...settled, open],
      paymentHistory: [{ id: 'P1', client_id: 'C1', date: '2026-09-26', amount: 2125, payment_method: 'CASH' }],
      saleReceipts: [], includeSettled: true,
    });
    expect(rows[rows.length - 1].balance).toBe(9480 - 2125);
  });

  it('does not credit a part-paid invoice twice', () => {
    // PARTIAL is not the counter-settled shape, so the receipt in
    // client_payments stays the only credit.
    const rows = buildClientStatement({
      client, sales: [],
      invoices: [{
        id: 'INV-9', client_id: 'C1', sale_id: 'SAL-9', invoice_number: 'INV-9',
        invoice_date: '2026-09-19', grand_total: 1000,
        paid_amount: 400, payment_status: 'PARTIAL',
      }],
      paymentHistory: [{ id: 'P9', client_id: 'C1', date: '2026-09-20', amount: 400, payment_method: 'CASH' }],
      saleReceipts: [], includeSettled: true,
    });
    const credit = rows.reduce((s, r) => s + (r.credit || 0), 0);
    expect(credit).toBe(400);
    expect(rows[rows.length - 1].balance).toBe(600);
  });
});

describe('buildClientStatement — returns credited to the account (20270102)', () => {
  const C = 'CLI-RET';
  const who = { id: C, name: 'Return test client' };
  const bill = (id, total, extra = {}) => ({
    id, date: '2026-11-01', created_at: '2026-11-01T10:00:00Z', shopId: C, clientId: C,
    totalAmount: total, paidAmount: 0, paymentMethod: 'CREDIT', paymentStatus: 'UNPAID', items: [], ...extra,
  });
  const ret = (id, saleId, amount, extra = {}) => ({
    id, sale_id: saleId, client_id: C, total_amount: amount, date: '2026-11-10',
    created_at: '2026-11-10T10:00:00Z', ...extra,
  });

  it('a live return is a credit row, so the closing balance matches the stored one', () => {
    const rows = buildClientStatement({ client: who, sales: [bill('S-1', 100)], salesReturns: [ret('R-1', 'S-1', 40)] });
    expect(closingBalance(rows)).toBeCloseTo(60, 2);
    expect(rows.find((r) => r.id === 'R-1-return')).toMatchObject({ credit: 40, debit: 0, type: 'RETURN' });
  });

  it('a return larger than what is owed leaves a credit (negative balance), never lost', () => {
    const rows = buildClientStatement({ client: who, sales: [bill('S-1', 30)], salesReturns: [ret('R-1', 'S-1', 40)] });
    expect(closingBalance(rows)).toBeCloseTo(-10, 2);
  });

  it('skips a deleted return, another client\'s, and one whose bill was voided', () => {
    const rows = buildClientStatement({
      client: who,
      sales: [bill('S-1', 100), bill('S-2', 50, { voided_at: '2026-11-11T00:00:00Z' })],
      salesReturns: [
        ret('R-del', 'S-1', 10, { deleted_at: '2026-11-11T00:00:00Z' }),
        ret('R-other', 'S-1', 10, { client_id: 'SOMEONE-ELSE' }),
        ret('R-void', 'S-2', 20),
        ret('R-note', null, 5),
      ],
    });
    expect(rows.filter((r) => r.type === 'RETURN').map((r) => r.id)).toEqual(['R-note-return']);
  });

  it('no returns passed: unchanged', () => {
    expect(closingBalance(build({ salesReturns: [] }))).toBeCloseTo(206, 2);
  });
});

/**
 * 20270132: every collection is ONE client_payments receipt. The server raises
 * the paid amount of the bills it went to AND writes them into allocated_to.
 * The bills' own credit must leave that part out (the receipt row credits it),
 * whether or not the cash-book rows are loaded.
 */
describe('a collection is one receipt (allocated_to)', () => {
  const C = 'CLI-R';
  const cl = { id: C, name: 'Receipt client' };
  const bill = (id, date, total, paid, method, status) => ({
    id, date, created_at: `${date}T10:00:00Z`, shopId: C, clientId: C,
    totalAmount: total, paidAmount: paid, paymentMethod: method, paymentStatus: status, items: [],
  });
  // Cash bill 100 (40 at the counter), credit 50, cash 80 unpaid; one receipt
  // of 170: 60 + 50 + 40 on the bills, 20 left as an advance.
  const bills = [
    bill('SAL-B1', '2026-11-01', 100, 100, 'CASH', 'PAID'),
    bill('SAL-B2', '2026-11-02', 50, 50, 'CREDIT', 'PAID'),
    bill('SAL-B3', '2026-11-03', 80, 40, 'CASH', 'PARTIAL'),
  ];
  const receipt = {
    id: 'PAY-1', client_id: C, date: '2026-11-06', created_at: '2026-11-06T09:00:00Z',
    amount: 170, payment_method: 'CASH', notes: null,
    allocated_to: [
      { sale_id: 'SAL-B1', amount: 60 },
      { sale_id: 'SAL-B2', amount: 50 },
      { sale_id: 'SAL-B3', amount: 40 },
    ],
  };
  const counter = [{ ref_type: 'SALE', ref_id: 'SAL-B1', id: 'ATX-1', date: '2026-11-01', amount: 40, note: 'POS sale' }];

  it('shows ONE payment row for the receipt, naming the bills and the advance', () => {
    const rows = buildClientStatement({ client: cl, sales: bills, paymentHistory: [receipt], saleReceipts: counter, includeSettled: true });
    const pay = rows.filter((r) => r.id === 'PAY-1');
    expect(pay).toHaveLength(1);
    expect(pay[0].credit).toBe(170);
    expect(pay[0].description).toBe('Payment (Cash) — Sale #B1 ₹60 · Sale #B2 ₹50 · Sale #B3 ₹40 · advance ₹20');
    expect(pay[0].bills).toEqual([
      { saleId: 'SAL-B1', amount: 60 }, { saleId: 'SAL-B2', amount: 50 }, { saleId: 'SAL-B3', amount: 40 },
    ]);
    expect(rows.some((r) => /collected later/.test(r.description))).toBe(false);
  });

  it('credits each rupee once: closing = billed - counter - receipt', () => {
    const withLedger = buildClientStatement({ client: cl, sales: bills, paymentHistory: [receipt], saleReceipts: counter, includeSettled: true });
    // 230 billed - 40 at the counter - 170 receipt = 20 owed
    expect(closingBalance(withLedger)).toBe(20);
    // Without the cash-book rows the bills fall back to their paid amount, which
    // must leave the receipt's part out: still 20, not 20 - 150.
    const noLedger = buildClientStatement({ client: cl, sales: bills, paymentHistory: [receipt], includeSettled: true });
    expect(closingBalance(noLedger)).toBe(20);
    const b3 = noLedger.filter((r) => String(r.id).startsWith('SAL-B3') && r.type === 'PAYMENT');
    expect(b3).toHaveLength(0);
  });

  it('an invoiced bill is named by its invoice and its own credit leaves the receipt out', () => {
    const inv = { id: 'INV-SAL-B3', client_id: C, sale_id: 'SAL-B3', invoice_number: '#17', invoice_date: '2026-11-03',
      created_at: '2026-11-03T10:00:00Z', grand_total: 80, paid_amount: 40, payment_status: 'PARTIAL', items: [] };
    const rows = buildClientStatement({ client: cl, sales: bills, invoices: [inv], paymentHistory: [receipt], saleReceipts: counter, includeSettled: true });
    expect(rows.find((r) => r.id === 'PAY-1').description).toContain('Invoice #17 ₹40');
    expect(rows.some((r) => String(r.id).startsWith('INV-SAL-B3-orphan'))).toBe(false);
    expect(closingBalance(rows)).toBe(20);
  });

  it('a receipt from before the change (no allocated_to) reads exactly as before', () => {
    const old = { ...receipt, id: 'PAY-OLD', allocated_to: null, amount: 30, notes: 'old' };
    const rows = buildClientStatement({ client: cl, sales: [bill('SAL-X', '2026-11-01', 30, 30, 'CREDIT', 'PAID')], paymentHistory: [old] });
    expect(rows.find((r) => r.id === 'PAY-OLD').description).toBe('Payment (Cash) — old');
    expect(closingBalance(rows)).toBe(0);
  });

  it('money taken with a credit bill names the bill, never its id', () => {
    const id = 'sal-1766600000000-k3x9';
    const credit = bill(id, '2026-11-02', 50, 20, 'CREDIT', 'PARTIAL');
    const taken = { ...receipt, id: `CP-${id}`, date: '2026-11-02', amount: 20, notes: `Paid on bill ${id}`, allocated_to: null };
    const inv = { id: `INV-${id}`, client_id: C, sale_id: id, invoice_number: '#17', invoice_date: '2026-11-02',
      created_at: '2026-11-02T10:00:00Z', grand_total: 50, paid_amount: 20, payment_status: 'PARTIAL', items: [] };
    const words = (invoices, p) => buildClientStatement({ client: cl, sales: [credit], invoices, paymentHistory: [p] }).find((r) => r.id === p.id).description;
    expect(words([inv], taken)).toBe('Payment (Cash) — Paid on Invoice #17');
    expect(words([], taken)).toBe('Payment (Cash) — Paid on Sale #k3x9');
    // the server has written which bills it went to: named once
    expect(words([inv], { ...taken, allocated_to: [{ sale_id: id, amount: 20 }] })).toBe('Payment (Cash) — Invoice #17 ₹20');
    // a note somebody typed stays as it is
    expect(words([inv], { ...taken, notes: 'Paid on bill day, by the son' })).toBe('Payment (Cash) — Paid on bill day, by the son');
  });

  it('an old collection on the bill says it is saved on the bill', () => {
    const later = [...counter, { ref_type: 'SALE', ref_id: 'SAL-B1', id: 'ATX-2', date: '2026-11-04', amount: 60, note: 'Collection on sale' }];
    const rows = buildClientStatement({ client: cl, sales: [bills[0]], saleReceipts: later, includeSettled: true });
    expect(rows.find((r) => r.date === '2026-11-04').description).toBe('Payment (Cash) — Sale #B1 — collected later (saved on the bill)');
  });
});

describe('a later collection reversed (reverse_sale_collection, 20270230)', () => {
  // Tester's case: bill 1,000, 400 at the till, 600 recorded as collected
  // later, 540 of it reversed (60 really came). Paid is now 460: 540 owed.
  const client = { id: 'CLI-R', name: 'Test client' };
  const sale = {
    id: 'SAL-R1', shopId: 'CLI-R', date: '2026-12-10',
    paymentMethod: 'CASH', paymentStatus: 'PARTIAL',
    totalAmount: 1000, paidAmount: 460, items: [],
  };
  const receipts = [
    { id: 'ATX-T', ref_type: 'SALE', ref_id: 'SAL-R1', date: '2026-12-10', direction: 'IN', amount: 400, note: 'POS sale' },
    { id: 'ATX-C', ref_type: 'SALE', ref_id: 'SAL-R1', date: '2026-12-12', direction: 'IN', amount: 600, note: 'Collection on sale' },
    { id: 'ATX-V', ref_type: 'SALE', ref_id: 'SAL-R1', date: '2026-12-17', direction: 'OUT', amount: 540, note: 'Collection reversed' },
  ];

  it('closes at +540 owed, not -540', () => {
    const rows = buildClientStatement({ client, sales: [sale], saleReceipts: receipts });
    expect(closingBalance(rows)).toBe(540);
  });

  it('shows the reversal as its own row: a negative in Received, never in Billed', () => {
    const rows = buildClientStatement({ client, sales: [sale], saleReceipts: receipts });
    const rev = rows.find(r => r.date === '2026-12-17');
    expect([rev.debit, rev.credit, rev.type, rev.reversal]).toEqual([0, -540, 'PAYMENT', true]);
    expect(rev.description).toMatch(/collection reversed/i);
    expect(rev.description).not.toMatch(/collected later/i);
  });

  it('the payments filter totals what was really paid: 460', () => {
    const rows = buildClientStatement({ client, sales: [sale], saleReceipts: receipts });
    expect(runningTotalOfShown(rows.filter(r => r.type === 'PAYMENT'), 'PAYMENT').total).toBe(460);
  });

  it('the columns tie: Billed is what was bought, Received what was kept, their gap the balance', () => {
    // Invoice-backed shape the Tester saw: Billed 1,200 against 1,000 bought.
    const rows = buildClientStatement({ client, sales: [sale], saleReceipts: receipts });
    const w = ledgerWindow(rows);
    expect(w.credit).toBe(460);
    expect(rows.filter(r => r.type !== 'PAYMENT').every(r => r.debit >= 0)).toBe(true);
    expect(rows.reduce((t, r) => t + r.debit, 0)).toBe(rows.filter(r => r.type !== 'PAYMENT').reduce((t, r) => t + r.debit, 0));
    expect(w.debit - w.credit).toBe(closingBalance(rows));
  });
});

describe('a counter bill paid whole by later receipts', () => {
  // 150.4 - (100.1 + 50.3) leaves 0.00000000000003 in binary numbers.
  const C = 'CLI-H';
  const bill = (paid) => ({ id: 'SAL-H1', shopId: C, date: '2026-12-01', created_at: '2026-12-01T10:00:00Z', totalAmount: 150.4, paidAmount: paid, paymentMethod: 'UPI', paymentStatus: paid === 150.4 ? 'PAID' : 'PARTIAL', items: [] });
  const invoice = (paid) => ({ id: 'INV-H1', client_id: C, sale_id: 'SAL-H1', invoice_number: '9', invoice_date: '2026-12-01', created_at: '2026-12-01T10:00:00Z', grand_total: 150.4, paid_amount: paid, payment_status: paid === 150.4 ? 'PAID' : 'PARTIAL', items: [] });
  const receipt = (id, amount) => ({ id, client_id: C, date: '2026-12-02', created_at: '2026-12-02T10:00:00Z', amount, payment_method: 'CASH', notes: null, allocated_to: [{ sale_id: 'SAL-H1', amount }] });
  const rowsOf = ({ invoiced, paid = 150.4, receipts = [receipt('P1', 100.1), receipt('P2', 50.3)], saleReceipts }) => buildClientStatement({
    client: { id: C }, sales: [bill(paid)], invoices: invoiced ? [invoice(paid)] : [], paymentHistory: receipts, saleReceipts, includeSettled: true,
  });
  const sum = (rows, k) => Math.round(rows.reduce((t, r) => t + r[k], 0) * 100) / 100;

  describe.each([['with an invoice', true], ['without one', false]])('%s', (_what, invoiced) => {
    it('has the receipts as its payments and no payment of 0; it closes at 0', () => {
      const rows = rowsOf({ invoiced });
      expect(rows.filter((r) => r.type === 'PAYMENT').map((r) => [r.id, r.credit])).toEqual([['P1', 100.1], ['P2', 50.3]]);
      expect([sum(rows, 'debit'), sum(rows, 'credit')]).toEqual([150.4, 150.4]);
      expect(closingBalance(rows)).toBeCloseTo(0, 6);
    });

    it('a payment in the cash book that was taken back is not listed either', () => {
      const book = [{ id: 1, amount: 150.4, date: '2026-12-01' }, { id: 2, amount: -150.4, date: '2026-12-02' }].map((r) => ({ ref_type: 'SALE', ref_id: 'SAL-H1', ...r }));
      const rows = rowsOf({ invoiced, saleReceipts: book });
      expect(rows.filter((r) => r.type === 'PAYMENT').map((r) => r.id)).toEqual(['P1', 'P2']);
      expect(closingBalance(rows)).toBeCloseTo(0, 6);
    });

    it('one paisa paid at the counter still shows', () => {
      const own = rowsOf({ invoiced, receipts: [receipt('P1', 100.1), receipt('P2', 50.29)] }).filter((r) => r.type === 'PAYMENT' && !/^P/.test(r.id));
      expect(own.map((r) => Math.round(r.credit * 100))).toEqual([1]);
    });

    it('what it still owes stays owed', () => {
      const rows = rowsOf({ invoiced, paid: 100.1, receipts: [receipt('P1', 100.1)] });
      expect(rows.filter((r) => r.type === 'PAYMENT').map((r) => r.id)).toEqual(['P1']);
      expect(closingBalance(rows)).toBeCloseTo(50.3, 6);
    });
  });
});

describe('entries of one day', () => {
  describe('a bill made offline on the phone in the morning, sent after a noon bill', () => {
    const D = '2026-12-25';
    const morning = { ...sale('SAL-am', D, 100, 40, 'CREDIT', 'PARTIAL'), created_at: `${D}T11:00:00Z`, sold_at: `${D}T03:30:00Z` };
    const noon = { ...sale('SAL-pm', D, 200, 0, 'CREDIT', 'UNPAID'), created_at: `${D}T06:30:00Z` };
    const inv = (s, n) => ({ id: `INV-${s.id}`, client_id: CID, sale_id: s.id, invoice_number: n, invoice_date: D, created_at: s.created_at, grand_total: s.totalAmount, paid_amount: 0, payment_status: 'UNPAID', items: [] });
    const bills = (rows) => rows.filter((r) => r.debit).map((r) => [r.debit, r.balance]);
    it.each([
      ['credit bills with invoices', [noon, morning], [inv(noon, '12'), inv(morning, '11')]],
      ['credit bills without invoices', [noon, morning], []],
      ['cash bills not paid', [noon, morning].map((s) => ({ ...s, paidAmount: 0, paymentMethod: 'CASH', paymentStatus: 'UNPAID' })), []],
    ])('%s: it stands where it was made, and the balance closes the same', (_what, sales, invoices) => {
      const rows = buildClientStatement({ client, sales, invoices });
      expect(bills(rows)).toEqual([[100, 100], [200, 300]]);
      expect(closingBalance(rows)).toBe(300);
      const without = buildClientStatement({ client, invoices, sales: sales.map(({ sold_at: _t, ...s }) => s) });
      expect(bills(without)).toEqual([[200, 200], [100, 300]]);
    });
    it('an invoice whose bill is not loaded stands by its own time', () => {
      const rows = buildClientStatement({ client, sales: [noon], invoices: [inv(noon, '12'), inv(morning, '11')] });
      expect(bills(rows)).toEqual([[200, 200], [100, 300]]);
    });
  });

  it('are in one order, whatever order a screen read its rows in', () => {
    const C = 'C1';
    const at = (h) => `2026-11-05T${h}:00:00+00:00`;
    const bills = ['b', 'a', 'c'].map((k, i) => ({ id: `SAL-${k}`, shopId: C, date: '2026-11-05', created_at: at(`0${i + 4}`), totalAmount: 100, paidAmount: 0, paymentMethod: 'CREDIT', paymentStatus: 'UNPAID', status: 'COMPLETED' }));
    const paid = ['z', 'y'].map((k, i) => ({ id: `PAY-${k}`, client_id: C, date: '2026-11-05', created_at: at(`1${i}`), amount: 10, payment_method: 'CASH', notes: '' }));
    const back = ['q', 'p'].map((k) => ({ id: `RET-${k}`, client_id: C, sale_id: 'SAL-a', date: '2026-11-05', created_at: at('12'), total_amount: 5 }));
    const ids = (turn) => buildClientStatement({ client: { id: C }, sales: turn(bills), paymentHistory: turn(paid), salesReturns: turn(back) }).map((r) => r.id);
    const asRead = ids((rows) => rows);
    expect(asRead).toHaveLength(7);
    expect(ids((rows) => [...rows].reverse())).toEqual(asRead);
    expect(asRead.filter((x) => String(x).includes('PAY'))).toEqual(['PAY-z', 'PAY-y']);
  });
});
