import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll } from 'vitest';
import { toCoreReturn, compareReturn } from './returnShadow';
import { serverReturns, serverReturnsSql, knownOf } from './serverReturns';
import { returnRefund, closesBill } from '../returnRefund';
import answers from './__fixtures__/serverReturnAnswers.json';
import * as core from './pkg/bookledger_core_wasm.js';

/**
 * A return through the Rust core against the SERVER's own answers, recorded on
 * DEV: the lines write_sales_return_lines writes, the refund
 * (sales_return_refund_total), the GST taken back (sales_return_gst_amount) and
 * the most that may be paid back (client_refund_limit). No difference allowed.
 *
 * With them the discounted bills without GST (20270294) and the last return of a
 * bill, which closes on what was paid (20270295): what the server knew of those
 * bills (`known`) goes to the core and to the web as the form knows it. All were
 * recorded on a local database with the function bodies of the repo's migrations,
 * 20270295 included, NOT on production.
 */
const cases = serverReturns();
const rows = (s) => s.split(';').map((r) => r.split(',').map(Number));
const refund = rows(answers.refund);
const shares = rows(answers.shares);
const told = rows(answers.known);
const firstLast = cases.findIndex((c) => c.before);
const known = cases.map((c, i) => (c.before ? knownOf(c, told[i - firstLast]) : null));

if (process.env.RUST_RETURNS_SQL) writeFileSync(process.env.RUST_RETURNS_SQL, serverReturnsSql(cases));

beforeAll(() => {
  core.initSync({ module: readFileSync(fileURLToPath(new URL('./pkg/bookledger_core_wasm_bg.wasm', import.meta.url))) });
});

describe('a return: the Rust core gives the server\'s answer', () => {
  it(`${cases.length} returns: refund, GST, pay-back limit and discount shares`, () => {
    expect([refund.length, shares.length]).toEqual([cases.length, cases.length]);
    const off = [];
    cases.forEach((c, i) => {
      const { ret, skip } = toCoreReturn(c.sale, c.lines, c.taxMode, known[i]);
      expect(skip).toBeUndefined();
      const a = JSON.parse(core.return_totals(JSON.stringify(c.balance == null ? ret : { ...ret, balance_paise: c.balance }))).refund;
      const got = [a.total, a.gst, a.limit, ...a.shares].map(Number).join();
      const want = [...refund[i], ...shares[i]].join();
      if (got !== want) off.push({ i, case: c, core: got, server: want });
    });
    expect(off.slice(0, 3)).toEqual([]);
  }, 60000);

  it('the web\'s own refund: the same, or one paisa from a price on half a paisa', () => {
    const n = {};
    cases.forEach((c, i) => {
      const r = compareReturn(core, c.sale, c.lines, c.taxMode, { known: known[i] });
      const k = r.status === 'different' ? r.cls : r.status;
      n[k] = (n[k] || 0) + 1;
    });
    expect(n).toEqual({ same: 5586, 'float-half-paisa': 14 });
  }, 60000);

  it('among them: discounted bills without GST, and last returns on both sides of the rupee', () => {
    const n = { noGst: 0, closes: 0, settled: 0, stays: 0 };
    cases.forEach((c, i) => {
      if (!c.sale.gst_after_discount && c.taxMode === 'NONE' && c.sale.discount > 0) n.noGst += 1;
      if (!closesBill(c.sale, c.lines, known[i])) return;
      n.closes += 1;
      const own = Math.round(returnRefund(c.sale, c.lines, c.taxMode).total * 100);
      const rest = Math.max(told[i - firstLast][0] - told[i - firstLast][1], 0);
      if (own !== rest) n[refund[i][0] === rest ? 'settled' : 'stays'] += 1;
    });
    expect(n).toEqual({ noGst: 950, closes: 675, settled: 167, stays: 291 });
  });
});
