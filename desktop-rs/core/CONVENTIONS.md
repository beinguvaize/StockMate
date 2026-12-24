# Conventions of the shared core

The core repeats rules that already exist. It never makes one up. Where the server has a rule, the server is right; where it has none (estimates), the web's own code is, and the module says so at the top.

## Units: integers only, no floats
| What | Type | Unit |
|---|---|---|
| Money | `i64` | paise (minor units; `money::Currency` holds the decimals) |
| Quantity | `i64`, `_milli` | thousandths |
| Unit price | `i64`, `_e4` | 1/10,000 rupee |
| Longer price, percent, fee | `wide::Dec` | exact decimal, up to 18 places |
| GST rate | `u32`, `_bp` | basis points (5% = 500) |

Products over many lines: `i128`, or `BigInt` when a `Dec` is involved. Across the WASM boundary results go as decimal strings.

## Rounding
One rule, as Postgres `ROUND(numeric)`: nearest, a half away from zero. Use `money::round_div` or `wide::round_big`, nothing else. Keep the exact value to the end and round each figure once.

| Where | Rule |
|---|---|
| Line value | not rounded: quantity x price stays exact |
| Line discount (till) | the unit price becomes `ROUND(price - discount / qty, 4)` |
| Bill discount share | each `ROUND(d x value / subtotal, 2)`; the last line takes the rest |
| GST | exact per line, after the discount share; the sum is rounded once |
| Bill total | rounded once from the exact sum, so taxable + GST can differ from it by a paisa |
| CGST / SGST on a bill | `money::halves`: the first takes the odd paisa |
| Refund, prices before GST | `ROUND(goods) + ROUND(GST)`: two roundings, unlike the bill |
| Refund, prices with GST or no GST | `ROUND(goods)` |
| Quotation, proforma, challan | to the rupee, then charges and bill discount; CGST and SGST each rounded on their own |

A sum of saved figures (balance, day book, P&L) adds figures that are already rounded. Do not work them out again from the lines unless the server function does.

## Inputs
The core reads no database, network, clock or settings. The caller settles first, and passes plain values:
- which shop, which rows (deleted and voided ones handled as the server function does), which dates; the day already in the shop's time zone (`clock::Clock` for "now");
- the tax mode as an exact code, and whether a bill carries the `gst_after_discount` mark;
- numbers already in the units above. A value that does not fit exactly is refused or skipped with a reason, never rounded on the way in.

No names, phone numbers or real ids: a row number is enough to match two lists. Bad input is an error, not a panic.

## Pinning a rule to the server
1. Name the SQL function and migration in the module's notes. Copy its steps, odd ones included.
2. Write a seeded generator of made-up cases and the SQL that asks the server's own functions about them. The SQL runs copies of the live function bodies over temporary tables, so it reads and writes no shop. Models: `src/lib/rustcore/serverBills.js`, `serverReturns.js`.
3. Save the answers, with the md5 of every function asked, in `src/lib/rustcore/__fixtures__/`. The test allows no difference.
4. Add a few cases worked out by hand as Rust tests.

To record again, on the DEV project only, after a function or the cases change:

```sh
RUST_CORE_SQL=/tmp/bills.sql      npx vitest run src/lib/rustcore/serverAnswers.test.js
RUST_RETURNS_SQL=/tmp/returns.sql npx vitest run src/lib/rustcore/serverReturns.test.js
```

Run the written file on DEV. It returns one row, `answers`: that is the fixture. Look at what changed before saving it. A fixture does not notice a changed function by itself: compare the md5s when a migration touches one.

## The WASM package
`src/lib/rustcore/pkg` is built in CI and checked in. After changing a rule the browser uses: push, run `gh workflow run rust-core-wasm.yml --ref <branch>`, copy the files in, update `BUILD_INFO.txt`, `README.md` and `SOURCE.json` (steps in `pkg/README.md`). `wasmPackage.test.js` fails if:
- the rule files listed in `SOURCE.json` no longer match their hashes (add a new rule file to that list);
- the file passes its size limit (250,000 bytes, 103,000 gzipped). Raise it only on purpose, and say so in the PR. Code the browser does not call costs nothing: export only what the web uses;
- anything but `shadow.js` loads it.

## Frozen
- **Profit and COGS.** Batch cost first in, first out, with the cost price as fallback; the saved `sales.totalCogs` is the truth. The core reads that figure. It never works out or corrects a cost, and a difference is reported, not fixed here.
- **Offline sales on the web**: the sale queue and sync code.
- Money is written by the server. Figures from the core are for showing and checking.

Changes to `bill.rs`, `wide.rs` and `money.rs` go in small PRs both sides know about: the till and the web share them.
