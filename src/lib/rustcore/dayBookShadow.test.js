import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll, beforeEach, afterEach, vi } from 'vitest';

import { ALL_STORES, buildDayLedger } from '../dayBookView';
import { toCoreDay, compareDay, shadowDayBook } from './dayBookShadow';
import { shadowStats, shadowDifferences, FLAG_KEY, DEMO_TENANT_ID, __resetShadowForTests } from './shadow';
import { rng, pick, int } from './genBills';
import { otherCashRows } from '../dayBook';
import otherCases from '../../../shared/fixtures/day_book_other_cash.json';
import * as core from './pkg/bookledger_core_wasm.js';

const file = (p) => fileURLToPath(new URL(p, import.meta.url));
beforeAll(() => { core.initSync({ module: readFileSync(file('./pkg/bookledger_core_wasm_bg.wasm')) }); });

/**
 * A made-up shop. What happened is drawn first (this much money went into the
 * drawer, a bank or neither, that day, in that store; the drawer was last
 * counted then), added up in paise as it is drawn, and only then written down
 * the ways the app writes it. So the judge never reads a payment method, a
 * status or a store off a row: it shares no rule with the page or the core.
 */
const TODAY = 20;
const date = (n) => `2026-11-${String(n).padStart(2, '0')}`;
const rs = (p) => Number(p) / 100;
const CASH = ['CASH', 'cash', 'Cash'];
const BANK = ['UPI', 'upi', 'BANK', 'CARD', 'CHEQUE', 'NEFT', 'RTGS', 'TRANSFER'];
const UNSAID = [null, undefined, ''];
const OTHER = ['CREDIT', 'OTHER', 'wallet'];
// kind: [list, place in the core's answer, into the drawer (1) or out (-1), what is written for the drawer, a bank, neither]
const KINDS = [
  ['saleReceipts', 0, 1, [...CASH, ...UNSAID], BANK, OTHER],
  ['saleReceipts', 1, -1, [...CASH, ...UNSAID], BANK, OTHER],
  ['saleReceipts', 2, -1, [...CASH, ...UNSAID], BANK, OTHER],
  ['clientPayments', 3, 1, CASH, BANK, [...OTHER, ...UNSAID]],
  ['expenses', 4, -1, [...CASH, ...UNSAID], [...BANK, ...OTHER], null],
  ['purchaseMoney', 5, -1, [...CASH, ...UNSAID], BANK, OTHER],
  ['supplierPayments', 6, -1, [...CASH, ...UNSAID], [...BANK, ...OTHER], null],
  ['clientRefunds', 7, -1, [...CASH, ...UNSAID], [...BANK, ...OTHER], null],
];
const PER_STORE = ['saleReceipts', 'expenses'];
const LISTS = ['sales', 'expenses', 'clientPayments', 'purchaseMoney', 'supplierPayments', 'saleReceipts', 'clientRefunds'];
const lists = () => Object.fromEntries(LISTS.map((k) => [k, []]));

function writeRow(r, n, kind, day, amount, how, store) {
  const [, at] = KINDS[kind];
  const row = { id: `secret-${n}`, date: date(day), location_id: store, created_at: `${date(day)}T${10 + (n % 10)}:00:00+05:30`, note: 'secret' };
  if (at === 3 || at === 4 || at === 6) return { ...row, amount, payment_method: how };
  if (at === 5 || at === 7) return { ...row, amount, mode: how, direction: pick(r, ['OUT', undefined]) };
  return { ...row, amount, mode: how, direction: at ? 'OUT' : pick(r, ['IN', undefined]), note: at === 2 ? 'Collection reversed' : pick(r, ['Sale secret', 'Collection secret', null]) };
}

