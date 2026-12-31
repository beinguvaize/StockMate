#!/usr/bin/env python3
"""Fixtures for 20270132_collections_are_receipts (PR 256): every collection is
one client_payments receipt; the replay spreads it over the client's bills.
Run against production-today + the migration (run.sh --migrated)."""
import hashlib, json, os, copy

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "receipts")
T = "11111111-1111-4111-8111-111111111111"
T2 = "88888888-8888-4888-8888-888888888888"
U = "22222222-2222-4222-8222-222222222222"
U2 = "99999999-9999-4999-8999-999999999999"
LOC = "33333333-3333-4333-8333-333333333333"
SRC = "supabase/migrations/20270132_collections_are_receipts.sql"


def gl(code, name, typ, nb):
    return {"id": f"55555555-0000-4000-8000-00000000{code}", "tenant_id": T, "code": code, "name": name,
            "type": typ, "category": typ, "normal_balance": nb}


BASE = {
    "users": [{"id": U, "tenant_id": T, "roles": ["OWNER"]},
              {"id": U2, "tenant_id": T2, "roles": ["OWNER"]}],
    "business_profile": [{"id": "BP-1", "tenant_id": T, "block_negative_stock": False, "tax_mode": "EXCLUSIVE"}],
    "inventory_locations": [{"id": LOC, "tenant_id": T, "name": "Main Warehouse", "type": "WAREHOUSE",
                             "created_at": "2026-01-01T00:00:00Z"}],
    "accounts": [{"id": "ACC-CASH", "tenant_id": T, "name": "Cash", "type": "CASH", "opening_balance": 0,
                  "is_default": True, "created_at": "2026-01-01T00:00:00Z"},
                 {"id": "ACC-BANK", "tenant_id": T, "name": "Bank", "type": "BANK", "opening_balance": 0,
                  "is_default": False, "created_at": "2026-01-03T00:00:00Z"}],
    "clients": [{"id": "C-1", "tenant_id": T, "name": "Client One", "credit_limit": 0, "outstanding_balance": 0}],
    "gl_accounts": [gl("1000", "Cash", "ASSET", "DEBIT"), gl("1100", "Receivables", "ASSET", "DEBIT"),
                    gl("1200", "Inventory", "ASSET", "DEBIT"), gl("2200", "GST payable", "LIABILITY", "CREDIT"),
                    gl("4000", "Sales", "INCOME", "CREDIT"), gl("5000", "Cost of goods sold", "EXPENSE", "DEBIT")],
}


def sale(sid, date, total, paid, method, status, **kw):
    r = {"id": sid, "tenant_id": T, "shopId": "C-1", "totalAmount": total, "paidAmount": paid,
         "paymentStatus": status, "paymentMethod": method, "date": date,
         "created_at": f"{date}T10:00:00Z", "items": []}
    r.update(kw)
    return r


# Three open bills: cash 100 (40 at the counter), credit 50, cash 80.
THREE = [sale("S-1", "2026-11-01", 100, 40, "CASH", "PARTIAL"),
         sale("S-2", "2026-11-02", 50, 0, "CREDIT", "UNPAID"),
         sale("S-3", "2026-11-03", 80, 0, "CASH", "UNPAID")]


def settle(pid, amount, method="CASH", **kw):
    a = {"p_id": pid, "p_tenant_id": T, "p_client_id": "C-1", "p_amount": amount,
         "p_date": "2026-12-05", "p_method": method}
    a.update(kw)
    return {"function": "settle_client_payment", "args": a}


def cp_id(sale_id, op):
    return f"CP-{sale_id}-" + hashlib.md5(f"{T}:{op}".encode()).hexdigest()[:10]


def fx(fid, desc, given_extra, when, then, derivation, role="authenticated"):
    g = copy.deepcopy(BASE)
    for k, v in given_extra.items():
        g[k] = g.get(k, []) + v
    d = {"id": fid, "rule": "collections_are_receipts", "rule_md5": None, "rule_source": SRC,
         "runs_on": "migrated", "description": desc, "verified_against_sql": True,
         "environment": {"current_tenant_id": T, "is_global_admin": False, "now": "2026-12-05T10:00:00+05:30"},
         "given": g, "when": when, "then": then, "derivation": derivation}
    if role:
        d["environment"]["role"] = role
    json.dump(d, open(os.path.join(OUT, fid + ".json"), "w"), indent=2)
    open(os.path.join(OUT, fid + ".json"), "a").write("\n")


SPREAD = [{"sale_id": "S-1", "amount": 60}, {"sale_id": "S-2", "amount": 50}, {"sale_id": "S-3", "amount": 80}]

