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
