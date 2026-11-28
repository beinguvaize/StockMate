# Supabase integration tests

Plain SQL regression scripts. Each file asserts a migration's behavior
end-to-end against a real Postgres role (`authenticated`) using JWT
impersonation via `request.jwt.claims`.

## Running

Via the Supabase MCP `execute_sql` or any psql session connected to the
project database:

```bash
psql "$DATABASE_URL" -f supabase/tests/rls01_plan_gates_test.sql
```

Every script wraps its work in `BEGIN / ROLLBACK` so no rows persist.
On success the script emits `RAISE NOTICE 'OK: ...'` lines. On failure
it raises an exception naming the specific assertion that broke.

## Files

| File | What it verifies |
|---|---|
| `rls01_plan_gates_test.sql` | `has_module_access()` returns correct allow/deny for STARTER / PRO / ENTERPRISE across representative modules |
| `restore_test.sql` | Restore round trip: every shop table byte-identical after restore and after undo; every insert/delete trigger guarded; incomplete backups and non-owners refused |
| `restore_roundtrip_new_features_test.sql` | Restore round trip in a throwaway shop touching every 28 Nov - 2 Dec feature (delta-sync triggers and tombstones, purchase tax, Day Book, bulk add, client/supplier payments, van dispatch, production qty, staff advances + ADVANCE pay run): the file's updated_at is aged 7 days so any stamp during restore shows; every shop table equals the file (invoice_counters keeps the higher number by design); GL balance forced; restore writes no tombstone; the probe reports restored_at; per-row trigger cost under app.restoring; a pre-migration file is refused; missing tax keys restore blank; a missing NOT NULL key fails whole. Runs as is over MCP; always rolled back |
| `ai_chat_test.sql` | AI chat read functions: STABLE, no tenant argument, no DML, anon refused; one shop cannot read another; a global admin gets their own tenant only; staff refused; voided and soft-deleted rows excluded; cache, quota and the on/off switch; both tables outside shop backups. Over MCP, swap the closing SELECT and ROLLBACK for a RAISE so the pass list shows and nothing can commit |
| `daybook_write_permission_test.sql` | Day Book writes need `daybook.edit`: a view-only or INVENTORY login cannot write `day_book`, `bank_transactions` or a `DAY_CLOSE_VARIANCE` ledger row; other ledger rows stay writable; OWNER and CUSTOM-with-edit allowed. Over MCP, swap BEGIN/ROLLBACK for a closing RAISE |
| `gl_posting_test.sql` | GL posts each event once on its own date: a payment never rewrites the sale journal; sales debit Receivables; ledger receipts, supplier payments and UPI purchases post to Cash; a real receipt replaces an inferred one |
| `staff_advances_test.sql` | Staff advances end to end in a throwaway shop: give and replay; recovery capped at net, oldest first, skip, recover all; delete a run with `delete_payroll_run` and the old two-step way; a failure mid-run saves nothing; an old app is refused only when a recovery is due; a shop with no advances gets exactly what the old `process_payroll_run` wrote; collect, write off, replay; update and cancel; who may; anon refused; GL 1300 = sum of `staff_advance_balances`. Over MCP: drop BEGIN/ROLLBACK and run `SELECT set_config('staff_test.mcp','on',false);` first |
| `staff_advances_concurrency_test.sql` | DEV ONLY, commits then cleans up: two pay runs at once (one through a one-off pg_cron job) cannot recover the same money |
| `purchase_tax_test.sql` | Purchase lines save their GST (20261201): an old call writes NULL tax and the same batch cost; the split is saved with ITC decided by the server (REGULAR shop + valid supplier GSTIN); IGST inter-state; bad or incomplete tax refused with nothing written; an edit that sends no tax keeps the saved tax; one signature, anon refused. Over MCP, run the DO block with a closing RAISE |
| `purchase_bill_edit_tax_test.sql` | Bill edit keeps its tax (20261202): edit_purchase_bill re-saves each line's tax and it still adds up; an old client sending no tax leaves it untouched; bad tax refused with the bill unchanged; batch cost unchanged; one signature each, anon refused, verdict helper internal. Over MCP, run the DO block with a closing RAISE |
| `backup_status_test.sql` | Backup records (20261203): the record table is outside shop backups and has no triggers; `backup_status` STABLE, one signature, anon refused; no backup or old-format only -> `needs_fresh_backup`; format 1 refused; a chosen file judged by restore's own rule; an owner cannot record a Drive backup; a fresh backup clears it; another shop's id and a stranger refused; the Drive job (service role) records. Ends in a RAISE either way, so nothing persists |
| `users_permission_test.sql` | Logins follow the Users permission: owner and a Custom login with `users.edit` may insert/update/delete logins; STAFF, view-only and no-Users logins are refused; a non-owner never touches or creates an owner; another tenant is unreachable; an inactive manager loses it; `can_manage_users()` is STABLE. Over MCP, swap the closing NOTICE for a RAISE |

## Conventions

- Tests must be idempotent and side-effect-free (use `ROLLBACK`).
- Tests must NOT depend on fixture data the app creates — use
  `SET LOCAL request.jwt.claims` with a known-existing user id.
- On assertion failure, `RAISE EXCEPTION` with the expected vs. actual
  values so a failed run is self-documenting.