fx("receipt-01-one-receipt-spread-oldest-first",
   "Collect 200 as a signed-in user: ONE receipt of 200, spread 60/50/80 over the three open bills oldest "
   "first, 10 left as an advance; the cash book gets one PAYMENT row of 200 and no 'Collection on sale'.",
   {"sales": THREE},
   settle("PAY-1", 200),
   {"error": None,
    "returns": [{"allocated": 190, "unallocated": 10, "cash_sale_portion": 0, "payment_row_amount": 200,
                 "payment_id": "PAY-1", "on_bills": SPREAD}],
    "rows": {
        "client_payments": {"count": 1, "rows": [{"match": {"id": "PAY-1"},
                            "expect": {"amount": 200, "allocated_to": SPREAD, "for_sale_id": None}}]},
        "sales": [
            {"match": {"id": "S-1"}, "expect": {"paidAmount": 100, "paymentStatus": "PAID", "receipt_paid": 60, "lastPaymentDate": "2026-12-05"}},
            {"match": {"id": "S-2"}, "expect": {"paidAmount": 50, "paymentStatus": "PAID", "receipt_paid": 50, "lastPaymentDate": None}},
            {"match": {"id": "S-3"}, "expect": {"paidAmount": 80, "paymentStatus": "PAID", "receipt_paid": 80, "lastPaymentDate": "2026-12-05"}}],
        "account_transactions": {"count": 1, "rows": [{"match": {"ref_type": "PAYMENT"},
                                 "expect": {"ref_id": "PAY-1", "amount": 200, "direction": "IN", "account_id": "ACC-CASH", "mode": "CASH"}}]},
        "clients": [{"match": {"id": "C-1"}, "expect": {"outstanding_balance": -10}}]}},
   "Replay: no old receipts. Non-credit S-1 PARTIAL -> base LEAST(100, 40-0)=40; S-3 UNPAID base 0; credit S-2 "
   "base 0. Receipt 200 oldest bill first: S-1 100-40=60, S-2 50, S-3 80, left 10. post_sale_to_ledger: own "
   "money paid-receipt_paid unchanged (delta 0) so no SALE row; post_client_payment_to_ledger posts 200. "
   "_client_balance: owed 0 - (pool 200 - credit alloc 50 - receipt alloc on non-credit 140) = -10.")

fx("receipt-02-resend-records-once",
   "The same collection sent twice (same p_id): the second call writes nothing and answers with the same receipt.",
   {"sales": THREE},
   [settle("PAY-1", 200), settle("PAY-1", 200)],
   {"error": None,
    "returns": [{"payment_row_amount": 200, "allocated": 190, "payment_id": "PAY-1"},
                {"duplicate": True, "allocated": 190, "unallocated": 10, "payment_row_amount": 200, "payment_id": "PAY-1", "on_bills": SPREAD}],
    "rows": {"client_payments": {"count": 1, "rows": [{"match": {"id": "PAY-1"}, "expect": {"amount": 200}}]},
             "account_transactions": {"count": 1, "rows": [{"match": {"ref_id": "PAY-1"}, "expect": {"amount": 200}}]},
             "processed_ops": {"count": 1, "rows": [{"match": {"op_id": "PAY-1"}, "expect": {"fn": "settle_client_payment"}}]},
             "clients": [{"match": {"id": "C-1"}, "expect": {"outstanding_balance": -10}}]}},
   "processed_ops ('settle_client_payment', p_id) claimed by the first call; the second finds it and returns the duplicate answer.")

fx("receipt-03-another-shops-user-refused",
   "A signed-in user of another shop collecting into this shop is refused; nothing is written.",
   {"sales": THREE},
   dict(settle("PAY-X", 200), as_user=U2),
   {"error": {"sqlstate": "P0001", "message": "Access denied"},
    "rows": {"client_payments": {"count": 0}, "account_transactions": {"count": 0},
             "sales": [{"match": {"id": "S-1"}, "expect": {"paidAmount": 40, "receipt_paid": 0}}]}},
   "current_tenant_id() is the caller's shop (T2) <> p_tenant_id and not a global admin -> 'Access denied'.")

