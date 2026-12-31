# supabase/reference: a read-only copy of production's rules

> **These files are a READ-ONLY REFERENCE COPY of production definitions.
> They are NOT migrations. They must NEVER be applied to any database**: not
> to production, not to dev, not via `apply_migration`, `psql` or any other
> route. Migrations live in `supabase/migrations/` only.

Why this folder exists: since about September 2026 the money and stock
functions have been changed in place by patch migrations that rewrite the live
body around an anchor. The repo therefore no longer contained the full text of
`process_sale` and friends, and the desktop app needs to compute the same
figures offline from an exact copy (tauri-spike, phase 3 step 1).

| Path | What |
|---|---|
| `prod-functions/*.sql` | One file per function: the exact output of `pg_get_functiondef(oid)` on production, byte for byte. |
| `prod-functions/MANIFEST.json` | Name, argument list, md5 of the file (equal to `md5(pg_get_functiondef(oid))` on production), capture date, and why each non-requested function was added. |
| `prod-tables.json` | Column lists (name, type, default, nullability), triggers and constraints of the tables those functions read or write. Definitions only, no rows. Each part carries an md5 computed on production at capture time. |
| `RULES-sale.md` | What the sale path does, in order, with line numbers into the captured files. |

Captured 2026-12-05 by catalog reads only (`pg_get_functiondef`,
`pg_get_triggerdef`, `pg_get_constraintdef`, `information_schema.columns`).
No shop rows were read.

**To check the copy is still current**, compare each file's md5 with
`select md5(pg_get_functiondef('public.<name>(<args>)'::regprocedure))` on
production. A mismatch means production changed: re-capture, re-read
`RULES-sale.md`, and re-run the fixtures in `tests/fixtures/rules/` before any
local calculation is trusted again.

**Derived entries.** When a migration from this repo has been applied to
production and its result confirmed there by md5, the affected files are
re-derived locally (`pg_get_functiondef` on the throwaway copy after applying
that migration) instead of re-read, and MANIFEST says so in `source`, with
`previous_md5` and production's `prosrc_md5`. As of December 2026:
`settle_sale_payment` (20270104), `adjust_inventory_atomic` (20270105),
`edit_sale` (20270107). Re-capture them from production when next possible.

On 2026-12-25 the bodies of the later migrations came in for nine functions of the
sale and customer-payment path, `post_supplier_payment_to_ledger` and, new,
`sale_order_discount_shares` (`derived_at` in MANIFEST). `prosrc_checked: true` means that
`prosrc_md5` is the md5 of the body on production. The local tests load a file
with `ref` (`supabase/tests/reference.sh`), which stops when such a body is another
one; `src/lib/referenceBodies.test.js` compares the files with MANIFEST. When a
migration that changes one of these functions goes live, change the file and its
MANIFEST entry with it.

**After every apply night** the Director runs `npm run reference:stale` on main. It prints each
marked body that a migration changes which is not in the body's `covers` list, whatever the
file's number, and exits with 1. Then the new body goes in, with its md5s and the file in `covers`, or `prosrc_checked` is set to false. It is not
part of the test suite: a migration PR is merged right after its apply, before the copy is renewed.

It does not see, so look by hand:
- files in `supabase/manual`, and an old migration edited in place once its name is in `covers`;
- a function named only in a pattern or built from pieces, such as `format('... FUNCTION public.%I', name)`;
- a quoted schema (`"public".name`);
- another function renamed INTO the name (only a rename away from it is seen);
- the second and later functions of one `DROP FUNCTION a(...), b(...)`;
- `ALTER FUNCTION ... SET` (20270205 did that), `SET SCHEMA` and `SECURITY DEFINER | INVOKER`. `SET` and
  `SECURITY` leave the body as it was, so the mark still holds, but the saved copy's header and the
  md5 of the whole file are then out of date. `SET SCHEMA` takes the function away from `public`.

**The database night (20270223 to 20270306)** changed twenty of these bodies. They come from
`scripts/rules-db/replay.sh`, which applies the night's files in the order of the night; each md5 is
the one of the rehearsal. The local tests of that night's own steps (`first_stock_at_once_local.sh`,
`stock_rows_in_one_order_2_local.sh`, `same_document_waits_local.sh`, `sums_after_the_wait_local.sh`,
`production_order_costs_local.sh`) and `set_inventory_count_local.sh` start from the bodies before it: run them on a
commit before this copy was renewed.

`scripts/rules-db` still builds the server of 2026-12-06 its fixtures were recorded
on: the older bodies it needs are in `scripts/rules-db/as_captured`. Line numbers
in the `RULES-*.md` files are those of the older bodies too.

**All 87 bodies were compared with production on 25 Dec 2026** (a catalog read by the Director: md5 of
each body and of the whole definition, and the settings; no rows), and all 87 are the same. The whole
definition is the same too, but for five files on that day:
- `settle_supplier_payment`: this copy is redacted, so its md5s are its own. `prosrc_checked` stays
  `false` and `ref` does not check it; `prosrc_md5_unredacted` is production's.
- `_fifo_replay_client_payments`, `_recalc_outstanding_for_client`, `_trg_payments_recalc_outstanding`
  and `sync_product_stock_sum` lacked the line `SET search_path TO 'public'` that 20270205 gave them.
  They have it now.

`scripts/rules-db/run.sh` builds today's functions another way as a check: the
bodies of 5 Dec 2026 and every migration after them must give exactly the text
of the files here, or it stops.
