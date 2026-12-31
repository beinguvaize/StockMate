import { describe, it, expect } from 'vitest';
import {
  clientFacts, clientRows, filterClientRows, chipCounts, clientKpis, clientSummary, spanWords,
  rangeStartFor, reminderText, phoneDigits, whatsappUrl, smsUrl, money, limitUse, creditWords,
  accountWords, ageTone, initialsOf, dayMonth, ledgerWindow,
} from './clientView';

const NOW = Date.UTC(2026, 10, 26, 12); // 26 Nov 2026

const clients = [
  { id: 'c1', name: 'Shop One', contact: 'Person A', outstanding_balance: 1000 },
  { id: 'c2', name: 'Shop Two', outstanding_balance: 500 },
  { id: 'c3', name: 'Shop Three', outstanding_balance: 0 },
  { id: 'c4', name: 'Shop Four', outstanding_balance: -200 },
];
const sales = [
  { id: 's1', shopId: 'c1', date: '2026-10-01', created_at: '2026-10-01T10:00:00Z', totalAmount: 800, paidAmount: 0 },
  { id: 's2', shopId: 'c1', date: '2026-11-20', created_at: '2026-11-20T10:00:00Z', totalAmount: 400, paidAmount: 200 },
  { id: 's3', shopId: 'c2', date: '2026-11-10', totalAmount: 500, paidAmount: 0 },
  { id: 's4', shopId: 'c3', date: '2026-11-01', totalAmount: 300, paidAmount: 300 },
  { id: 's5', shopId: 'c1', date: '2026-11-21', totalAmount: 900, paidAmount: 0, voided_at: '2026-11-21T11:00:00Z' },
];
const pays = [
  { id: 'p1', client_id: 'c1', date: '2026-11-22', amount: 300 },
  { id: 'p2', client_id: 'c2', date: '2026-10-30', amount: 100 },
];

describe('clientFacts / clientRows (today\'s rules, moved)', () => {
  const facts = clientFacts(clients, sales, pays, NOW);
  const rows = clientRows(clients, facts, NOW);

  it('lists unpaid bills oldest first and dates the oldest, without the voided s5', () => {
    expect(facts.c1.unpaid.map((b) => b.id)).toEqual(['s1', 's2']);
    expect(facts.c1.oldestUnpaid).toBe('2026-10-01');
    expect(facts.c3.unpaid).toEqual([]);
  });

  it('takes the latest of a sale or a payment as last activity', () => {
    expect(facts.c1.lastKind).toBe('Payment');
    expect(facts.c2.lastKind).toBe('Sale');
  });

  it('sorts biggest balance first and ages only owing clients', () => {
    expect(rows.map((r) => r.id)).toEqual(['c1', 'c2', 'c3', 'c4']);
    expect(rows[0]._age).toBe(56);
    expect(rows[2]._age).toBeNull();
  });

  it('filters Owing, Overdue and All, and searches name, contact, phone, GSTIN', () => {
    expect(filterClientRows(rows, { filter: 'OWING' }).map((r) => r.id)).toEqual(['c1', 'c2']);
    expect(filterClientRows(rows, { filter: 'OVERDUE' }).map((r) => r.id)).toEqual(['c1']);
    expect(filterClientRows(rows, { filter: 'ALL' })).toHaveLength(4);
    expect(filterClientRows(rows, { filter: 'ALL', query: 'person a' }).map((r) => r.id)).toEqual(['c1']);
    expect(chipCounts(rows)).toEqual({ OWING: 2, OVERDUE: 1, ADVANCE: 1, SETTLED: 1, ALL: 4 });
    expect(filterClientRows(rows, { filter: 'ADVANCE' })).toHaveLength(1);
  });

  it('counts only the part of a balance on bills over 30 days old, scaled to the balance (phone rule)', () => {
    const k = clientKpis(clients, facts, pays, { now: NOW, monthStart: '2026-11-01' });
    expect(k.receivable).toBe(1500);
    // c1: bills 800 (56 days) + 200 (6 days) = 1000, balance 1000 → 800.
    expect(k.overdue).toBe(800);
    expect(rows[0]._overdue).toBe(800);
    expect(rows[1]._overdue).toBe(0);
    expect(k.overdueCount).toBe(1);
    expect(k.oldest).toBe(56);
    expect(k.oldestName).toBe('Shop One');
    expect(k.collected).toBe(300);
    expect(k.receipts).toBe(1);
  });
});