OP1 = cp_id("S-1", "op-1")
fx("receipt-04-pay-one-bill-pinned-receipt-resend-once",
   "Record payment on one cash bill (settle_sale_payment with an op id), sent twice: one receipt pinned to the "
   "bill, id derived from the op id; the resend answers with the same receipt and records nothing.",
   {"sales": [sale("S-1", "2026-11-01", 100, 40, "CASH", "PARTIAL"), sale("S-0", "2026-10-01", 30, 0, "CASH", "UNPAID")]},
   [{"function": "settle_sale_payment", "args": {"p_sale_id": "S-1", "p_amount": 30, "p_tenant_id": T, "p_method": "UPI",
                                                  "p_date": "2026-12-05", "p_op_id": "op-1"}}] * 2,
   {"error": None,
    "returns": [{"sale_id": "S-1", "paid_amount": 70, "outstanding": 30, "status": "PARTIAL", "method": "UPI", "recorded": 30, "payment_id": OP1},
                {"sale_id": "S-1", "paid_amount": 70, "outstanding": 30, "status": "PARTIAL", "recorded": 30, "payment_id": OP1, "duplicate": True}],
    "rows": {"client_payments": {"count": 1, "rows": [{"match": {"id": OP1}, "expect": {
                 "amount": 30, "for_sale_id": "S-1", "payment_method": "UPI", "allocated_to": [{"sale_id": "S-1", "amount": 30}]}}]},
             "sales": [{"match": {"id": "S-1"}, "expect": {"paidAmount": 70, "paymentStatus": "PARTIAL", "receipt_paid": 30, "lastPaymentDate": "2026-12-05"}},
                       {"match": {"id": "S-0"}, "expect": {"paidAmount": 0, "receipt_paid": 0}}],
             "account_transactions": {"count": 1, "rows": [{"match": {"ref_id": OP1}, "expect": {
                 "ref_type": "PAYMENT", "amount": 30, "mode": "UPI", "account_id": "ACC-CASH"}}]},
             "processed_ops": {"count": 1}}},
   "v_pinned (live CASH bill of a real client): take LEAST(30, 100-40)=30, id 'CP-S-1-'||md5(T:op-1)[1:10], "
   "for_sale_id S-1 so the replay fills S-1 first even though S-0 is older. No UPI account -> any non-LOAN "
   "default (ACC-CASH), mode UPI. Second call: processed_ops claim exists -> duplicate, reads that receipt.")

fx("receipt-05-settled-cash-bill-takes-nothing",
   "Record payment on a cash bill already PAID at the counter: refused, nothing is recorded.",
   {"sales": [sale("S-1", "2026-11-01", 100, 100, "CASH", "PAID")]},
   {"function": "settle_sale_payment", "args": {"p_sale_id": "S-1", "p_amount": 30, "p_tenant_id": T, "p_op_id": "op-2"}},
   {"error": {"sqlstate": "22023", "message": "Bill S-1 is already paid in full, so this payment was not recorded."},
    "rows": {"client_payments": {"count": 0}, "account_transactions": {"count": 0},
             "sales": [{"match": {"id": "S-1"}, "expect": {"paidAmount": 100, "receipt_paid": 0}}]}},
   "20270259: a bill that owes nothing is refused (before it, the answer was recorded 0).")

fx("receipt-06-edit-receipt-respreads",
   "Collect 200, then edit the receipt to 120: it re-spreads 60/50/10; the cash book row is reposted at 120 "
   "and the old row leaves a deletion record.",
   {"sales": THREE},
   [settle("PAY-1", 200), {"function": "edit_client_payment", "args": {"p_tenant_id": T, "p_payment_id": "PAY-1", "p_amount": 120}}],
   {"error": None, "returns": [{"payment_row_amount": 200}, 120],
    "rows": {"client_payments": [{"match": {"id": "PAY-1"}, "expect": {"amount": 120, "allocated_to": [
                {"sale_id": "S-1", "amount": 60}, {"sale_id": "S-2", "amount": 50}, {"sale_id": "S-3", "amount": 10}]}}],
             "sales": [{"match": {"id": "S-1"}, "expect": {"paidAmount": 100, "receipt_paid": 60}},
                       {"match": {"id": "S-2"}, "expect": {"paidAmount": 50, "receipt_paid": 50}},
                       {"match": {"id": "S-3"}, "expect": {"paidAmount": 10, "paymentStatus": "PARTIAL", "receipt_paid": 10}}],
             "account_transactions": {"count": 1, "rows": [{"match": {"ref_id": "PAY-1"}, "expect": {"amount": 120}}]},
             "_sync_tombstones": {"count": 1, "rows": [{"match": {"tbl": "account_transactions"}, "expect": {"tenant_id": T}}]},
             "clients": [{"match": {"id": "C-1"}, "expect": {"outstanding_balance": 70}}]}},
   "edit_client_payment updates amount -> payments trigger replays: 120 over S-1 60, S-2 50, S-3 10. "
   "post_client_payment_to_ledger deletes the old PAYMENT row (tombstone, 20270122) and posts 120. Owed: S-3 70.")

