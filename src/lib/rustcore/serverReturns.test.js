import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll } from 'vitest';
import { toCoreReturn, compareReturn } from './returnShadow';
import { serverReturns, serverReturnsSql } from './serverReturns';
import answers from './__fixtures__/serverReturnAnswers.json';
import * as core from './pkg/bookledger_core_wasm.js';

/**
 * A return through the Rust core against the SERVER's own answers: the lines
 * write_sales_return_lines writes, the refund (sales_return_refund_total, and
 * sales_return_refund_capped for the cases held to their bill), the GST taken
 * back (sales_return_gst_amount) and the most that may be paid back
 * (client_refund_limit). No difference allowed. Where the answers come from:
 * `recorded` in the fixture.
 */
const every = serverReturns();
const cases = every.filter((c) => !c.held);
const held = every.filter((c) => c.held);
const rows = (s) => s.split(';').map((r) => r.split(',').map(Number));
const refund = rows(answers.refund);
const shares = rows(answers.shares);

if (process.env.RUST_RETURNS_SQL) writeFileSync(process.env.RUST_RETURNS_SQL, serverReturnsSql(every));

beforeAll(() => {
  core.initSync({ module: readFileSync(fileURLToPath(new URL('./pkg/bookledger_core_wasm_bg.wasm', import.meta.url))) });
});

describe('a return: the Rust core gives the server\'s answer', () => {
  it(`${cases.length} returns: refund, GST, pay-back limit and discount shares`, () => {
    expect([refund.length, shares.length]).toEqual([cases.length, cases.length]);
    const off = [];
    cases.forEach((c, i) => {
      const { ret, skip } = toCoreReturn(c.sale, c.lines, c.taxMode);
      expect(skip).toBeUndefined();
      const a = JSON.parse(core.return_totals(JSON.stringify(c.balance == null ? ret : { ...ret, balance_paise: c.balance }))).refund;
      const got = [a.total, a.gst, a.limit, ...a.shares].map(Number).join();
      const want = [...refund[i], ...shares[i]].join();
      if (got !== want) off.push({ i, case: c, core: got, server: want });
    });
    expect(off.slice(0, 3)).toEqual([]);
  }, 60000);

  it(`${held.length} returns held to their bill, many after an earlier return of the same product`, () => {
    const want = answers.held.split(';');
    expect(want.length).toBe(held.length);
    const off = [];
    const seen = { earlier: 0, refused: 0 };
    held.forEach((c, i) => {
      // Both returns, as the server does them: what the first took and gave back counts for the second.
      const state = { back: 0, paidBack: 0, lines: [] };
      const one = (lines) => {
        if (!lines.length) return '';
        const { ret, skip } = toCoreReturn(c.sale, lines, c.taxMode, state.lines);
        expect(skip).toBeUndefined();
        const walkIn = c.balance == null;
        const cash = walkIn && c.held.status !== 'PAID' ? { cash_left_paise: Math.round(c.held.paid * 100) - state.paidBack } : {};
        const a = JSON.parse(core.return_totals(JSON.stringify({
          ...ret, ...(walkIn ? {} : { balance_paise: c.balance }),
          left: { bill_total_paise: Math.round(c.held.total * 100), given_back_paise: state.back, ...cash },
        })));
        if (!a.ok) { expect(a.error.code).toBe('REFUND_ABOVE_BILL'); seen.refused += 1; return 'X'; }
        const { total, gst, limit, shares: s, rates } = a.refund;
        state.back += Number(total);
        if (walkIn) state.paidBack += Number(total);
        // The server stores the rate a line took, and counts by it next time.
        state.lines = lines.map((l, k) => ({ id: l.id, quantity: l.quantity, rate: l.rate, taxRate: rates[k] / 100 }));
        return [total, gst, limit, ...s].map(Number).join();
      };
      const first = one(c.first);
      if (first && first !== 'X') seen.earlier += 1;
      const got = `${first}/${one(c.lines)}`;
      if (got !== want[i]) off.push({ i, case: c, core: got, server: want[i] });
    });
    expect({ off: off.length, first: off.slice(0, 3) }).toEqual({ off: 0, first: [] });
    expect(seen.earlier).toBeGreaterThan(300);
    expect(seen.refused).toBeGreaterThan(20);
  }, 60000);

  it('the web\'s own refund: the same, but for a paisa on 14 (why: below)', () => {
    const n = {};
    for (const c of cases) {
      const r = compareReturn(core, c.sale, c.lines, c.taxMode);
      const k = r.status === 'different' ? r.cls : r.status;
      n[k] = (n[k] || 0) + 1;
    }
    // Of the 14, 11 are marked bills whose discount is larger than their goods: the refund is about
    // 0.00, and the two spread the discount over the lines a paisa apart (one refund by two paise,
    // the "unexplained" one). The other 3 are figures that end in exactly half a paisa.
    expect(n).toEqual({ same: 4786, 'float-half-paisa': 13, unexplained: 1 });
  }, 60000);
});