/** One of the day's bills, by what happened to it: what is still owed on it that evening. */
function bill(r, n) {
  const total = int(r, 1, 999999); const part = int(r, 0, total);
  const was = (paid, paidAmount, paymentStatus, paymentMethod, updated = TODAY) => ({
    owed: total - paid,
    row: { id: `secret-B${n}`, date: date(TODAY), totalAmount: rs(total), paidAmount: paidAmount == null ? null : rs(paidAmount), paymentStatus, paymentMethod, updated_at: date(updated), created_at: `${date(TODAY)}T09:00:00+05:30`, customerInfo: { id: pick(r, ['WALKIN', 'secret-C']), name: 'secret' } },
  });
  return pick(r, [
    () => was(total, total, 'PAID', pick(r, [...CASH, ...BANK])),
    () => was(total, null, 'UNPAID', 'CASH'), // from before the paid amount was kept
    () => was(part, part, 'PARTIAL', pick(r, BANK)),
    () => was(total, total + 500, 'PARTIAL', 'CASH'), // gave more than the bill
    () => was(0, 0, 'UNPAID', 'CREDIT'),
    () => was(0, null, 'UNPAID', 'credit'),
    () => was(part, part, 'PARTIAL', 'CREDIT'), // some at the counter
    () => was(total, total, 'PAID', 'CREDIT'),
    () => was(0, part, 'PARTIAL', 'CREDIT', TODAY + 1), // paid on a later day
    () => was(0, total, 'PAID', 'Credit', TODAY + 2),
    () => ({ ...was(0, part, 'VOIDED', pick(r, ['CASH', 'CREDIT'])), owed: 0 }),
  ])();
}

/** @param level  makes the day end on exactly 0 */
function shop(r, { level = false } = {}) {
  const storeFilter = pick(r, [ALL_STORES, ALL_STORES, 'S1']);
  const given = { ...lists(), selectedDate: date(TODAY), storeFilter, dayBook: [], gap: lists(), record: undefined };
  const mine = () => (storeFilter === ALL_STORES ? pick(r, [null, 'S1', 'S2', ALL_STORES]) : 'S1');
  const sums = Array.from({ length: 8 }, () => [0n, 0n]);
  let owed = 0n; let carried = 0n; let n = 0;
  const has = pick(r, ['saved', 'carried', 'carried', 'nothing']);
  const counted = int(r, 8, TODAY - 1);
  const start = pick(r, [0, int(r, -99999, 9999999)]);

  // The drawer's days: counted on one, nothing closed after it.
  const book = (day, over, store = storeFilter) => given.dayBook.push({ id: `secret-D${given.dayBook.length}`, date: date(day), location_id: store === ALL_STORES ? pick(r, [null, ALL_STORES]) : store, is_closed: true, opening_balance: 1, closing_balance: rs(int(r, 0, 99999)), physical_cash: null, ...over });
  if (has === 'saved') book(TODAY, { is_closed: r() < 0.5, opening_balance: rs(start) });
  if (has !== 'nothing') {
    // A saved closing is a sum, with a sum's binary noise in it.
    const part = int(r, 0, 99999);
    const by = r() < 0.5 ? { physical_cash: rs(start) } : { closing_balance: rs(start - part) + rs(part) };
    book(counted, by);
    if (r() < 0.5) book(int(r, 1, counted - 1), { physical_cash: 77 });
  }
  if (counted + 1 < TODAY && r() < 0.5) book(counted + 1, { is_closed: false, closing_balance: 0, physical_cash: 55 });
  if (r() < 0.5) book(TODAY + 1, { physical_cash: 99 });
  if (r() < 0.5) book(TODAY - 1, { physical_cash: 88 }, 'S9');
  given.dayBook.sort(() => r() - 0.5);
  given.record = has === 'saved' ? given.dayBook.find((b) => b.date === date(TODAY)) : undefined;

  const move = (kind, day, amount, went) => {
    const [list, at, sign, ...ways] = KINDS[kind];
    const other = PER_STORE.includes(list) && storeFilter !== ALL_STORES && r() < 0.3;
    const store = other ? pick(r, [null, 'S2', ALL_STORES]) : mine();
    (day === TODAY ? given : given.gap)[list].push(writeRow(r, n += 1, kind, day, rs(amount), pick(r, ways[went]), store));
    if (other || went === 2) return;
    if (day === TODAY) sums[at][went] += BigInt(amount);
    else if (went === 0 && day > counted && day < TODAY) carried += BigInt(sign * amount);
  };
  for (let i = int(r, 0, 25); i > 0; i -= 1) {
    const kind = int(r, 0, 7);
    move(kind, r() < 0.6 ? TODAY : int(r, 1, TODAY - 1), int(r, 0, 999999), int(r, 0, KINDS[kind][5] ? 2 : 1));
  }
  for (let i = int(r, 0, 8); i > 0; i -= 1) {
    const b = bill(r, i);
    const other = storeFilter !== ALL_STORES && r() < 0.3;
    given.sales.push({ ...b.row, location_id: other ? 'S2' : mine() });
    if (!other) owed += BigInt(b.owed);
  }
  const opening = has === 'nothing' ? 0n : BigInt(start) + (has === 'carried' ? carried : 0n);
  const figures = () => {
    const into = (w) => sums[0][w] - sums[1][w] + sums[3][w];
    const out = (w) => [2, 4, 5, 6, 7].reduce((t, k) => t + sums[k][w], 0n);
    return [opening, opening + into(0) - out(0), into(0), into(1), out(0), out(1), owed];
  };
  if (level) { const left = Number(figures()[1]); move(left > 0 ? 4 : 0, TODAY, Math.abs(left), 0); }
  return { given, judged: JSON.stringify({ ok: true, lines: [figures(), ...sums].map((l) => l.map(String)) }) };
}