fx("receipt-07-delete-receipt-gives-money-back",
   "Collect 200, then delete the receipt: every bill goes back to its own money, the cash book row goes "
   "(with a deletion record), the balance is what it was.",
   {"sales": THREE},
   [settle("PAY-1", 200), {"function": "delete_client_payment", "args": {"p_tenant_id": T, "p_payment_id": "PAY-1"}}],
   {"error": None, "returns": [{"payment_row_amount": 200}, 200],
    "rows": {"sales": [{"match": {"id": "S-1"}, "expect": {"paidAmount": 40, "paymentStatus": "PARTIAL", "receipt_paid": 0}},
                       {"match": {"id": "S-2"}, "expect": {"paidAmount": 0, "paymentStatus": "UNPAID", "receipt_paid": 0}},
                       {"match": {"id": "S-3"}, "expect": {"paidAmount": 0, "paymentStatus": "UNPAID", "receipt_paid": 0}}],
             "account_transactions": {"count": 0},
             "_sync_tombstones": {"count": 1},
             "clients": [{"match": {"id": "C-1"}, "expect": {"outstanding_balance": 190}}]}},
   "Soft delete -> replay with no new receipts: S-1 back to base 40 (target 40, PARTIAL), S-3 back to 0 UNPAID, "
   "credit S-2 0 UNPAID. Owed 60+50+80 = 190.")

fx("receipt-08-void-bill-receipt-respreads",
   "Collect 200, then void the first bill: its 60 of receipt money goes back to the receipt, which re-spreads "
   "(S-2 50, S-3 80, advance 70); the voided bill keeps its own 40.",
   {"sales": THREE},
   [settle("PAY-1", 200), {"function": "void_sale", "args": {"p_id": "S-1", "p_reason": "test"}}],
   {"error": None, "returns": [{"payment_row_amount": 200}, None],
    "rows": {"client_payments": [{"match": {"id": "PAY-1"}, "expect": {"amount": 200, "allocated_to": [
                {"sale_id": "S-2", "amount": 50}, {"sale_id": "S-3", "amount": 80}]}}],
             "sales": [{"match": {"id": "S-1"}, "expect": {"voided": True, "paidAmount": 40, "receipt_paid": 0}}],
             "account_transactions": {"count": 1, "rows": [{"match": {"ref_type": "PAYMENT"}, "expect": {"amount": 200}}]},
             "clients": [{"match": {"id": "C-1"}, "expect": {"outstanding_balance": -70}}]}},
   "void_sale sets voided_at -> sales trigger (receipt_paid 60 <> 0) replays: S-1 no longer live; step 4 gives "
   "back 100-60 = 40, receipt_paid 0. post_sale_to_ledger: own money 40 -> 40, no SALE row. Balance: owed 0 - (200-50-80) = -70.")

fx("receipt-09-old-receipt-keeps-old-meaning",
   "An old receipt (allocated_to NULL) still pays credit bills only; a new collection spreads over what is left.",
   {"sales": THREE, "client_payments": [{"id": "OLD-1", "tenant_id": T, "client_id": "C-1", "amount": 30,
                                          "date": "2026-11-10", "payment_method": "CASH", "created_at": "2026-11-10T10:00:00Z"}]},
   settle("PAY-1", 100),
   {"error": None, "returns": [{"allocated": 100, "unallocated": 0}],
    "rows": {"client_payments": [{"match": {"id": "OLD-1"}, "expect": {"allocated_to": None}},
                                 {"match": {"id": "PAY-1"}, "expect": {"allocated_to": [
                                     {"sale_id": "S-1", "amount": 60}, {"sale_id": "S-2", "amount": 20}, {"sale_id": "S-3", "amount": 20}]}}],
             "sales": [{"match": {"id": "S-2"}, "expect": {"paidAmount": 50, "paymentStatus": "PAID", "receipt_paid": 20}},
                       {"match": {"id": "S-3"}, "expect": {"paidAmount": 20, "paymentStatus": "PARTIAL", "receipt_paid": 20}}],
             "clients": [{"match": {"id": "C-1"}, "expect": {"outstanding_balance": 60}}]}},
   "Old pool 30 -> credit S-2 base 30. New 100: S-1 60, S-2 20, S-3 20. Owed S-3 60; pool 130 - credit 50 - non-credit receipts 80 = 0.")

