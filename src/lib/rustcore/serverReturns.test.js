import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll } from 'vitest';
import { toCoreReturn, compareReturn } from './returnShadow';
import { serverReturns, serverReturnsSql } from './serverReturns';
import answers from './__fixtures__/serverReturnAnswers.json';
import * as core from './pkg/bookledger_core_wasm.js';

/**
 * A return through the Rust core against the SERVER's own answers, recorded on
 * DEV: the lines write_sales_return_lines writes, the refund
 * (sales_return_refund_total), the GST taken back (sales_return_gst_amount) and
 * the most that may be paid back (client_refund_limit). No difference allowed.
 */
const cases = serverReturns();
const rows = (s) => s.split(';').map((r) => r.split(',').map(Number));
const refund = rows(answers.refund);
const shares = rows(answers.shares);

if (process.env.RUST_RETURNS_SQL) writeFileSync(process.env.RUST_RETURNS_SQL, serverReturnsSql(cases));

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

  it('the web\'s own refund: the same, or one paisa from a price on half a paisa', () => {
    const n = {};
    for (const c of cases) {
      const r = compareReturn(core, c.sale, c.lines, c.taxMode);
      const k = r.status === 'different' ? r.cls : r.status;
      n[k] = (n[k] || 0) + 1;
    }
    expect(n).toEqual({ same: 4785, 'float-half-paisa': 15 });
  }, 60000);
});
