# Conventions of the shared core

The core repeats rules that already exist. It never makes one up. Where the server has a rule, the server is right; where it has none (estimates, loans, statement rows, ageing, the totals of a GST return, the Day Book) or runs the web's code (pay runs), the web's own code is, and the module says so at the top.

## Units: integers only, no floats
| What | Type | Unit |
|---|---|---|
| Money | `i64` | paise (minor units; `money::Currency` holds the decimals) |
| Quantity on a bill or estimate | `i64`, `_milli` | thousandths |
| Quantity on a return | `i64`, `_micro` | millionths |
| Unit price | `i64`, `_e4` | 1/10,000 rupee |
| Longer price, percent, fee | `wide::Dec` | exact decimal, up to 18 places |
| Price made by dividing (a pack, a part pack, GST taken out), on an estimate | `Dec` and `price_per` | the fraction it was made from, not the divided digits (see Pack prices) |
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
| Purchase bill | GST rounded once per line; the bill is the sum of its lines; round-off up to Rs 1 on one line |
| Loan instalment, interest, principal | to the rupee, each once; the next interest is on the balance after that rounding |
| Pay for a period, PF, professional tax, TDS, net pay | to the rupee, each once; the deductions are worked out on the rounded pay |
| ESI | up to the next rupee |
| Statement balance, age groups | sums of saved figures; only an unpaid amount is rounded, to the paisa |
| GST return: totals, credit set-off, GSTR-1 beside 3B | sums and differences of the server's rounded figures; nothing is rounded again. "Matched" is under Rs 1 apart |
| Day Book | sums of saved figures, nothing is rounded again |
| Overdue part of a balance | the balance x the bills over 30 days / all unpaid bills, once, to the paisa |
| Quotation, proforma, challan | to the rupee, then charges and bill discount; CGST and SGST each rounded on their own |

A sum of saved figures (balance, day book, P&L) adds figures that are already rounded. Do not work them out again from the lines unless the server function does.

## Pack prices
A quotation, proforma, challan or Invoice only keeps the price of one piece: 926.50 for 3 as 308.8333333333333. `packPriceOf` (`src/lib/rustcore/estimateShadow.js`) finds the fraction with the smallest `price_per` those digits can have come from, and the core works on that. It covers packs of 2 to 1,000 pieces, part packs to the gram (0.15 kg), a price with GST taken out (divided by 1.18), and both together: `price_per` up to 140,000. A pack may cost over Rs 10 crore; one piece must be under it. In `packPrice.test.js`, 20,000 documents of each kind, the core's total and GST are right on every one it compares, and the web's total too, but for 8 in the run of packs over Rs 10 crore: on totals of some hundred crore that end in exactly 50 paise it can fall a rupee short.

A number has 15 to 17 digits, so for very dear goods two packs can fit the same digits:

- **Always found:** the price of one piece x `price_per` is under Rs 5.3 crore. `price_per` is after cancelling: 118 for 18% is 59.
- **Above that, and `price_per` over 1,000** (GST taken out and then a pack, or a pack of 1.001 kg and more to the gram): another fraction may fit. The document is not compared (skip reason `pack-price`); nothing is guessed. A price of one piece under Rs 380 is never in this group. GST taken out plus a pack to the odd gram can be skipped from a few hundred rupees a kilo: in the Tester's run the lowest was Rs 532 a kilo, with about 41% skipped at Rs 1 to 5,000 a packet and none at Rs 1 to 500. None was wrong.
- **`price_per` up to 1,000** is taken when no other pack of up to 1,000 fits. Under Rs 53,000 for one piece nothing else can fit. Above it, a price that really had GST taken out and then a pack can be read as a simpler one that gives the same digits. In a made-up run this began above Rs 1 lakh for one piece. The two are within 1 part in 10^15, so a total could differ only when it sits on exactly 50 paise.
- **Digits that stop by chance:** a divided price whose text has 12 digits or fewer is taken as typed (2 of 1,080,000 made-up prices).

Open, for the owner: **a price saved in Add item is first cut to 4 decimals** (308.8333), so no pack can be found. Web and core agree with each other, and both miss what the shop means by a rupee on 374 of the Tester's 20,000 documents (24 Dec 2026). That is today's web behaviour. Proposal, not built: keep the pack's price and size on the product.

Bills are not part of this. Their digits stay, because the server multiplies quantity by price for the bill's GST, for refunds and for till bills; the total of a web or phone bill it stores as it is sent.

## Inputs
The core reads no database, network, clock or settings. The caller settles first, and passes plain values:
- plain dates: the PC's copy stores a bill's, expense's or purchase's day as `YYYY-MM-DD`, never with a time or zone. The server's P&L and Dashboard read a date with a zone as different days (every saved date was plain on 24 Dec 2026);
- which shop, which rows (deleted and voided ones handled as the server function does), which dates; the day already in the shop's time zone (`clock::Clock` for "now");
- the tax mode as an exact code, and whether a bill carries the `gst_after_discount` mark;
- PF, ESI and professional tax rates, limits and slabs: from `src/lib/statutory.js`, never copied into the core;
- numbers already in the units above. A value that does not fit exactly is refused or skipped with a reason, never rounded on the way in.

**Quantities.** The server keeps a quantity exactly as sent, on a bill and on a return: any number of decimals through the web's functions, up to 6 through the till's (`_till_num`; more is `TILL_BILL_INVALID`). It rounds only the money worked out from it. (Seen on DEV, 24 Dec 2026: 0.3335 sold and 0.1235 returned are stored as such.) So:
- a return carries up to 6 decimals exactly;
- a bill or an estimate takes up to 3, which is all the till can type. One with more is refused, not rounded: `parse_qty` gives `None`, the browser skips it with the reason `quantity`;
- a shop copy that keeps millionths passes them as they are. Going down to thousandths is allowed only when nothing is lost (`micro % 1000 == 0`).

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
`src/lib/rustcore/pkg` is built in CI and checked in. It is built for size, by settings on that one CI step; the release profile in `Cargo.toml` belongs to the till too. After changing a rule the browser uses: push, run `gh workflow run rust-core-wasm.yml --ref <branch>`, copy the files in, update `BUILD_INFO.txt`, `README.md` and `SOURCE.json` (steps in `pkg/README.md`). `wasmPackage.test.js` fails if:
- the rule files listed in `SOURCE.json` no longer match their hashes (add a new rule file to that list);
- the file passes its size budget (310,000 bytes, 120,000 gzipped). Over it, split the file; do not raise the number. Code the browser does not call costs nothing: export only what the web uses;
- anything but `shadow.js` loads it.

## Frozen
- **Profit and COGS.** Batch cost first in, first out, with the cost price as fallback; the saved `sales.totalCogs` is the truth. The core reads that figure. It never works out or corrects a cost, and a difference is reported, not fixed here.
- **Offline sales on the web**: the sale queue and sync code.
- Money is written by the server. Figures from the core are for showing and checking.

Changes to `bill.rs`, `wide.rs` and `money.rs` go in small PRs both sides know about: the till and the web share them.
