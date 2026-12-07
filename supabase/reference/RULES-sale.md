# The sale path as production runs it (captured 2026-12-05)

Line numbers refer to `prod-functions/process_sale.sql` (md5
`2f272c8e20b22a4e0797f979a0b726cb`) unless a file is named.

## process_sale, in order

1. **Tenant check** (28-30). `p_tenant_id <> current_tenant_id()` and not a
   global admin raises `Access denied`.
2. **Replay guard 1** (32-37). If a `sales` row with `id = p_id` exists (in
   `p_tenant_id`, or in any tenant when `p_tenant_id` is NULL), it returns
   with no error and no changes.
3. **Tenant resolution** (40-49). The tenant comes from `users.tenant_id` for
   `p_user_id`. `p_tenant_id` only wins for a GLOBAL_ADMIN. If there is no
   user row, it raises.
4. **Replay guard 2** (51), on the resolved tenant. Same effect as step 2.
5. **Totals** (53-68).
   - `v_total_rounded = ROUND(p_total_amount, 2)`.
   - If `p_paid_amount` is given: `v_paid = GREATEST(0, ROUND(p_paid_amount, 2))`.
     If it is at least the total, the status is PAID and paid is capped at the
     total; if it is above 0, PARTIAL; otherwise UNPAID.
   - If it is not given: the status is `UPPER(p_payment_status)` (default PAID),
     and paid is the total when PAID, else 0.
   - `v_outstanding = GREATEST(0, total - paid)`.
   - **The discount does not enter any of this.** `p_total_amount` is taken as
     already net of discount.
6. **Credit limit** (74-86). Only checked when `p_shop_id` is set and
   `v_outstanding > 0`. A limit of 0 means no limit. It raises
   `CREDIT_LIMIT_EXCEEDED` (`check_violation`) when
   `clients.outstanding_balance + v_outstanding > credit_limit`. It reads the
   stored `outstanding_balance`, not a fresh sum.
7. **Location** (88-99). `p_location_id`, else the oldest WAREHOUSE location,
   else it creates one named "Main Warehouse".
8. **Sale type and fulfilment** (101-106). A VEHICLE location gives VAN_SALE.
   `p_delivery_method = 'DELIVERY'` gives PENDING_DISPATCH; anything else gives
   FULFILLED.
9. **Block negative stock** (108-129). Only when FULFILLED and
   `business_profile.block_negative_stock` is true.
   - The first non-SERVICE line, by **name order**, whose
     `inventory_balances.quantity` at the selling location (missing row = 0) is
     below the line quantity raises
     `NEGATIVE_STOCK_BLOCKED: <name> has <have, 2dp> in stock and this bill needs <want, 2dp>`
     (`check_violation`).
   - The test is per line: two lines of the same product are not summed.
   - It joins `products` on id, so a line whose product does not exist is not
     checked.
10. **Sale lines** (131-132). `write_sale_lines` replaces `sale_items`.
    **It catches every error and only raises a WARNING**
    (`write_sale_lines.sql`, last lines), so a sale can be saved without line
    rows.
11. **Sale row** (134-151). Inserted with the rounded total, status, paid
    amount, `discount = ROUND(p_discount, 2)` and `source_app`.
    - `sold_at` is kept only if it is within 10 minutes in the future and 60
      days in the past (148-149); otherwise NULL.
    - `totalCogs` is not set here (NULL until step 12).
12. **Stock and cost, only when FULFILLED** (153-197). For each item, in blob
    order:
    - A balance row is created at quantity 0 if missing (155-157).
    - **Clamp:** `quantity = GREATEST(0, quantity - item.quantity)` (158-160).
      `inventory_balances.quantity` is **double precision**.
      `products.stock` follows through the `trg_sync_product_stock` trigger
      (the sum over all locations).
    - A `movement_log` OUT row is written (162-167).
    - **FIFO is written inline here; `consume_fifo` is not called** (169-182).
      Batches are filtered to `deleted_at IS NULL AND qty_remaining > 0` and
      ordered by **`expiry_date ASC NULLS LAST, received_date ASC NULLS LAST, created_at ASC`**.
      That is first-expiry-first-out, then first-in-first-out.
      - There is no `id` tie-break and no `FOR UPDATE`.
      - Batches are not filtered by location: a batch sold at a van comes off
        the shared batch pool.
      - For each batch: `take = LEAST(remaining, qty_remaining)`;
        `COGS += take × COALESCE(unit_cost, 0)`; a `sale_batch_consumption` row
        is inserted; `qty_remaining` goes down.
    - **The one fallback** (184-192): if quantity is left after the batches,
      `COGS += remaining × products."costPrice"` (0 when NULL). This applies
      both to "no batches at all" and to "more sold than the batches hold".
      There is **no latest-batch-cost fallback** in this path.
    - `totalCogs = v_total_cogs` (195-196). **It is not rounded**: it is
      numeric at whatever scale the products produce.
    - **costPrice is NOT refreshed by a sale.** `process_sale` never calls
      `recompute_product_cost`, so `products."costPrice"` keeps the weighted
      average from before the sale until the next purchase or adjustment.
13. **Invoice** (199-220). Only when `p_shop_id` is set and
    `v_outstanding > 0`. Row `INV-<p_id>`, with
    `invoice_number = 'INV-' || lpad(count(invoices of tenant)+1, 4, '0')`.
    That is a count, not a sequence: two concurrent bills, or a deleted
    invoice, give duplicate numbers.