fx("receipt-10-old-build-direct-insert-is-an-old-receipt",
   "An installed app that INSERTs client_payments directly (no allocated_to) makes an old receipt: it pays "
   "the credit bill only and the cash bills are not touched.",
   {"sales": THREE},
   {"function": "harness.insert_row", "args": {"p_table": "client_payments", "p_row": {
       "id": "DIR-1", "tenant_id": T, "client_id": "C-1", "amount": 50, "date": "2026-12-05", "payment_method": "CASH"}}},
   {"error": None, "returns": [None],
    "rows": {"client_payments": {"count": 1, "rows": [{"match": {"id": "DIR-1"}, "expect": {"allocated_to": None}}]},
             "sales": [{"match": {"id": "S-2"}, "expect": {"paidAmount": 50, "paymentStatus": "PAID", "receipt_paid": 0}},
                       {"match": {"id": "S-1"}, "expect": {"paidAmount": 40, "receipt_paid": 0}},
                       {"match": {"id": "S-3"}, "expect": {"paidAmount": 0, "receipt_paid": 0}}],
             "account_transactions": {"count": 1, "rows": [{"match": {"ref_id": "DIR-1"}, "expect": {"amount": 50}}]}}},
   "allocated_to NULL = old receipt -> step 1 only: credit S-2 gets 50. Non-credit bills untouched (v_new 0, rpaid 0).")

fx("receipt-11-new-bill-takes-the-advance",
   "A client with an advance on a new-style receipt: a new unpaid cash bill saved directly takes the advance.",
   {"client_payments": [{"id": "ADV-1", "tenant_id": T, "client_id": "C-1", "amount": 50, "date": "2026-11-20",
                         "payment_method": "CASH", "allocated_to": [], "created_at": "2026-11-20T10:00:00Z"}]},
   {"function": "harness.insert_row", "args": {"p_table": "sales", "p_row": sale("S-9", "2026-12-05", 80, 0, "CASH", "UNPAID")}},
   {"error": None, "returns": [None],
    "rows": {"sales": [{"match": {"id": "S-9"}, "expect": {"paidAmount": 50, "paymentStatus": "PARTIAL", "receipt_paid": 50}}],
             "client_payments": [{"match": {"id": "ADV-1"}, "expect": {"allocated_to": [{"sale_id": "S-9", "amount": 50}]}}],
             "account_transactions": {"count": 0},
             "clients": [{"match": {"id": "C-1"}, "expect": {"outstanding_balance": 30}}]}},
   "INSERT of a client bill while the client holds a new receipt -> v_spread -> replay puts 50 on S-9. "
   "post_sale_to_ledger: own money 0 on insert and 50-50 = 0 after the replay -> no SALE row.")

fx("receipt-12-cash-book-audit-has-no-gap",
   "After a collection, audit_sale_ledger finds no gap: the cash book holds each bill's own money, the receipt "
   "money is under the receipt.",
   {"sales": THREE, "account_transactions": [{"id": "AT-POS", "tenant_id": T, "account_id": "ACC-CASH", "date": "2026-11-01",
                                              "direction": "IN", "amount": 40, "mode": "CASH", "ref_type": "SALE", "ref_id": "S-1", "note": "POS sale"}]},
   [settle("PAY-1", 200), {"function": "audit_sale_ledger", "args": {"p_tenant_id": T}}],
   {"error": None, "returns": [{"payment_row_amount": 200}, None],
    "rows": {"account_transactions": [{"match": {"id": "AT-POS"}, "expect": {"amount": 40}}]}},
   "audit compares paidAmount - receipt_paid (S-1: 100-60 = 40, S-3: 80-80 = 0) with the SALE rows (40, 0): no row returned.",
   role=None)

fx("receipt-13-older-backup-restores",
   "A backup taken before this migration (no receipt_paid, allocated_to, for_sale_id, for_bills keys) restores, and the "
   "Undo of that restore puts today's receipt back exactly.",
   {"sales": THREE},
   [settle("PAY-1", 200),
    {"function": "harness.stage_backup", "args": {"p_tenant": T, "p_strip": {
        "sales": ["receipt_paid"], "client_payments": ["allocated_to", "for_sale_id", "for_bills"]}}},
    {"function": "harness.apply_restore", "args": {"p_tenant": T}},
    {"function": "harness.undo_restore", "args": {"p_tenant": T}}],
   {"error": None, "returns": [{"payment_row_amount": 200}, None, None, None],
    "rows": {"sales": [{"match": {"id": "S-1"}, "expect": {"paidAmount": 100, "receipt_paid": 60}}],
             "client_payments": [{"match": {"id": "PAY-1"}, "expect": {"allocated_to": SPREAD}}]}},
   "The restore inserts every column from jsonb_populate_recordset: a missing key is NULL, allowed because the "
   "columns are nullable. Undo restores the snapshot taken before the restore, with the new columns.")