describe('a voided bill is not an unpaid bill', () => {
  // The oldest and the biggest, so it would lead every one of these screens.
  const dead = { id: 'v1', shopId: 'c1', date: '2026-08-01', totalAmount: 5000, paidAmount: 0 };
  it.each([
    ['voided_at', { voided_at: '2026-08-02T10:00:00Z' }],
    ['status VOIDED', { status: 'VOIDED' }],
    ['paymentStatus VOIDED', { paymentStatus: 'VOIDED' }],
    ['deleted_at', { deleted_at: '2026-08-02T10:00:00Z' }],
    ['a UPI payment that failed', { paymentStatus: 'FAILED' }],
  ])('%s: not listed, not the oldest, not in the reminder', (_, over) => {
    const withDead = [{ ...dead, ...over }, ...sales];
    const facts = clientFacts(clients, withDead, pays, NOW);
    expect(facts.c1.unpaid.map((b) => b.id)).toEqual(['s1', 's2']);
    expect(facts.c1.oldestUnpaid).toBe('2026-10-01');
    expect(clientRows(clients, facts, NOW)[0]._age).toBe(56);
    expect(clientKpis(clients, facts, pays, { now: NOW, monthStart: '2026-11-01' }).oldest).toBe(56);
    const text = reminderText({ client: clients[0], amount: 1000, bills: facts.c1.unpaid });
    expect(text).toContain('the oldest bill from 1 Oct');
    expect(text).not.toContain('v1');
  });

  it('a client whose only bill was voided has none and no age', () => {
    const facts = clientFacts([clients[0]], [{ ...dead, voided_at: 'x' }], [], NOW);
    expect(facts.c1.unpaid).toEqual([]);
    expect(facts.c1.oldestUnpaid).toBeNull();
    expect(clientRows([clients[0]], facts, NOW)[0]._age).toBeNull();
  });
});

describe('clientSummary (new)', () => {
  it('totals the client\'s bills, leaving out a voided one', () => {
    const s = clientSummary(sales, 'c1', '2026-11-26');
    expect(s.bills).toBe(2);
    expect(s.total).toBe(1200);
    expect(s.avg).toBe(600);
    expect(s.first).toBe('2026-10-01');
    expect(s.since).toBe('Oct 2026');
    expect(s.sinceSpan).toBe('1 month');
    expect(s.last).toBe('2026-11-20');
    expect(s.lastWords).toBe('20 Nov');
  });

  it('says Today for a bill today, and is empty for a client with no bills', () => {
    expect(clientSummary([{ id: 'x', shopId: 'c9', date: '2026-11-26', totalAmount: 10 }], 'c9', '2026-11-26').lastWords).toBe('Today');
    expect(clientSummary(sales, 'nobody', '2026-11-26').bills).toBe(0);
  });

  it('counts span in calendar months', () => {
    expect(spanWords('2025-03-10', '2026-11-26')).toBe('1 year 8 months');
    expect(spanWords('2025-03-30', '2026-03-29')).toBe('11 months');
    expect(spanWords('2026-11-20', '2026-11-26')).toBe('under a month');
  });
});

describe('account page period', () => {
  it('starts the month, three months back and the financial year in shop days', () => {
    expect(rangeStartFor('1M', '2026-11-26')).toBe('2026-11-01');
    expect(rangeStartFor('3M', '2026-11-26')).toBe('2026-08-26');
    expect(rangeStartFor('FY', '2026-11-26')).toBe('2026-04-01');
    expect(rangeStartFor('FY', '2027-02-10')).toBe('2026-04-01');
    expect(rangeStartFor('ALL', '2026-11-26')).toBeNull();
  });
});

