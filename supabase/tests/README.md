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
| `ai_chat_test.sql` | AI chat read functions: STABLE, no tenant argument, no DML, anon refused; one shop cannot read another; a global admin gets their own tenant only; staff refused; voided and soft-deleted rows excluded; cache, quota and the on/off switch; both tables outside shop backups. Over MCP, swap the closing SELECT and ROLLBACK for a RAISE so the pass list shows and nothing can commit |
| `daybook_write_permission_test.sql` | Day Book writes need `daybook.edit`: a view-only or INVENTORY login cannot write `day_book`, `bank_transactions` or a `DAY_CLOSE_VARIANCE` ledger row; other ledger rows stay writable; OWNER and CUSTOM-with-edit allowed. Over MCP, swap BEGIN/ROLLBACK for a closing RAISE |
| `gl_posting_test.sql` | GL posts each event once on its own date: a payment never rewrites the sale journal; sales debit Receivables; ledger receipts, supplier payments and UPI purchases post to Cash; a real receipt replaces an inferred one |
| `purchase_tax_test.sql` | Purchase lines save their GST (20261201): an old call writes NULL tax and the same batch cost; the split is saved with ITC decided by the server (REGULAR shop + valid supplier GSTIN); IGST inter-state; bad or incomplete tax refused with nothing written; an edit that sends no tax keeps the saved tax; one signature, anon refused. Over MCP, run the DO block with a closing RAISE |
| `purchase_bill_edit_tax_test.sql` | Bill edit keeps its tax (20261202): edit_purchase_bill re-saves each line's tax and it still adds up; an old client sending no tax leaves it untouched; bad tax refused with the bill unchanged; batch cost unchanged; one signature each, anon refused, verdict helper internal. Over MCP, run the DO block with a closing RAISE |
| `backup_status_test.sql` | Backup records (20261203): the record table is outside shop backups and has no triggers; `backup_status` STABLE, one signature, anon refused; no backup or old-format only -> `needs_fresh_backup`; format 1 refused; a chosen file judged by restore's own rule; an owner cannot record a Drive backup; a fresh backup clears it; another shop's id and a stranger refused; the Drive job (service role) records. Ends in a RAISE either way, so nothing persists |
| `shop_address_parts_test.sql` | Shop address parts (20261206): `shop_address_line` matches the web's joinAddress; the owner's `set_shop_address` stores tidy parts, the state, and derives `address`; an older app changing only `address` keeps that line and clears the parts; re-saving the line it read keeps them; new parts beat a stale line; a short PIN, missing city or empty street refused in words; staff refused ("Only the shop owner can change business details."); an insert with parts derives the line; a backup file without part keys restores as an older shop, one with parts restores them; one signature, invoker, anon refused, trigger guarded. One DO block ending in a RAISE (PASS list or FAIL), so nothing persists |
| `shop_preferences_permission_test.sql` | Shop preferences (`text_style`, `sync_mode`, `send_bills_mode`) follow the Settings permission on every plan: owner and a Custom login with `settings.edit` set each through `set_shop_setting`; STAFF, view-only and another shop are refused; bad key/value codes; direct writes of the three keys refused for every client login; the other-key write matrix is identical with the guard off and on; an older backup and a backup with the rows restore exactly; grants (no anon/PUBLIC). Ends in a RAISE (PASS/FAIL), so nothing commits |
| `credit_part_payment_test.sql` | Money on a credit bill is a client payment (20270101): a part paid at the counter and a Record payment become client_payments rows that survive the next payment; the 53.10 / 8000 tendered case credits 8000; an advance is applied to the next credit sale at once; a resent sale records nothing twice; void / delete / edit re-allocate; cash-sale paths and the credit limit unchanged; one cash-book row and one Dr 1000 / Cr 1100 journal per payment, none from the re-allocation; restore guard; the replay does not re-enter itself. Builds its own throwaway shop; one DO block ending in a RAISE (ALL OK or FAIL), so nothing persists |
| `collections_receipts_test.sql` | Every collection is one editable receipt (20270132): a collection is ONE client_payments row spread over cash and credit bills (allocated_to, sales.receipt_paid); overpay -> advance applied to a later cash bill; edit amount down/up, edit date + method, delete; bill voided / deleted / returned after the payment; same op id twice; the old 5-param call; receipts from before 20270132 still pay credit bills only; one-bill Record payment pins to its bill, walk-in keeps the old path; Day Book figures; edit_sale on a bill with receipt money; restore guard; shop-wide cash book = GL cash = money received, audit_sale_ledger clean, stored balance = _client_balance. Over MCP the helpers live in a temporary schema `zz_crtest` (drop it after) or run the file as is; one DO block ending in a RAISE |
| `return_credit_balance_test.sql` | A return credited to a client stays in its balance (20270102): balance = bills owed - unallocated payments - live return credit, stored and `_client_balance` agree after a return on an unpaid / part-paid / fully paid bill, then a sale, a payment, a reversal, a reversal after a later sale, two partial returns, a cash sale with a client, a walk-in return (Cr 1000), a void of the returned bill, a client with an advance; restore guard; the drift audit flags only real drift. One DO block ending in a RAISE, nothing persists |
| `return_stock_cogs_fingerprint.sql` | Prints a fingerprint of every stock / batch / COGS / GL row a fixed return scenario writes (return, reversal, second return). Run before and after 20270102: equal (e24e22471edd51ebc490ac7c2fc862ea on dev, 30 Nov 2026). Ends in a RAISE |
| `return_credit_damage_query.sql` | READ-ONLY: per shop, how many clients' stored balance differs from the 20270102 definition and by how much; safe to run on production before applying |
| `users_permission_test.sql` | Logins follow the Users permission: owner and a Custom login with `users.edit` may insert/update/delete logins; STAFF, view-only and no-Users logins are refused; a non-owner never touches or creates an owner; another tenant is unreachable; an inactive manager loses it; `can_manage_users()` is STABLE. Over MCP, swap the closing NOTICE for a RAISE |
| `gstr3b_outward_test.sql` | GSTR-3B outward from what bills charged (20270147): zero-GST bill in 3.1(c), 18% and mixed 5%/12% bills, an odd-paisa CGST/SGST split, inter-state unregistered (3.2) vs registered, voided / deleted / other-month bills left out, a return netted, no saved rate / no lines / GST above the bill returned as unknown, saved bill tax and a formal invoice's saved IGST read as saved, a credit bill's INV-<sale> row ignored, cess counted; INCLUSIVE and NONE shops; another shop and a bad period refused; one signature, signed-in only. Runs on a throwaway local Postgres 17 with `gstr3b_outward_local.sh`; one DO block ending in a RAISE |
| `invoice_follows_bill_test.sql` | A bill's invoices follow the bill (20270178): a direct sales update (the phone's UPI follow-up) moves the invoice; settle_sale_payment moves the automatic and a linked GST invoice; a collection, edit_sale and a return keep the pair equal; void_sale -> automatic invoice CANCELLED and kept, unvoid_sale -> DRAFT and following again; restore guard; delete_sale unchanged. Throwaway shop; one DO block ending in a RAISE (ALL OK or FAIL). Fails at check a before 20270178 |
| `gstr3b_setoff_test.sql` | GSTR-3B net tax to pay (20270169): `gst_setoff` cases (spare IGST to the CGST and SGST gaps, CGST never pays SGST and back, CGST/SGST credit pays IGST, all zero, credit above everything, cess only against cess, a reversal above the credit owed, returns above sales owe nothing); 500 seeded random cases add up per head and keep Rule 88A; `get_gstr3b_setoff` for a DEV shop equals the rule on its own outward + inward for each 2026 month and the year, and writes nothing; another shop, a bad period and anon refused; `gst_setoff` internal; one signature each. Over MCP on DEV; one DO block ending in a RAISE |

## Conventions

- Tests must be idempotent and side-effect-free (use `ROLLBACK`).
- Tests must NOT depend on fixture data the app creates — use
  `SET LOCAL request.jwt.claims` with a known-existing user id.
- On assertion failure, `RAISE EXCEPTION` with the expected vs. actual
  values so a failed run is self-documenting.