fx("receipt-14-older-backup-reads-as-old-receipts",
   "Restoring a pre-migration backup: the bills and receipts come back as they were saved (receipt_paid NULL, "
   "allocated_to NULL) and nothing is re-derived.",
   {"sales": THREE},
   [settle("PAY-1", 200),
    {"function": "harness.stage_backup", "args": {"p_tenant": T, "p_strip": {
        "sales": ["receipt_paid"], "client_payments": ["allocated_to", "for_sale_id", "for_bills"]}}},
    {"function": "harness.apply_restore", "args": {"p_tenant": T}}],
   {"error": None, "returns": [{"payment_row_amount": 200}, None, None],
    "rows": {"sales": [{"match": {"id": "S-1"}, "expect": {"paidAmount": 100, "receipt_paid": None}}],
             "client_payments": [{"match": {"id": "PAY-1"}, "expect": {"allocated_to": None, "amount": 200}}]}},
   "Triggers stand aside under app.restoring: rows are put back exactly as in the file.")

# ── Collect payment with bills ticked (settle_client_payment p_bills) ──────
INV2 = {"id": "INV-S-2", "tenant_id": T, "sale_id": "S-2", "client_id": "C-1", "invoice_number": "INV-0001",
        "grand_total": 50, "paid_amount": 0, "payment_status": "UNPAID"}


def tick(pid, amount, bills, **kw):
    # The harness passes arguments as text: a text[] is written as a Postgres
    # array literal (PostgREST turns the app's JSON array into the same value).
    return settle(pid, amount, p_bills="{" + ",".join('"%s"' % b for b in bills) + "}", **kw)


fx("ticked-01-two-bills-in-the-order-given",
   "Collect 100 with two bills ticked (S-3 then S-2): S-3 takes 80, S-2 the other 20, the older S-1 is left "
   "alone; the credit bill's invoice carries the same paid amount.",
   {"sales": THREE, "invoices": [INV2]},
   tick("PAY-T1", 100, ["S-3", "S-2"]),
   {"error": None, "returns": [{"allocated": 100, "unallocated": 0, "payment_row_amount": 100,
                                "on_bills": [{"sale_id": "S-3", "amount": 80}, {"sale_id": "S-2", "amount": 20}]}],
    "rows": {"client_payments": {"count": 1, "rows": [{"match": {"id": "PAY-T1"}, "expect": {
                 "amount": 100, "for_bills": ["S-3", "S-2"], "for_sale_id": None,
                 "allocated_to": [{"sale_id": "S-3", "amount": 80}, {"sale_id": "S-2", "amount": 20}]}}]},
             "sales": [{"match": {"id": "S-1"}, "expect": {"paidAmount": 40, "receipt_paid": 0}},
                       {"match": {"id": "S-2"}, "expect": {"paidAmount": 20, "paymentStatus": "PARTIAL", "receipt_paid": 20}},
                       {"match": {"id": "S-3"}, "expect": {"paidAmount": 80, "paymentStatus": "PAID", "receipt_paid": 80}}],
             "invoices": [{"match": {"id": "INV-S-2"}, "expect": {"paid_amount": 20, "payment_status": "PARTIAL"}}],
             "account_transactions": {"count": 1, "rows": [{"match": {"ref_id": "PAY-T1"}, "expect": {"ref_type": "PAYMENT", "amount": 100}}]},
             "clients": [{"match": {"id": "C-1"}, "expect": {"outstanding_balance": 90}}]}},
   "for_bills [S-3, S-2] is filled first, in that order, each up to what it owes (80, then 20 of 50). Nothing is "
   "left for the oldest-first pass. Owed: S-1 60 + S-2 30 = 90.")

fx("ticked-02-overpay-rest-goes-oldest-first",
   "Collect 200 with only S-3 ticked: S-3 takes 80, the rest goes oldest bill first (S-1 60, S-2 50), 10 is an advance.",
   {"sales": THREE, "invoices": [INV2]},
   tick("PAY-T2", 200, ["SALE:S-3"]),
   {"error": None, "returns": [{"allocated": 190, "unallocated": 10,
                                "on_bills": [{"sale_id": "S-3", "amount": 80}, {"sale_id": "S-1", "amount": 60}, {"sale_id": "S-2", "amount": 50}]}],
    "rows": {"client_payments": [{"match": {"id": "PAY-T2"}, "expect": {"for_bills": ["S-3"]}}],
             "invoices": [{"match": {"id": "INV-S-2"}, "expect": {"paid_amount": 50, "payment_status": "PAID"}}],
             "clients": [{"match": {"id": "C-1"}, "expect": {"outstanding_balance": -10}}]}},
   "'SALE:S-3' is the phone's form of a bill with no invoice; it resolves to S-3. Remainder 120: S-1 60, S-2 50, advance 10.")