describe('payment reminder (text only)', () => {
  const bills = [{ id: 'S-1', date: '2026-10-16', due: 3200 }, { id: 'S-2', date: '2026-11-08', due: 6280 }];

  it('greets the contact person and names the oldest bill', () => {
    const t = reminderText({ client: { name: 'Shop One', contact: 'Person A' }, shopName: 'Test Store', amount: 9480, bills, upi: 'test@upi' });
    expect(t).toContain('Namaste Person,');
    expect(t).toContain('₹9,480 due, the oldest bill from 16 Oct');
    expect(t).toContain('S-2 · 8 Nov · ₹6,280');
    expect(t).toContain('UPI: test@upi');
  });

  it('drops the bill list when asked and words a firm reminder', () => {
    const t = reminderText({ client: { name: 'Shop One' }, shopName: 'Test Store', amount: 100, bills, withBills: false, tone: 'FIRM' });
    expect(t).toContain('Dear Shop One');
    expect(t).not.toContain('S-1');
  });

  it('uses the phone number, never the contact name', () => {
    expect(phoneDigits('98450 11223')).toBe('919845011223');
    expect(phoneDigits('+91 98450-11223')).toBe('919845011223');
    expect(phoneDigits('')).toBe('');
    expect(whatsappUrl('9845011223', 'a b')).toBe('https://wa.me/919845011223?text=a%20b');
    expect(smsUrl('9845011223', 'hi')).toBe('sms:919845011223?body=hi');
  });
});

describe('small words', () => {
  it('formats money with Indian grouping, paise only when present', () => {
    expect(money(184300)).toBe('₹1,84,300');
    expect(money(12.5)).toBe('₹12.50');
    expect(money(12400, '₹', { paise: 'always' })).toBe('₹12,400.00');
    expect(money(-500)).toBe('−₹500');
  });

  it('describes credit and account type', () => {
    expect(creditWords({ credit_days: 30, credit_limit: 15000 })).toBe('Net 30 · limit ₹15,000');
    expect(creditWords({})).toBe('Cash on delivery');
    expect(accountWords({ client_type: 'B2B', price_tier: 'WHOLESALE' })).toBe('B2B · Wholesale price');
  });

  it('measures the credit limit the way the old bar did', () => {
    expect(limitUse(12400, 15000)).toEqual({ pct: (12400 / 15000) * 100, over: false, left: 2600 });
    expect(limitUse(16000, 15000).pct).toBe(100);
    expect(limitUse(100, 0)).toBeNull();
  });

  it('bands ages, makes initials, writes day and month', () => {
    expect([ageTone(5), ageTone(30), ageTone(60), ageTone(null)]).toEqual(['neutral', 'warn', 'bad', 'neutral']);
    expect(initialsOf('Shop One')).toBe('SO');
    expect(dayMonth('2026-10-16')).toBe('16 Oct');
  });
});