function run(seed, count, o) {
  const r = rng(seed); const n = {}; const odd = []; let coreWrong = 0;
  for (let i = 0; i < count; i += 1) {
    const { given, judged } = shop(r, o);
    const mapped = toCoreDay(given);
    const c = compareDay(core, mapped, buildDayLedger(given));
    const k = c.cls || c.status;
    n[k] = (n[k] || 0) + 1;
    if (k !== 'same') { odd.push({ c, given }); continue; }
    if (core.day_book(JSON.stringify(mapped.input)) !== judged) coreWrong += 1;
  }
  expect(odd.slice(0, 1)).toEqual([]);
  return { ...n, coreWrong };
}

describe('a day of the Day Book: the Rust core against the page', () => {
  it('20,000 made-up days', () => { expect(run(20270401, 20000)).toEqual({ same: 20000, coreWrong: 0 }); }, 120000);
  it('5,000 that end on exactly 0: none is called a cash deficit', () => { expect(run(20270402, 5000, { level: true })).toEqual({ same: 5000, coreWrong: 0 }); }, 120000);
  it('a wrong figure, a paisa or a line, is not explained away', () => {
    const { given } = shop(rng(3)); const mapped = toCoreDay(given); const ledger = buildDayLedger(given);
    expect(compareDay(core, mapped, ledger).status).toBe('same');
    for (const k of ['openingBal', 'cashIn', 'bankOut', 'creditSales', 'cashSales', 'bankRefunds']) {
      expect(compareDay(core, mapped, { ...ledger, [k]: ledger[k] + 0.01 })).toMatchObject({ cls: 'unexplained', fields: [k] });
    }
    const last = ledger.entries[ledger.entries.length - 1];
    expect(compareDay(core, mapped, { ...ledger, entries: [{ ...last, runningBalance: last.runningBalance - 1 }] })).toMatchObject({ cls: 'unexplained', fields: ['logEnds'] });
    // A closing a hair below 0 has its own name; a deficit that is one does not get it.
    const nil = shop(rng(6), { level: true }).given; const flat = buildDayLedger(nil);
    expect(compareDay(core, toCoreDay(nil), { ...flat, closingBal: -1e-16 })).toMatchObject({ cls: 'day-deficit-of-nothing', fields: ['deficit'] });
    const [now] = ledger.closingBal < 0 ? [1] : [-1];
    expect(compareDay(core, mapped, { ...ledger, closingBal: now }).cls).toBe('unexplained');
  });
  it('other cash, which the core has no kind for, agrees too', () => {
    for (const { name, date: selectedDate, rows } of [...otherCases.days, ...otherCases.carry]) {
      const book = rows.account_transactions || [];
      const all = {
        ...lists(), expenses: rows.expenses || [], clientPayments: rows.client_payments || [], supplierPayments: rows.supplier_payments || [],
        purchaseMoney: book.filter((t) => t.ref_type === 'PURCHASE'), otherCash: otherCashRows(book, rows.accounts),
      };
      const on = (test) => Object.fromEntries(Object.entries(all).map(([k, l]) => [k, l.filter((x) => test(x.date))]));
      const given = {
        ...on((d) => d === selectedDate), gap: on((d) => d !== selectedDate), selectedDate, storeFilter: ALL_STORES,
        dayBook: rows.day_book, record: rows.day_book.find((b) => b.date === selectedDate),
      };
      const ledger = buildDayLedger(given);
      expect([name, compareDay(core, toCoreDay(given), ledger)]).toEqual([name, { status: 'same', fields: [] }]);
      expect(compareDay(core, toCoreDay(given), { ...ledger, otherCashOut: ledger.otherCashOut + 1 }).cls).toBe('unexplained');
    }
  });
  it('late cash, which the core does not know, is left out of the comparing', () => {
    for (let seed = 1; seed <= 12; seed += 1) {
      const { given } = shop(rng(seed));
      for (const late of [200.2, -50, -999999]) {
        const ledger = buildDayLedger({ ...given, late });
        expect(compareDay(core, toCoreDay(given), ledger)).toEqual({ status: 'same', fields: [] });
        expect(compareDay(core, toCoreDay(given), { ...ledger, closingBal: ledger.closingBal + 1 }).cls).toBe('unexplained');
      }
    }
  });
  it('an old day saved with binary noise is compared, not skipped', () => {
    const book = [{ date: date(3), is_closed: true, closing_balance: 0.1 + 0.2 }, { date: date(19), is_closed: true, closing_balance: 100.1 + 200.2 - 300.3 }];
    const given = { ...lists(), selectedDate: date(TODAY), storeFilter: ALL_STORES, gap: lists(), dayBook: book, record: { id: 'x', opening_balance: 0.1 + 0.2 } };
    expect(toCoreDay(given).input.lists.slice(0, 2)).toEqual([[[20261120, 1, 30]], [[20261103, 1, 0, 0, 30], [20261119, 1, 0, 0, 0]]]);
    for (const record of [given.record, undefined]) {
      const one = { ...given, record };
      expect(compareDay(core, toCoreDay(one), buildDayLedger(one)).status).toBe('same');
    }
  });
  it('what it cannot take is skipped with a reason', () => {
    const { given } = shop(rng(4));
    const skip = (over) => toCoreDay({ ...given, ...over }).skip;
    const row = { date: date(TODAY), amount: 1, payment_method: 'CASH', location_id: 'S1' };
    expect([skip({ expenses: [{ ...row, amount: 1.005 }] }), skip({ expenses: [{ ...row, date: null }] }), skip({ selectedDate: '' }), skip({ clientPayments: Array(20001).fill(row) })])
      .toEqual(['amount', 'date', 'date', 'too-many-rows']);
  });
});

