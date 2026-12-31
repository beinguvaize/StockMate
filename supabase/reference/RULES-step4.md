# Purchases, supplier dues, returns, voids, edits, adjustments (step 4)

Copied in `src-tauri/src/rules/` (`purchase.rs`, `returns.rs`, `edits.rs`,
`stock.rs`). Each point marked *(fixture)* passes on the local Postgres 17
copy of production and on the Rust copy. Points marked *(read, not run)*
come from reading the SQL.

## Recorded behaviour, not fixed

1. **A part-paid cash purchase takes the full bill out of the cash book**
   *(fixture purchase-03-RECORDED…)*. The purchase stores paid 40 of 100 and
   the supplier's running balance rises 60, but `post_purchase_to_ledger`
   posts `total_amount` (100) OUT.
2. **There are two supplier-owed figures.** `suppliers.balance` is a running
   number kept by `process_purchase` and `settle_supplier_payment`.
   `get_supplier_owed`, which the Dashboard reads, recomputes from purchases,
   payments and returns. Nothing reconciles the two.
3. **A shop with no accounts posts nothing for purchases and supplier
   payments.** The purchase and supplier-payment ledger triggers return
   without writing, unlike the sale trigger, which creates an account.
4. **A return records one cost and reverses another** *(fixture return-01)*:
   - `write_sales_return_lines` records the line's `cost_price` from the
     sale's *first* consumption row (8);
   - the stock comes back newest batch first and `cost_reversed` is 35
     (3 @ 9 + 1 @ 8);
   - the GL return posting reads `quantity × cost_price` (32), not 35.

   The P&L and the GL both take off `cost_reversed` (through the lowered
   `totalCogs`) AND the line (fixtures return-05/06-RECORDED). Fixed by
   20270117 (pending): the line records the cost restored and `totalCogs` is
   no longer lowered (fixtures return-07..17).
5. **Reversing a return takes the units from every location holding the
   product** *(fixture return-03-RECORDED…)*: the UPDATE has no location
   filter. It also hard-deletes the return row.
6. **void_sale** *(fixtures void-01/02-RECORDED…)*:
   - stock goes back to the oldest WAREHOUSE, whatever the sale's location;
   - it reads `sale_items`, so a sale whose lines failed to write returns
     no stock;
   - a voided cash sale keeps its cash-book IN row;
   - `totalCogs` is left as it was;
   - void_sale and unvoid_sale have no tenant check *(read, not run)*.
7. **unvoid_sale** *(fixture void-03-RECORDED…)*:
   - it takes stock out again but does not take the batches again, and
     `totalCogs` is not recomputed;
   - it sets PAID with paid = total, which for a credit bill the payments
     replay then overwrites *(read, not run)*.
8. **edit_sale** *(fixtures edit-01/02-RECORDED…)*:
   - units its batches do not cover are costed at 0 (no costPrice
     fallback);
   - it draws batches by received date only, ignoring expiry;
   - raising the total of a paid bill posts a 'Collection on sale' for the
     difference;
   - an edit of a credit bill soft-deletes `INV-<sale>` (the soft-delete
     trigger) and the re-insert is then skipped by ON CONFLICT, so the
     invoice stays deleted *(read, not run)*.
9. **adjust_inventory_atomic** *(fixture adjust-05-FAULT…)*:
   - a resend is applied twice;
   - a brand-new balance row is written with the raw amount, which can be
     negative; only an existing row is clamped *(read, not run)*;
   - `vehicle_stock_movements` rows for a van location are not copied.
10. **tg_product_batches_log_movement depends on the transaction's shape.**
    It skips its own movement row when one for the product was written "in
    this transaction", by comparing `xmin` with the top-level transaction
    id. Inside a savepoint that test fails and the movement is logged
    twice. The local harness therefore runs calls without a savepoint when
    no error is expected, as a production RPC runs.
11. **Payment allocation orders have no id tie-break.** In
    `apply_supplier_advances` and `settle_supplier_payment`, bills are taken
    by `date, created_at`. Two bills with equal values are taken in
    undefined order.

## Capture notes

- **Redaction:** two comments in production's `settle_supplier_payment`
  name a supplier and an amount; they are redacted in this copy. MANIFEST
  keeps production's md5 (checked by restoring the text in memory) and the
  redacted file's md5.
- **`adjust_inventory_atomic`:** one comment carries a unit count from
  production with no shop named. It is kept, to keep the file
  byte-identical.