describe('ledgerWindow (moved from the account page)', () => {
  const rows = [
    { id: 'a', date: '2026-10-05', debit: 1000, credit: 0, balance: 1000 },
    { id: 'b', date: '2026-10-20', debit: 0, credit: 400, balance: 600 },
    { id: 'c', date: '2026-11-03', debit: 500, credit: 0, balance: 1100 },
    { id: 'd', date: '2026-11-10', debit: 0, credit: 100, balance: 1000 },
  ];
  it('carries the balance in and totals only the window', () => {
    const w = ledgerWindow(rows, '2026-11-01');
    expect(w.opening).toBe(600);
    expect(w.inRange.map((r) => r.id)).toEqual(['c', 'd']);
    expect(w.hiddenBefore).toBe(2);
    expect([w.debit, w.credit, w.closing]).toEqual([500, 100, 1000]);
    expect(w.opening + w.debit - w.credit).toBe(w.closing);
  });
  it('shows everything with no window', () => {
    const w = ledgerWindow(rows, null);
    expect([w.opening, w.hiddenBefore, w.debit]).toEqual([0, 0, 1500]);
  });
  it('a last day changes nothing when it is left out or after every row', () => {
    for (const start of [null, '2026-10-01', '2026-11-01', '2026-12-01']) {
      const before = ledgerWindow(rows, start);
      for (const end of [undefined, null, '', '2026-11-10', '2027-01-01']) expect(ledgerWindow(rows, start, end)).toEqual(before);
    }
  });
  it('stops after its last day and closes at the balance of that day', () => {
    const w = ledgerWindow(rows, '2026-10-10', '2026-11-05');
    expect(w.inRange.map((r) => r.id)).toEqual(['b', 'c']);
    expect([w.opening, w.hiddenBefore, w.debit, w.credit, w.closing]).toEqual([1000, 1, 500, 400, 1100]);
    expect(ledgerWindow(rows, '2026-09-01', '2026-09-30')).toMatchObject({ opening: 0, closing: 0, inRange: [] });
    const late = [{ id: 'x', date: '2026-10-31T18:30:00', debit: 5, credit: 0, balance: 5 }];
    expect(ledgerWindow(late, '2026-10-01', '2026-10-31').closing).toBe(5);
  });
});

describe('one ±0.50 rule for the filters and counts', () => {
  const row = (id, out) => ({ id, name: id, _out: out });
  const rows = [row('a', 300), row('b', 0.3), row('c', -100), row('d', -2500), row('e', -0.4), row('f', 0.51)];
  it('Owing keeps only rows that read "Owes you"', () => {
    expect(filterClientRows(rows, { filter: 'OWING' }).map((r) => r.id)).toEqual(['a', 'f']);
    expect(chipCounts(rows).OWING).toBe(2);
  });
  it('Advance is sorted biggest advance first', () => {
    expect(filterClientRows(rows, { filter: 'ADVANCE' }).map((r) => r.id)).toEqual(['d', 'c']);
  });
  it('Settled holds everything within half a rupee', () => {
    expect(filterClientRows(rows, { filter: 'SETTLED' }).map((r) => r.id)).toEqual(['b', 'e']);
    expect(chipCounts(rows).SETTLED).toBe(2);
  });
  it('the owed total leaves out a settled-looking balance', () => {
    const k = clientKpis([{ id: 'x', name: 'x', outstanding_balance: 0.3 }, { id: 'y', name: 'y', outstanding_balance: 200 }], {}, [], { monthStart: '2026-12-01' });
    expect(k.receivable).toBe(200);
    expect(k.owingCount).toBe(1);
  });
});

describe('last activity leaves out bills that are not live', () => {
  const dead = { id: 'v2', shopId: 'c1', date: '2026-10-25', totalAmount: 50, paidAmount: 0 };
  it.each([
    ['voided_at', { voided_at: '2026-10-26T10:00:00Z' }],
    ['status VOIDED', { status: 'VOIDED' }],
    ['paymentStatus VOIDED', { paymentStatus: 'VOIDED' }],
    ['deleted_at', { deleted_at: '2026-10-26T10:00:00Z' }],
    ['a UPI payment that failed', { paymentStatus: 'FAILED' }],
  ])('%s: a client whose only bill it is has none', (_, over) => {
    const facts = clientFacts([clients[0]], [{ ...dead, ...over }], [], NOW);
    expect(facts.c1.lastActivity).toBeNull();
    expect(facts.c1.lastKind).toBe('');
  });

  it('an earlier payment stays the last activity', () => {
    const facts = clientFacts([clients[0]], [{ ...dead, date: '2026-12-01', voided_at: 'x' }], pays, NOW);
    expect([facts.c1.lastKind, facts.c1.lastActivity]).toEqual(['Payment', '2026-11-22']);
  });
});