describe('the switch', () => {
  const memory = (init = {}) => { const m = new Map(Object.entries(init)); return { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k) }; };
  let warn;
  beforeEach(() => { __resetShadowForTests(); warn = vi.spyOn(console, 'warn').mockImplementation(() => {}); });
  afterEach(() => warn.mockRestore());
  it('the core is not loaded when off; counted when on; nothing personal kept; bad input never throws; the page\'s figures stay', async () => {
    const load = vi.fn(() => core); const on = memory({ [FLAG_KEY]: '1' });
    const { given } = shop(rng(5)); const ledger = buildDayLedger(given); const before = JSON.stringify([given, ledger]);
    const ask = (who, storage, l = ledger) => shadowDayBook(who, given, l, { storage, loadCore: load });
    expect(await ask('another-shop', on)).toEqual({ status: 'off' });
    expect(await ask(DEMO_TENANT_ID, memory())).toEqual({ status: 'off' });
    expect(load).not.toHaveBeenCalled();
    expect((await ask(DEMO_TENANT_ID, on)).status).toBe('same');
    await ask(DEMO_TENANT_ID, on, { ...ledger, cashIn: ledger.cashIn + 1 });
    expect(shadowStats(on).where['day-book']).toMatchObject({ compared: 2, same: 1, different: 1 });
    expect(JSON.stringify(shadowDifferences(on))).not.toMatch(/secret|S1|CASH/);
    expect(JSON.stringify([given, ledger])).toBe(before);
    await expect(shadowDayBook(DEMO_TENANT_ID, null, null, { storage: on, loadCore: load })).resolves.toBeTruthy();
  });
  it('the page asks once the day is read, and never waits for it', () => {
    const src = readFileSync(file('../../pages/DayBook.jsx'), 'utf8');
    expect(src).toContain('if (dayRead) shadowDayBook(');
    expect(src).toContain('const dayRead = !dbLoading && !unread && !noCarry;');
    expect(src).not.toMatch(/(await|=) shadowDayBook\(/);
  });
});
