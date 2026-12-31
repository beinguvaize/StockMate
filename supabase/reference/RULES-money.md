# Dues, collections and the cash book as production runs them (step 3)

Captured functions are in `prod-functions/`. Every point below marked
*(fixture)* is confirmed by a fixture that passes on a local Postgres 17
copy of production (ICU en-US collation, like production) and on the Rust
copy (`src-tauri/src/rules/money.rs`, `sale.rs`). Points marked
*(read, not run)* come from reading the SQL.

## What a sale does beyond stock and cost

- **`write_sale_lines`**:
  - writes one `sale_items` row per item that has a name and a quantity and
    rate that are plain non-negative numbers, with quantity > 0;
  - `line_no` counts every element, so skipped elements leave gaps;
  - `line_total` is a GENERATED column (quantity × rate) *(fixture
    money-01)*;
  - any error is caught and turned into a WARNING, so a sale can be saved
    with no lines. No input we know of reaches that branch; the Rust copy
    has no error path there either.
- **Invoice** *(fixtures sale-14, money-01/03)*:
  - only for a bill with a client and something left to pay;
  - it is written from process_sale's own variables (status, paid amount),
    not from the sale row as it then stands (see money-03 below);
  - its number is `'INV-' || lpad(count of the shop's invoices + 1, 4, '0')`.
    The count includes deleted invoices, so a number can repeat.
  - `lpad` truncates past 4 digits, so invoice 10000 is numbered INV-1000
    *(read, not run)*.
- **Cash book (`post_sale_to_ledger`)** *(money-04/05)*:
  - a paid non-credit sale posts IN to the account of its type: CASH, UPI,
    or BANK for anything else (CARD goes to BANK, recorded with mode CARD);
  - the account picked is the default one first, then the oldest; failing
    that, any non-LOAN account;
  - if the shop has no accounts at all, the trigger creates
    `'ACC-' || UPPER(substr(md5(tenant || type), 1, 10))` as the default
    account.
- **What the client owes (`_client_balance`)** *(money-01/02/03/06/16)*:
  - unpaid remainders of live bills (status UNPAID, PARTIAL, PENDING or
    CREDIT),
  - less (payments − what credit bills hold) when that is positive,
  - less live return credit,
  - rounded to 2. Voided and deleted bills, and returns of voided bills, do
    not count.
- **Credit bill paid in part at the counter** *(money-02)*:
  - the insert trigger first replays the client's payments, which sets the
    new bill to 0 / UNPAID;
  - then `CP-<sale id>` is written (method CASH whatever the till used);
  - its trigger replays again and puts 40 back on the bill.

## Collections

- **`settle_client_payment`** *(money-07 to 11)*:
  - it walks the client's unpaid bills by `date, created_at` with **no id
    tie-break**, and stops when the money runs out;
  - a cash/UPI/bank bill is paid directly, and the sale UPDATE posts a
    'Collection on sale' row to the account of the method used;
  - a credit bill only *consumes* money in the walk (nothing is written);
  - whatever was not put on cash bills becomes one `client_payments` row,
    and the replay spreads it over credit bills oldest first;
  - money left over stays in the pool as an advance (negative balance)
    *(money-09)*;
  - `processed_ops` makes a resend return `{duplicate: true}` and change
    nothing *(money-11)*.
- **`settle_sale_payment`** *(money-12, money-13)*:
  - **no replay guard** (production fault, fixture money-12-FAULT…): on a
    credit bill each call writes a new `CP-<sale>-<random>` row, so a resend
    is paid twice (capped at what the bill still owes);
  - on a non-credit bill it writes the paid amount directly and **does not
    check whether the bill is voided or deleted** *(read, not run)*.
- **`_fifo_replay_client_payments`** *(money-02/03/10/12)*:
  - every payment of the client is re-spread over its live credit bills by
    `date, created_at, id`;
  - each bill's paidAmount and status, and its invoice's, are rewritten to
    match.

## Reads for the Dashboard

- **`get_account_balances`** *(money-14/15)*:
  - balance = opening + IN − OUT per live account; the cash figure is the
    sum excluding LOAN accounts; accounts are listed by id;
  - with no accounts, the cash figure is today's day-book closing, taken
    from the row with the lowest location id.

## Surprises, recorded and not fixed

1. **The invoice can show a different paid amount from its sale for a
   moment.** In money-03 the insert-time replay put 20 from an advance on
   the new bill, but the invoice was then written as UNPAID/0 from
   process_sale's variables. Only the replay at line 243 corrected it.
2. **The two ledger triggers handle a shop with no accounts differently.**
   - `post_sale_to_ledger` creates an account at sale time;
   - `post_client_payment_to_ledger` **silently posts nothing** when no
     account exists;
   - a collection on a sale with no account **raises**, which blocks the
     payment.
3. **`post_client_payment_to_ledger` looks up the client's name with no
   tenant filter.**
4. **`'CREDIT'` is compared case-sensitively in some places and not in
   others** *(read, not run)*:
   - case-sensitive in process_sale's credit block, the replay and
     `_client_balance`;
   - not in `post_sale_to_ledger` (UPPER) or `settle_client_payment`'s
     walk.

   So a bill saved with `'credit'` posts no cash and is not part of the
   replay.
5. **The collection walk and the replay can choose different bills.**
   `settle_client_payment` lets credit bills "take" money in its walk, then
   the replay re-spreads the payment row over all credit bills oldest
   first. With several credit bills the two can disagree on which bill the
   money went to; the replay wins.
6. **Correction to my step-1 notes.** `sale_items.line_total` is GENERATED,
   so `sale_gst_amount` does see line totals. The step-1 local copy had
   missed the generated column; it is copied now.
7. **The local server is Postgres 17.12; production is 17.6.** No fixture
   depends on that difference as far as known.