fx("ticked-03-resend-same-op-id-same-answer",
   "The ticked collection sent twice with the same p_id: one receipt, the second answer is the first receipt as it stands.",
   {"sales": THREE},
   [tick("PAY-T3", 100, ["S-3", "S-2"]), tick("PAY-T3", 100, ["S-3", "S-2"])],
   {"error": None, "returns": [{"allocated": 100, "payment_id": "PAY-T3"},
                               {"duplicate": True, "allocated": 100, "unallocated": 0, "payment_row_amount": 100, "payment_id": "PAY-T3",
                                "on_bills": [{"sale_id": "S-3", "amount": 80}, {"sale_id": "S-2", "amount": 20}]}],
    "rows": {"client_payments": {"count": 1}, "account_transactions": {"count": 1}, "processed_ops": {"count": 1},
             "sales": [{"match": {"id": "S-2"}, "expect": {"paidAmount": 20}}]}},
   "processed_ops claim on p_id; the resend reads the receipt's amount and allocated_to.")

fx("ticked-04-another-shops-bill-refused",
   "A bill id of another shop ticked: refused as not found, nothing written (not even the resend claim).",
   {"sales": THREE + [dict(sale("S-X", "2026-11-01", 70, 0, "CASH", "UNPAID"), tenant_id=T2, shopId="C-9")]},
   tick("PAY-T4", 50, ["S-X"]),
   {"error": {"sqlstate": "22023", "message": "Bill S-X was not found in this shop. Refresh the list and tick the bills again."},
    "rows": {"client_payments": {"count": 0}, "processed_ops": {"count": 0}, "account_transactions": {"count": 0},
             "sales": [{"match": {"id": "S-X"}, "expect": {"paidAmount": 0}}]}},
   "The lookup is by id AND this shop: another shop's bill is not found (BILL_NOT_FOUND); the error rolls the claim back.")

fx("ticked-05-another-clients-bill-refused",
   "A bill of another client of the same shop ticked: refused.",
   {"sales": THREE + [dict(sale("S-Y", "2026-11-01", 70, 0, "CASH", "UNPAID"), shopId="C-2")],
    "clients": [{"id": "C-2", "tenant_id": T, "name": "Client Two", "credit_limit": 0, "outstanding_balance": 70}]},
   tick("PAY-T5", 50, ["S-1", "S-Y"]),
   {"error": {"sqlstate": "22023", "message": "Bill S-Y belongs to another client. Refresh the list and tick the bills again."},
    "rows": {"client_payments": {"count": 0}, "sales": [{"match": {"id": "S-1"}, "expect": {"paidAmount": 40}}]}},
   "S-Y.shopId is C-2, not p_client_id C-1 (BILL_OF_ANOTHER_CLIENT).")

fx("ticked-06-voided-bill-refused",
   "A voided bill ticked (a stale screen): refused, nothing written.",
   {"sales": THREE + [sale("S-V", "2026-10-01", 30, 0, "CASH", "VOIDED", voided_at="2026-11-01T10:00:00Z")]},
   tick("PAY-T6", 30, ["S-V"]),
   {"error": {"sqlstate": "22023", "message": "Bill S-V was voided or deleted. Refresh the list and tick the bills again."},
    "rows": {"client_payments": {"count": 0}}},
   "voided_at set -> BILL_NOT_LIVE.")

fx("ticked-07-returned-bill-takes-up-to-its-total",
   "A bill with a 30 return ticked: it takes what the bill still owes (60); the return stays a credit on the account.",
   {"sales": THREE, "sales_returns": [{"id": "RET-1", "tenant_id": T, "sale_id": "S-1", "client_id": "C-1",
                                        "total_amount": 30, "date": "2026-11-05", "created_at": "2026-11-05T10:00:00Z"}]},
   tick("PAY-T7", 60, ["S-1"]),
   {"error": None, "returns": [{"allocated": 60, "on_bills": [{"sale_id": "S-1", "amount": 60}]}],
    "rows": {"sales": [{"match": {"id": "S-1"}, "expect": {"paidAmount": 100, "paymentStatus": "PAID", "receipt_paid": 60}}],
             "clients": [{"match": {"id": "C-1"}, "expect": {"outstanding_balance": 100}}]}},
   "The replay caps a bill at totalAmount - base (100 - 40 = 60), as for any receipt; a return is credited by "
   "_client_balance (20270102): owed 50 + 80 - return 30 = 100.")

