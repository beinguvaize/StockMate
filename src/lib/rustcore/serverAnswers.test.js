import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll } from 'vitest';
import { toCoreBill } from './shadow';
import { serverBills, serverSql } from './serverBills';
import answers from './__fixtures__/serverAnswers.json';
import * as core from './pkg/bookledger_core_wasm.js';

/**
 * The Rust core against the SERVER's own answers. sameAnswer.test.js compares
 * the core with the web's sums; this holds it to what the database works out:
 *   till_bill_totals   the bill rule the core is written from
 *   sale_gst_amount    the GST of a saved bill: the ledger and the GST returns
 * The answers were recorded on DEV (serverBills.js says how). No difference is
 * allowed: where the web and the core part, the core must be the server.
 */
const bills = serverBills();
const rows = (s) => s.split(';').map((r) => r.split(',').map(Number));
const bill = rows(answers.bill);
const shares = rows(answers.shares);
const booksGst = rows(answers.books_gst);

if (process.env.RUST_CORE_SQL) writeFileSync(process.env.RUST_CORE_SQL, serverSql(bills));

beforeAll(() => {
  core.initSync({ module: readFileSync(fileURLToPath(new URL('./pkg/bookledger_core_wasm_bg.wasm', import.meta.url))) });
});

describe('the Rust core gives the server\'s answer', () => {
  it('has one recorded answer per bill', () => {
    expect([bill.length, shares.length, booksGst.length]).toEqual([bills.length, bills.length, bills.length]);
  });

  it(`${bills.length} bills: every figure and every line's share of the discount`, () => {
    const off = [];
    const count = {};
    bills.forEach((b, i) => {
      const mapped = toCoreBill(b.cart, { taxMode: b.taxMode, discount: b.discount });
      expect(mapped.skip).toBeUndefined();
      const t = JSON.parse(core.bill_totals(JSON.stringify(mapped.bill))).totals;
      const got = [t.subtotal, t.discount, t.taxable, t.gst, t.total, ...t.shares, t.gst].map(Number);
      const want = [...bill[i], ...shares[i], ...booksGst[i]];
      if (got.join() !== want.join()) off.push({ i, bill: b, core: got.join(), server: want.join() });
      const k = `${b.kind} ${b.taxMode}`;
      count[k] = (count[k] || 0) + 1;
    });
    expect(off.slice(0, 3)).toEqual([]);
    // Every tax mode really is exercised.
    for (const m of ['INCLUSIVE', 'EXCLUSIVE', 'NONE']) expect(count[`typed ${m}`]).toBeGreaterThan(200);
  }, 60000);
});
