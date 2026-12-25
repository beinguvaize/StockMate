import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll } from 'vitest';
import { toCoreReturn, compareReturn } from './returnShadow';
import { serverReturns, serverReturnsSql } from './serverReturns';
import { returnRefund } from '../returnRefund';
import answers from './__fixtures__/serverReturnAnswers.json';
import * as core from './pkg/bookledger_core_wasm.js';

/**
 * A return through the Rust core against the SERVER's own answers, recorded on
 * DEV: the lines write_sales_return_lines writes, the refund
 * (sales_return_refund_total), the GST taken back (sales_return_gst_amount) and
 * the most that may be paid back (client_refund_limit). No difference allowed.
 *
 * The core does not have the rule of 20270294 yet (a discounted bill without
 * GST): those returns are passed over here, and the web's own refund is held
 * against the server's instead. Their answers, with every other, were recorded
 * on a local database of all the repo's migrations (20270295 included).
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
    let without = 0;
    cases.forEach((c, i) => {
      const { ret, skip } = toCoreReturn(c.sale, c.lines, c.taxMode);
      if (skip === 'no-gst-discount') { without += 1; return; }
      expect(skip).toBeUndefined();
      const a = JSON.parse(core.return_totals(JSON.stringify(c.balance == null ? ret : { ...ret, balance_paise: c.balance }))).refund;
      const got = [a.total, a.gst, a.limit, ...a.shares].map(Number).join();
      const want = [...refund[i], ...shares[i]].join();
      if (got !== want) off.push({ i, case: c, core: got, server: want });
    });
    expect(off.slice(0, 3)).toEqual([]);
    expect(without).toBe(878);
  }, 60000);

  it('the web\'s own refund: the same, or one paisa from a price on half a paisa', () => {
    const n = {};
    for (const c of cases) {
      const r = compareReturn(core, c.sale, c.lines, c.taxMode);
      const k = r.status === 'different' ? r.cls : r.status;
      n[k] = (n[k] || 0) + 1;
    }
    expect(n).toEqual({ same: 3908, 'float-half-paisa': 14, skipped: 878 });
  }, 60000);

  it('a discounted bill without GST: the web gives the refund of the server', () => {
    const n = {};
    cases.forEach((c, i) => {
      if (toCoreReturn(c.sale, c.lines, c.taxMode).skip !== 'no-gst-discount') return;
      const by = Math.round(returnRefund(c.sale, c.lines, c.taxMode).total * 100) - refund[i][0];
      n[by] = (n[by] || 0) + 1;
    });
    expect(n).toEqual({ 0: 878 });
  });
});