fx("ticked-08-invoice-with-no-bill-refused",
   "An invoice with no bill behind it ticked: refused (receipt money lives on bills; none exist on production today).",
   {"sales": THREE, "invoices": [{"id": "INV-LONE", "tenant_id": T, "sale_id": None, "client_id": "C-1",
                                  "invoice_number": "INV-0009", "grand_total": 40, "paid_amount": 0, "payment_status": "UNPAID"}]},
   tick("PAY-T8", 40, ["INV-LONE"]),
   {"error": {"sqlstate": "22023", "message": "Invoice INV-LONE has no bill behind it, so a payment cannot be put on it. Collect without ticking it."},
    "rows": {"client_payments": {"count": 0}, "invoices": [{"match": {"id": "INV-LONE"}, "expect": {"paid_amount": 0}}]}},
   "invoice found, sale_id NULL -> INVOICE_HAS_NO_BILL.")

fx("ticked-09-gst-invoice-ticked-both-carry-the-money",
   "A GST invoice ticked by its own id: the money goes on its bill, and the bill and the invoice carry the same paid amount.",
   {"sales": [sale("S-3", "2026-11-03", 80, 0, "CASH", "UNPAID", invoice_id="GST-7")],
    "invoices": [{"id": "GST-7", "tenant_id": T, "sale_id": "S-3", "client_id": "C-1", "invoice_number": "GST/7",
                  "grand_total": 80, "paid_amount": 0, "payment_status": "UNPAID"}]},
   tick("PAY-T9", 50, ["GST-7"]),
   {"error": None, "returns": [{"allocated": 50, "on_bills": [{"sale_id": "S-3", "amount": 50}]}],
    "rows": {"sales": [{"match": {"id": "S-3"}, "expect": {"paidAmount": 50, "paymentStatus": "PARTIAL", "receipt_paid": 50}}],
             "invoices": [{"match": {"id": "GST-7"}, "expect": {"paid_amount": 50, "payment_status": "PARTIAL"}}],
             "client_payments": [{"match": {"id": "PAY-T9"}, "expect": {"for_bills": ["S-3"]}}]}},
   "An invoice id resolves to invoices.sale_id. The replay writes every live invoice of the bill (sale_id = bill), "
   "not only 'INV-' || bill.")

fx("ticked-10-edit-keeps-the-ticked-order",
   "A ticked collection of 100 edited to 50: the ticked order still decides (S-3 50, S-2 nothing); the invoice follows.",
   {"sales": THREE, "invoices": [INV2]},
   [tick("PAY-T10", 100, ["S-3", "S-2"]),
    {"function": "edit_client_payment", "args": {"p_tenant_id": T, "p_payment_id": "PAY-T10", "p_amount": 50}}],
   {"error": None, "returns": [{"allocated": 100}, 50],
    "rows": {"client_payments": [{"match": {"id": "PAY-T10"}, "expect": {"allocated_to": [{"sale_id": "S-3", "amount": 50}]}}],
             "sales": [{"match": {"id": "S-2"}, "expect": {"paidAmount": 0, "paymentStatus": "UNPAID", "receipt_paid": 0}},
                       {"match": {"id": "S-3"}, "expect": {"paidAmount": 50, "receipt_paid": 50}}],
             "invoices": [{"match": {"id": "INV-S-2"}, "expect": {"paid_amount": 0, "payment_status": "UNPAID"}}],
             "account_transactions": {"count": 1, "rows": [{"match": {"ref_id": "PAY-T10"}, "expect": {"amount": 50}}]}}},
   "for_bills is kept on the row; the replay after the edit fills S-3 first again.")

fx("ticked-11-delete-gives-the-ticked-bills-back",
   "A ticked collection deleted: the ticked bills and their invoice go back to what they were.",
   {"sales": THREE, "invoices": [INV2]},
   [tick("PAY-T11", 100, ["S-3", "S-2"]),
    {"function": "delete_client_payment", "args": {"p_tenant_id": T, "p_payment_id": "PAY-T11"}}],
   {"error": None, "returns": [{"allocated": 100}, 100],
    "rows": {"sales": [{"match": {"id": "S-2"}, "expect": {"paidAmount": 0, "receipt_paid": 0}},
                       {"match": {"id": "S-3"}, "expect": {"paidAmount": 0, "receipt_paid": 0, "paymentStatus": "UNPAID"}}],
             "invoices": [{"match": {"id": "INV-S-2"}, "expect": {"paid_amount": 0, "payment_status": "UNPAID"}}],
             "account_transactions": {"count": 0},
             "clients": [{"match": {"id": "C-1"}, "expect": {"outstanding_balance": 190}}]}},
   "Soft delete -> replay without the receipt.")
print("wrote", len(os.listdir(OUT)))