14. **Paid part of a credit bill** (222-245). Only when
    `p_payment_method = 'CREDIT'` and the client exists.
    - If `v_paid > 0`, it inserts `client_payments` `CP-<p_id>` as CASH
      (ON CONFLICT DO NOTHING).
    - If nothing was paid, or the insert was a no-op, it runs
      `_fifo_replay_client_payments`. That re-spreads every payment of the
      client over its live credit bills, oldest first, rewriting
      `sales.paidAmount` / `paymentStatus` and then `clients.outstanding_balance`.
    - The method check is case-sensitive: `'credit'` in lower case skips this
      block.

**Triggers fired by the INSERT/UPDATEs above** (`prod-tables.json`):
- on `sales`: `post_sale_to_ledger` (an account_transactions IN row for the
  paid amount, creating a default account if the tenant has none),
  `gl_post_sales`, `_trg_sales_recalc_outstanding` and
  `tg_sales_snapshot_customer_info`;
- on `inventory_balances`: `skip_stock_rows_for_services` (drops the row for
  a SERVICE product) and `sync_product_stock_sum`;
- on `movement_log`: `skip_stock_rows_for_services`.

## The other three functions you asked about

- **consume_fifo** (`consume_fifo.sql`):
  - plain FIFO by `received_date, created_at, id` (26) with `FOR UPDATE`
    (27), and no `deleted_at` filter;
  - no batches ever → `costPrice × qty` (18-21); more sold than the batches
    hold → the **latest batch's** `unit_cost` (39-42);
  - then `recompute_product_cost` (47).
  - **No database function calls it** (catalog search of every function
    body, 2026-12-05), and no client code calls it (repo grep). It is dead
    code.
- **restore_fifo** (`restore_fifo.sql`): adds `qty_taken` back to each
  consumed batch, deletes the consumption rows, then recomputes costPrice per
  product (9-21). **Not called by anything either.** `void_sale` and
  `edit_sale` restore batches inline and do **not** recompute costPrice.
- **recompute_product_cost** (`recompute_product_cost.sql`):
  - `SUM(qty_remaining × unit_cost) / SUM(qty_remaining)` over batches with
    `qty_remaining > 0` (9-14), with **no `deleted_at` filter**;
  - it writes `ROUND(…, 4)` only when the product has open batches (15-17),
    so the last costPrice stays when stock runs out.
  - Callers: `adjust_inventory_atomic`, `consume_fifo`, `process_purchase`,
    `recost_purchase_batches`, `restore_fifo`, `resync_purchase_batch`,
    `write_off_batch`.

## Where this differs from my scoping report (which was inferred from migrations)

| Scoping report said | Production does |
|---|---|
| `process_sale` takes COGS from `consume_fifo` | It has its own inline FIFO; `consume_fifo` is never called. |
| FIFO order `received_date, created_at, id` | Sale order is `expiry_date NULLS LAST, received_date NULLS LAST, created_at`, with no id tie-break and no row lock. |
| Oversell is costed at the latest batch's cost | Oversell is costed at `products."costPrice"`. |
| costPrice is refreshed when stock is consumed (memory note: "consume_fifo now refreshes it too") | True only of the dead `consume_fifo`. A real sale leaves costPrice unchanged. |
| Replay: "returns if the row exists" | Correct, and the check is done twice (lines 33-37 and 51). |
| `process_sale` clamps stock at 0 (inferred) | Confirmed (159). |

## Other things in the live rules worth knowing before copying them

1. **`edit_sale` costs differently from `process_sale`:**
   - its FIFO order has no `expiry_date`;
   - it has **no costPrice fallback**, so units not covered by batches are
     costed at 0 and `totalCogs` drops on every edit of an under-batched bill.
2. **`void_sale` and `unvoid_sale` use the oldest WAREHOUSE for stock**, not
   the sale's `location_id`:
   - a van sale's void puts stock into the warehouse;
   - they have **no tenant check** (`void_sale.sql`, `unvoid_sale.sql`);
   - they read `sale_items`, so a sale whose lines failed to write (step 10)
     voids with no stock returned.
3. **`settle_sale_payment` has no replay guard.** On a credit bill it inserts
   a `client_payments` row with a random id, so an outbox resend records the
   payment twice (capped only by what the bill still owes).
4. **`inventory_balances.quantity` is `double precision`** while batches and
   lines are `numeric`. Decimal stock (kg, litres) carries binary rounding in
   the balance and in `products.stock`.
5. **Two unique keys on `inventory_balances`**:
   - `(location_id, product_id, tenant_id)`, used by process_sale, edit_sale
     and unvoid_sale;
   - `(product_id, location_id)`, used by adjust_inventory_atomic and
     process_sales_return.

## Confirmed by running the SQL (local Postgres 17, step 1b)

- `products.stock` is `SUM(inventory_balances.quantity)` cast from float8 to
  numeric, and Postgres 17 does that cast at 15 significant digits. After
  three sales of 0.1 from 1, the balance holds 0.7000000000000001 and stock
  reads 0.7 (fixture sale-13).
- `product_batches.unit_cost` is NOT NULL with CHECK >= 0, so the
  `COALESCE(unit_cost, 0)` at line 176 never sees a NULL. A batch costed at 0
  is consumed at 0; it does not fall through to costPrice (sale-12).
- Two batches equal on all three sort keys: in this run Postgres took the one
  loaded first. That is an observation, not a guarantee (sale-15).
- **A line whose `quantity` is missing** (read from the code, not run):
  - `GREATEST(0, quantity - NULL)` sets the balance to 0;
  - `LEAST(qty_remaining, NULL)` takes the whole batch and `v_remaining`
    stays NULL, so the loop drains **every** open batch of that product.

  The Rust copy reproduces this. No fixture covers it yet.
- **Block-negative-stock picks the first short line by `ORDER BY x.name`,
  which depends on the database collation.** The local copy runs with C
  collation; production's collation was not captured. This only changes
  which product the error names when several lines are short.
