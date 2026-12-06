#!/usr/bin/env python3
"""Fixtures for PR 258 (edit and delete where they are listed):
20270133 caller_may, 20270134 delete_sale refusals, 20270135 client delete
needs a settled account, 20270136 delete_purchase. Production today + every
pending migration (run.sh --migrated)."""
import json, os, copy

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "edit-delete")
T = "11111111-1111-4111-8111-111111111111"
T2 = "88888888-8888-4888-8888-888888888888"
U = "22222222-2222-4222-8222-222222222222"      # owner
U2 = "99999999-9999-4999-8999-999999999999"     # owner of another shop
US = "44444444-4444-4444-8444-444444444444"     # SALES role
UC = "66666666-6666-4666-8666-666666666666"     # custom, no sales.edit
UX = "77777777-7777-4777-8777-777777777777"     # custom, sales.edit but INACTIVE
UI = "12121212-1212-4212-8212-121212121212"     # INVENTORY role
LOC = "33333333-3333-4333-8333-333333333333"
LOC2 = "34343434-3434-4434-8434-343434343434"
M = "supabase/migrations/"


def gl(code, name, typ, nb):
    return {"id": f"55555555-0000-4000-8000-00000000{code}", "tenant_id": T, "code": code, "name": name,
            "type": typ, "category": typ, "normal_balance": nb}


BASE = {
    "users": [{"id": U, "tenant_id": T, "roles": ["OWNER"]},
              {"id": U2, "tenant_id": T2, "roles": ["OWNER"]},
              {"id": US, "tenant_id": T, "roles": ["SALES"]},
              {"id": UC, "tenant_id": T, "roles": [], "status": "ACTIVE",
               "permissions": {"sales": {"view": True, "edit": False}}},
              {"id": UX, "tenant_id": T, "roles": [], "status": "INACTIVE",
               "permissions": {"sales": {"view": True, "edit": True}}},
              {"id": UI, "tenant_id": T, "roles": ["INVENTORY"]}],
    "business_profile": [{"id": "BP-1", "tenant_id": T, "block_negative_stock": False, "tax_mode": "EXCLUSIVE"}],
    "inventory_locations": [{"id": LOC, "tenant_id": T, "name": "Main Warehouse", "type": "WAREHOUSE",
                             "created_at": "2026-01-01T00:00:00Z"}],
    "accounts": [{"id": "ACC-CASH", "tenant_id": T, "name": "Cash", "type": "CASH", "opening_balance": 0,
                  "is_default": True, "created_at": "2026-01-01T00:00:00Z"}],
    "clients": [{"id": "C-1", "tenant_id": T, "name": "Client One", "credit_limit": 0, "outstanding_balance": 0}],
    "gl_accounts": [gl("1000", "Cash", "ASSET", "DEBIT"), gl("1100", "Receivables", "ASSET", "DEBIT"),
                    gl("1200", "Inventory", "ASSET", "DEBIT"), gl("2000", "Payables", "LIABILITY", "CREDIT"),
                    gl("2200", "GST payable", "LIABILITY", "CREDIT"), gl("1300", "GST input", "ASSET", "DEBIT"),
                    gl("4000", "Sales", "INCOME", "CREDIT"), gl("5000", "Cost of goods sold", "EXPENSE", "DEBIT")],
}


def fx(fid, rule, src, desc, given_extra, when, then, derivation, role="authenticated"):
    g = copy.deepcopy(BASE)
    for k, v in given_extra.items():
        g[k] = g.get(k, []) + v
    d = {"id": fid, "rule": rule, "rule_md5": None, "rule_source": M + src,
         "runs_on": "migrated", "description": desc, "verified_against_sql": True,
         "environment": {"current_tenant_id": T, "is_global_admin": False, "now": "2026-12-05T10:00:00+05:30"},
         "given": g, "when": when, "then": then, "derivation": derivation}
    if role:
        d["environment"]["role"] = role
    with open(os.path.join(OUT, fid + ".json"), "w") as f:
        json.dump(d, f, indent=2)
        f.write("\n")


# ── delete_sale (20270134) ─────────────────────────────────────────────────
DS = "20270134_delete_sale_refusals.sql"


def sale(sid, total, paid, method, status, **kw):
    r = {"id": sid, "tenant_id": T, "shopId": "C-1", "totalAmount": total, "paidAmount": paid,
         "paymentStatus": status, "paymentMethod": method, "date": "2026-11-01",
         "created_at": "2026-11-01T10:00:00Z", "items": []}
    r.update(kw)
    return r


S1 = sale("S-1", 100, 0, "CREDIT", "UNPAID")
AUTO = {"id": "INV-S-1", "tenant_id": T, "sale_id": "S-1", "client_id": "C-1", "invoice_number": "INV-S-1",
        "grand_total": 100, "paid_amount": 0, "payment_status": "UNPAID", "created_at": "2026-11-01T10:00:00Z"}


def dsale(as_user=None, sid="S-1"):
    c = {"function": "delete_sale", "args": {"p_id": sid, "p_tenant_id": T, "p_user_id": U}}
    if as_user:
        c["as_user"] = as_user
    return c


KEPT = {"sales": [{"match": {"id": "S-1"}, "expect": {"deleted": False, "voided": False}}],
        "invoices": [{"match": {"id": "INV-S-1"}, "expect": {"deleted": False}}]}

fx("del-sale-01-owner-deletes-a-plain-bill", "delete_sale", DS,
   "The owner deletes a credit bill with only its automatic invoice: the bill is voided and soft-deleted, the "
   "automatic invoice soft-deleted.",
   {"sales": [S1], "invoices": [AUTO]}, dsale(),
   {"error": None, "returns": [None],
    "rows": {"sales": [{"match": {"id": "S-1"}, "expect": {"deleted": True, "voided": True}}],
             "invoices": [{"match": {"id": "INV-S-1"}, "expect": {"deleted": True}}]}},
   "caller_may: OWNER -> true. No return, the only invoice is 'INV-'||bill (not GST), no IRN -> void_sale, "
   "invoices deleted_at, sales deleted_at.")

fx("del-sale-02-resend-is-a-no-op", "delete_sale", DS,
   "The same delete sent twice: the second call finds the bill deleted and returns without writing.",
   {"sales": [S1], "invoices": [AUTO]}, [dsale(), dsale()],
   {"error": None, "returns": [None, None],
    "rows": {"sales": [{"match": {"id": "S-1"}, "expect": {"deleted": True, "voided": True}}],
             "account_transactions": {"count": 0}}},
   "Second call: v_sale.deleted_at IS NOT NULL -> RETURN.")

fx("del-sale-03-another-shops-user-refused", "delete_sale", DS,
   "A signed-in owner of another shop is refused; nothing changes.",
   {"sales": [S1], "invoices": [AUTO]}, dsale(as_user=U2),
   {"error": {"sqlstate": "P0001", "message": "Access denied"}, "rows": KEPT},
   "current_tenant_id() = T2 <> p_tenant_id -> 'Access denied' (as before).")

NOPERM = "You do not have permission to delete bills. Ask the shop owner to give you Sales edit rights."
fx("del-sale-04-custom-user-without-sales-edit-refused", "delete_sale", DS,
   "A custom-role login whose permissions say sales.edit false cannot delete a bill.",
   {"sales": [S1], "invoices": [AUTO]}, dsale(as_user=UC),
   {"error": {"sqlstate": "P0001", "message": NOPERM}, "rows": KEPT},
   "caller_may('sales','edit'): no role template -> permissions.sales.edit = 'false' -> false.")

fx("del-sale-05-inactive-login-refused", "delete_sale", DS,
   "A custom-role login with sales.edit true but status INACTIVE is refused.",
   {"sales": [S1], "invoices": [AUTO]}, dsale(as_user=UX),
   {"error": {"sqlstate": "P0001", "message": NOPERM}, "rows": KEPT},
   "caller_may: CUSTOM path requires COALESCE(status,'ACTIVE') = 'ACTIVE'.")

fx("del-sale-06-sales-role-allowed", "delete_sale", DS,
   "A SALES-role login may delete a bill (the Sales page rule).",
   {"sales": [S1], "invoices": [AUTO]}, dsale(as_user=US),
   {"error": None, "returns": [None],
    "rows": {"sales": [{"match": {"id": "S-1"}, "expect": {"deleted": True, "voided": True}}]}},
   "caller_may: SALES -> module in (sales, clients, daybook) -> true.")

fx("del-sale-07-bill-with-return-refused", "delete_sale", DS,
   "A bill with a live return is refused.",
   {"sales": [S1], "invoices": [AUTO],
    "sales_returns": [{"id": "SR-1", "tenant_id": T, "sale_id": "S-1", "total_amount": 10, "date": "2026-11-02"}]},
   dsale(),
   {"error": {"sqlstate": "P0001", "message": "This bill has a return. Undo the return first (Sales, Returns), then the bill can be deleted."},
    "rows": KEPT},
   "EXISTS live sales_returns for the bill -> BILL_HAS_RETURN.")

fx("del-sale-08-gst-invoice-refused", "delete_sale", DS,
   "A bill converted to a GST tax invoice (its own number, sales.invoice_id set) is refused.",
   {"sales": [dict(S1, invoice_id="INV-0007")],
    "invoices": [{"id": "INV-0007", "tenant_id": T, "sale_id": "S-1", "client_id": "C-1", "invoice_number": "GST/0007",
                  "grand_total": 100, "client_gstin": "27ABCDE1234F1Z5", "created_at": "2026-11-01T11:00:00Z"}]},
   dsale(),
   {"error": {"sqlstate": "P0001", "message": "This bill has GST invoice GST/0007. Its number has to stay in your series, so the bill cannot be deleted. Fixing it needs a credit note."},
    "rows": {"sales": [{"match": {"id": "S-1"}, "expect": {"deleted": False, "voided": False}}],
             "invoices": [{"match": {"id": "INV-0007"}, "expect": {"deleted": False}}]}},
   "Live invoice with sale_id = bill and id <> 'INV-S-1' -> BILL_IS_GST_INVOICE.")

fx("del-sale-09-irn-refused", "delete_sale", DS,
   "A bill whose automatic invoice carries an IRN being generated is refused.",
   {"sales": [S1], "invoices": [dict(AUTO, irn_status="PENDING")]}, dsale(),
   {"error": {"sqlstate": "P0001", "message": "Invoice INV-S-1 has an e-invoice number (IRN), or one is being generated, so the bill cannot be deleted here. An IRN is cancelled on the GST portal within 24 hours."},
    "rows": KEPT},
   "irn_status PENDING -> BILL_HAS_IRN.")

fx("del-sale-10-signed-out-refused", "delete_sale", DS,
   "A signed-out (anon) call cannot run delete_sale at all.",
   {"sales": [S1], "invoices": [AUTO]}, dsale(),
   {"error": {"sqlstate": "42501", "message": "permission denied for function delete_sale"}, "rows": KEPT},
   "EXECUTE revoked from PUBLIC and anon.", role="anon")

fx("del-sale-11-job-without-request-not-refused", "delete_sale", DS,
   "A service_role call (a job, no app user) is not subject to the app permission rule.",
   {"sales": [S1], "invoices": [AUTO]}, dsale(),
   {"error": None, "returns": [None],
    "rows": {"sales": [{"match": {"id": "S-1"}, "expect": {"deleted": True, "voided": True}}]}},
   "auth.role() = service_role -> the caller_may check is skipped, as void_sale does.", role="service_role")

# ── client delete (20270135) ───────────────────────────────────────────────
CD = "20270135_client_delete_needs_settled_account.sql"
OWES = sale("S-1", 160, 0, "CREDIT", "UNPAID")

fx("del-client-01-owing-client-refused-direct-update", "trg_clients_delete_needs_settled", CD,
   "The web/desktop delete (PATCH clients.deleted_at) of a client who owes 160 is refused.",
   {"sales": [OWES]},
   {"function": "harness.update_row", "args": {"p_table": "clients", "p_id": "C-1", "p_set": {"deleted_at": "2026-12-05T10:00:00Z"}}},
   {"error": {"sqlstate": "P0001", "message": "This client still owes you 160.00. Collect it, or settle the account, then delete. A client with money owed either way stays on your list so the amount is not lost."},
    "rows": {"clients": [{"match": {"id": "C-1"}, "expect": {"deleted": False}}]}},
   "_client_balance = 160 (credit bill unpaid) >= 0.01 -> CLIENT_OWES.")

fx("del-client-02-advance-refused-raw-delete", "trg_clients_delete_needs_settled", CD,
   "A raw DELETE (turned into deleted_at by soft_delete_row) of a client holding a 50 advance is refused.",
   {"client_payments": [{"id": "ADV-1", "tenant_id": T, "client_id": "C-1", "amount": 50, "date": "2026-11-20",
                         "payment_method": "CASH", "allocated_to": [], "created_at": "2026-11-20T10:00:00Z"}]},
   {"function": "harness.delete_row", "args": {"p_table": "clients", "p_id": "C-1"}},
   {"error": {"sqlstate": "P0001", "message": "This client has 50.00 paid in advance. Use it on a bill or pay it back, then delete. A client with money owed either way stays on your list so the amount is not lost."},
    "rows": {"clients": [{"match": {"id": "C-1"}, "expect": {"deleted": False}}]}},
   "soft_delete_row issues UPDATE deleted_at -> trigger; _client_balance = -50 -> CLIENT_HAS_ADVANCE.")

fx("del-client-03-settled-client-deletes", "trg_clients_delete_needs_settled", CD,
   "A client with every bill paid is deleted.",
   {"sales": [sale("S-1", 100, 100, "CASH", "PAID")]},
   {"function": "harness.update_row", "args": {"p_table": "clients", "p_id": "C-1", "p_set": {"deleted_at": "2026-12-05T10:00:00Z"}}},
   {"error": None, "returns": [None], "rows": {"clients": [{"match": {"id": "C-1"}, "expect": {"deleted": True}}]}},
   "_client_balance = 0 -> allowed.")

fx("del-client-04-another-shops-user-cannot-touch", "trg_clients_delete_needs_settled", CD,
   "A signed-in user of another shop cannot see the client to delete it (RLS); nothing changes.",
   {"sales": [sale("S-1", 100, 100, "CASH", "PAID")]},
   dict({"function": "harness.delete_row", "args": {"p_table": "clients", "p_id": "C-1"}}, as_user=U2),
   {"error": {"sqlstate": "P0001", "message": f"harness.delete_row: no clients row C-1 visible to authenticated"},
    "rows": {"clients": [{"match": {"id": "C-1"}, "expect": {"deleted": False}}]}},
   "RLS tenant_id = current_tenant_id() hides the row from T2.")

fx("del-client-05-older-backup-with-deleted-owing-client-restores", "trg_clients_delete_needs_settled", CD,
   "A backup holding a client deleted while owing (before this rule) restores, and its Undo works: the guard "
   "stands aside under is_restoring().",
   {"sales": [OWES], "clients": [{"id": "C-2", "tenant_id": T, "name": "Old Client", "deleted_at": "2026-10-01T00:00:00Z"}]},
   [{"function": "harness.stage_backup", "args": {"p_tenant": T}},
    {"function": "harness.apply_restore", "args": {"p_tenant": T}},
    {"function": "harness.undo_restore", "args": {"p_tenant": T}}],
   {"error": None, "returns": [None, None, None],
    "rows": {"clients": [{"match": {"id": "C-2"}, "expect": {"deleted": True}},
                         {"match": {"id": "C-1"}, "expect": {"deleted": False}}]}},
   "Trigger function returns NEW when is_restoring(); no new column, so no strip needed.",
   role=None)

# ── delete_purchase (20270136) ─────────────────────────────────────────────
DP = "20270136_delete_purchase.sql"
PROD = [{"id": "P-1", "tenant_id": T, "name": "Rice", "costPrice": 12, "stock": 30},
        {"id": "P-2", "tenant_id": T, "name": "Dal", "costPrice": 20, "stock": 5}]
SUP = [{"id": "SUP-1", "tenant_id": T, "name": "Supplier One", "balance": 0}]


def pur(pid, prod, qty, total, ptype, paid, bill="B-1", **kw):
    r = {"id": pid, "tenant_id": T, "linked_product_id": prod, "quantity": qty, "total_amount": total,
         "payment_type": ptype, "paid_amount": paid, "supplier_id": "SUP-1", "supplier_name": "Supplier One",
         "date": "2026-11-10", "bill_id": bill, "status": "RECEIVED", "created_at": f"2026-11-10T10:00:0{pid[-1]}Z"}
    r.update(kw)
    return r


def batch(bid, pid, prod, qty, cost, remaining=None, **kw):
    r = {"id": bid, "tenant_id": T, "product_id": prod, "purchase_id": pid, "supplier_id": "SUP-1",
         "received_date": "2026-11-10", "unit_cost": cost, "qty_received": qty,
         "qty_remaining": qty if remaining is None else remaining, "created_at": "2026-11-10T10:00:00Z"}
    r.update(kw)
    return r


def bal(prod, qty, loc=LOC):
    return {"tenant_id": T, "product_id": prod, "location_id": loc, "quantity": qty}


def out(atid, ref, amount, rtype="PURCHASE"):
    return {"id": atid, "tenant_id": T, "account_id": "ACC-CASH", "date": "2026-11-10", "direction": "OUT",
            "amount": amount, "mode": "CASH", "ref_type": rtype, "ref_id": ref, "note": "Purchase"}


# Bill B-1: two cash lines paid in full. Rice 10 @ 10 (100), Dal 5 @ 20 (100).
# Rice also has an older batch 20 @ 13 still open.
CASH_BILL = {
    "products": PROD, "suppliers": SUP,
    "purchases": [pur("PU-1", "P-1", 10, 100, "CASH", 100), pur("PU-2", "P-2", 5, 100, "CASH", 100)],
    "product_batches": [batch("a0000000-0000-4000-8000-000000000000", None, "P-1", 20, 13), batch("a0000000-0000-4000-8000-000000000001", "PU-1", "P-1", 10, 10),
                        batch("a0000000-0000-4000-8000-000000000002", "PU-2", "P-2", 5, 20)],
    "inventory_balances": [bal("P-1", 30), bal("P-2", 5)],
    "account_transactions": [out("AT-1", "PU-1", 100), out("AT-2", "PU-2", 100)],
}


def dpur(pid="PU-1", whole=None, as_user=None):
    a = {"p_tenant_id": T, "p_purchase_id": pid}
    if whole is not None:
        a["p_whole_bill"] = whole
    c = {"function": "delete_purchase", "args": a}
    if as_user:
        c["as_user"] = as_user
    return c


PU_KEPT = {"purchases": [{"match": {"id": "PU-1"}, "expect": {"deleted": False}}],
           "inventory_balances": [{"match": {"product_id": "P-1"}, "expect": {"quantity": 30}}],
           "product_batches": [{"match": {"id": "a0000000-0000-4000-8000-000000000001"}, "expect": {"deleted": False, "qty_remaining": 10}}]}

fx("del-purchase-01-cash-bill-whole", "delete_purchase", DP,
   "The owner deletes a two-line cash bill: stock out of the warehouse, both batches closed, Rice's cost "
   "recomputed from the older batch, both cash OUT rows withdrawn, supplier balance untouched (paid in full).",
   CASH_BILL, dpur(),
   {"error": None,
    "returns": [{"bill_id": "B-1", "deleted_lines": 2, "already_deleted": False, "not_found": False,
                 "stock": [{"product_id": "P-1", "quantity": 10, "location_id": LOC},
                           {"product_id": "P-2", "quantity": 5, "location_id": LOC}]}],
    "rows": {"purchases": [{"match": {"id": "PU-1"}, "expect": {"deleted": True}},
                           {"match": {"id": "PU-2"}, "expect": {"deleted": True}}],
             "inventory_balances": [{"match": {"product_id": "P-1"}, "expect": {"quantity": 20}},
                                    {"match": {"product_id": "P-2"}, "expect": {"quantity": 0}}],
             "product_batches": [{"match": {"id": "a0000000-0000-4000-8000-000000000001"}, "expect": {"deleted": True, "qty_remaining": 0}},
                                 {"match": {"id": "a0000000-0000-4000-8000-000000000002"}, "expect": {"deleted": True, "qty_remaining": 0}},
                                 {"match": {"id": "a0000000-0000-4000-8000-000000000000"}, "expect": {"deleted": False, "qty_remaining": 20}}],
             "products": [{"match": {"id": "P-1"}, "expect": {"costPrice": 13}},
                          {"match": {"id": "P-2"}, "expect": {"costPrice": 20}}],
             "account_transactions": [{"match": {"id": "AT-1"}, "absent": True}, {"match": {"id": "AT-2"}, "absent": True}],
             "suppliers": [{"match": {"id": "SUP-1"}, "expect": {"balance": 0}}]}},
   "Per line: adjust_inventory_atomic(-qty) at LOC (first WAREHOUSE); batch qty 0 + deleted; "
   "recompute_product_cost: P-1 open batches only BA-0 -> 13; P-2 none open -> NULL -> costPrice left at 20 "
   "(recompute writes only a non-null cost). added = 100 - clamp(100) = 0. deleted_at -> "
   "post_purchase_to_ledger (not legacy: each OUT equals its line total) deletes the PURCHASE row.")

fx("del-purchase-02-credit-line-takes-back-supplier-balance", "delete_purchase", DP,
   "Deleting an unpaid credit line of 100 takes 100 back from the supplier's balance.",
   {"products": PROD, "suppliers": [dict(SUP[0], balance=250)],
    "purchases": [pur("PU-1", "P-1", 10, 100, "CREDIT", 0, bill=None)],
    "product_batches": [batch("a0000000-0000-4000-8000-000000000001", "PU-1", "P-1", 10, 10)], "inventory_balances": [bal("P-1", 10)]},
   dpur(),
   {"error": None, "returns": [{"bill_id": "PU-1", "deleted_lines": 1, "not_found": False}],
    "rows": {"suppliers": [{"match": {"id": "SUP-1"}, "expect": {"balance": 150}}],
             "purchases": [{"match": {"id": "PU-1"}, "expect": {"deleted": True}}],
             "inventory_balances": [{"match": {"product_id": "P-1"}, "expect": {"quantity": 0}}],
             "account_transactions": {"count": 0}}},
   "added = 100 - clamp(paid 0) = 100; 250 - 100 = 150. No bill_id -> the line is its own bill.")

fx("del-purchase-03-part-paid-credit-line", "delete_purchase", DP,
   "A credit line of 100 with 30 paid at the counter: the supplier gets back 70, the 30 cash OUT is withdrawn.",
   {"products": PROD, "suppliers": [dict(SUP[0], balance=70)],
    "purchases": [pur("PU-1", "P-1", 10, 100, "CREDIT", 30, bill=None)],
    "product_batches": [batch("a0000000-0000-4000-8000-000000000001", "PU-1", "P-1", 10, 10)], "inventory_balances": [bal("P-1", 10)],
    "account_transactions": [out("AT-1", "PU-1", 30)]},
   dpur(),
   {"error": None, "returns": [{"deleted_lines": 1}],
    "rows": {"suppliers": [{"match": {"id": "SUP-1"}, "expect": {"balance": 0}}],
             "account_transactions": [{"match": {"id": "AT-1"}, "absent": True}]}},
   "added = 100 - 30 = 70. post_purchase_to_ledger on deleted_at deletes the PURCHASE row.")

fx("del-purchase-04-resend-already-deleted", "delete_purchase", DP,
   "The same delete sent twice: the second answers already_deleted and changes nothing more (stock is taken "
   "out once).",
   CASH_BILL, [dpur(), dpur()],
   {"error": None,
    "returns": [{"deleted_lines": 2, "already_deleted": False},
                {"bill_id": "B-1", "deleted_lines": 0, "already_deleted": True, "not_found": False, "stock": []}],
    "rows": {"inventory_balances": [{"match": {"product_id": "P-1"}, "expect": {"quantity": 20}}],
             "movement_log": {"count": 2}}},
   "Second call: the line row is deleted -> already_deleted, RETURN before any write.")

fx("del-purchase-05-phone-probe-answers-cleanly", "delete_purchase", DP,
   "The phone's availability probe (id '__phone_probe__') gets a clean not_found answer, nothing written.",
   CASH_BILL, dpur("__phone_probe__"),
   {"error": None,
    "returns": [{"bill_id": None, "deleted_lines": 0, "already_deleted": False, "not_found": True, "stock": []}],
    "rows": PU_KEPT},
   "No purchases row -> not_found jsonb after the tenant and permission checks.")

fx("del-purchase-06-another-shops-user-refused", "delete_purchase", DP,
   "A signed-in owner of another shop is refused.",
   CASH_BILL, dpur(as_user=U2),
   {"error": {"sqlstate": "P0001", "message": "Access denied"}, "rows": PU_KEPT},
   "current_tenant_id() = T2 <> p_tenant_id.")

fx("del-purchase-07-sales-role-refused", "delete_purchase", DP,
   "A SALES-role login cannot delete purchases.",
   CASH_BILL, dpur(as_user=US),
   {"error": {"sqlstate": "P0001", "message": "You do not have permission to delete purchases. Ask the shop owner to give you Purchases edit rights."},
    "rows": PU_KEPT},
   "caller_may('purchases','edit'): SALES -> false.")

fx("del-purchase-08-inventory-role-allowed", "delete_purchase", DP,
   "An INVENTORY-role login may delete a purchase.",
   CASH_BILL, dpur(as_user=UI),
   {"error": None, "returns": [{"deleted_lines": 2}],
    "rows": {"purchases": [{"match": {"id": "PU-1"}, "expect": {"deleted": True}}]}},
   "caller_may: INVENTORY -> purchases -> true.")

fx("del-purchase-09-supplier-payment-refused", "delete_purchase", DP,
   "A bill with a payment recorded against one of its lines is refused.",
   dict(CASH_BILL, supplier_payments=[{"id": "SP-1", "tenant_id": T, "supplier_id": "SUP-1", "amount": 40,
                                       "date": "2026-11-12", "purchase_id": "PU-2"}]),
   dpur(),
   {"error": {"sqlstate": "P0001", "message": "1 payment of 40.00 to the supplier is recorded against this bill. Delete it first (Supplier, Payments), then delete the bill."},
    "rows": PU_KEPT},
   "Live supplier_payments with purchase_id in the bill's lines -> PURCHASE_HAS_PAYMENTS.")

fx("del-purchase-10-goods-used-refused", "delete_purchase", DP,
   "A bill whose Rice batch has 4 of 10 sold is refused (COGS is never rewritten).",
   dict(CASH_BILL, product_batches=[batch("a0000000-0000-4000-8000-000000000001", "PU-1", "P-1", 10, 10, remaining=6), batch("a0000000-0000-4000-8000-000000000002", "PU-2", "P-2", 5, 20)]),
   dpur(),
   {"error": {"sqlstate": "P0001", "message": "Rice: 4 of the 10 on this bill are already sold or used, so the bill cannot be deleted. Record a purchase return for what is left instead."},
    "rows": {"purchases": [{"match": {"id": "PU-1"}, "expect": {"deleted": False}}]}},
   "qty_remaining 6 < qty_received 10 -> PURCHASE_GOODS_USED.")

fx("del-purchase-11-stock-short-refused", "delete_purchase", DP,
   "Only 3 Rice left at the warehouse while the line added 10: refused.",
   dict(CASH_BILL, product_batches=[batch("a0000000-0000-4000-8000-000000000001", "PU-1", "P-1", 10, 10), batch("a0000000-0000-4000-8000-000000000002", "PU-2", "P-2", 5, 20)],
        inventory_balances=[bal("P-1", 3), bal("P-2", 5)]),
   dpur(),
   {"error": {"sqlstate": "P0001", "message": "Rice: only 3 left in stock, and this bill added 10. The rest was sold or moved, so the bill cannot be deleted."},
    "rows": {"purchases": [{"match": {"id": "PU-1"}, "expect": {"deleted": False}}]}},
   "inventory_balances at LOC 3 < 10 -> PURCHASE_STOCK_SHORT.")

fx("del-purchase-12-return-refused", "delete_purchase", DP,
   "A bill with a purchase return against a line is refused.",
   dict(CASH_BILL, purchase_returns=[{"id": "PR-1", "tenant_id": T, "purchase_id": "PU-1", "supplier_id": "SUP-1",
                                      "product_id": "P-1", "quantity": 1, "unit_price": 10, "total_amount": 10, "date": "2026-11-12"}]),
   dpur(),
   {"error": {"sqlstate": "P0001", "message": "Goods from this bill were returned to the supplier, so it cannot be deleted. A purchase return cannot be undone yet."},
    "rows": PU_KEPT},
   "Live purchase_returns -> PURCHASE_HAS_RETURN.")

fx("del-purchase-13-one-line-of-a-bill", "delete_purchase", DP,
   "p_whole_bill false: only the Dal line goes; the Rice line and its cash row stay.",
   CASH_BILL, dpur("PU-2", whole=False),
   {"error": None, "returns": [{"bill_id": "B-1", "deleted_lines": 1}],
    "rows": {"purchases": [{"match": {"id": "PU-1"}, "expect": {"deleted": False}},
                           {"match": {"id": "PU-2"}, "expect": {"deleted": True}}],
             "account_transactions": [{"match": {"id": "AT-1"}, "expect": {"amount": 100}},
                                      {"match": {"id": "AT-2"}, "absent": True}]}},
   "Per-line posting (each OUT = its line total), so one line may go alone.")

LEGACY = dict(CASH_BILL, account_transactions=[out("AT-B", "PU-1", 200)])
fx("del-purchase-14-old-bill-grain-one-line-refused", "delete_purchase", DP,
   "A bill saved the older way (one cash row of 200 for the whole bill): one line alone is refused.",
   LEGACY, dpur("PU-2", whole=False),
   {"error": {"sqlstate": "P0001", "message": "This bill was saved the older way, with one cash entry for the whole bill. Delete the whole bill instead of one line."},
    "rows": {"purchases": [{"match": {"id": "PU-2"}, "expect": {"deleted": False}}],
             "account_transactions": [{"match": {"id": "AT-B"}, "expect": {"amount": 200}}]}},
   "AT-B 200 matches neither PU-1's total (100) nor its paid-at-counter (100) -> post_purchase_to_ledger's legacy test.")

fx("del-purchase-15-old-bill-grain-whole-bill", "delete_purchase", DP,
   "The whole older-way bill: both lines deleted and the single 200 cash row removed (the trigger leaves it).",
   LEGACY, dpur(),
   {"error": None, "returns": [{"deleted_lines": 2}],
    "rows": {"account_transactions": [{"match": {"id": "AT-B"}, "absent": True}],
             "_sync_tombstones": [{"match": {"tbl": "account_transactions", "row_id": "AT-B"}, "expect": {}}],
             "purchases": [{"match": {"id": "PU-2"}, "expect": {"deleted": True}}]}},
   "Legacy + no live line left -> DELETE the bill's PURCHASE rows; sync_record_delete writes the tombstone.")

fx("del-purchase-16-batch-in-another-store", "delete_purchase", DP,
   "A batch that names its store takes the stock from that store, not the first warehouse.",
   dict(CASH_BILL,
        inventory_locations=[{"id": LOC2, "tenant_id": T, "name": "Second store", "type": "WAREHOUSE", "created_at": "2026-01-02T00:00:00Z"}],
        purchases=[pur("PU-1", "P-1", 10, 100, "CASH", 100, bill=None)],
        product_batches=[batch("a0000000-0000-4000-8000-000000000001", "PU-1", "P-1", 10, 10, warehouse_id=LOC2)],
        inventory_balances=[bal("P-1", 0), bal("P-1", 10, LOC2)],
        account_transactions=[out("AT-1", "PU-1", 100)]),
   dpur(),
   {"error": None, "returns": [{"stock": [{"product_id": "P-1", "quantity": 10, "location_id": LOC2}]}],
    "rows": {"inventory_balances": [{"match": {"location_id": LOC2}, "expect": {"quantity": 0}},
                                    {"match": {"location_id": LOC}, "expect": {"quantity": 0}}]}},
   "batch.warehouse_id first, then the first WAREHOUSE.")

fx("del-client-06-restore-puts-back-a-deleted-owing-client", "trg_clients_delete_needs_settled", CD,
   "Today the client is live and owes; the backup holds it deleted. Restoring that backup deletes it again "
   "without being refused (a restore puts back exactly what was saved).",
   {"sales": [sale("S-2", 90, 0, "CREDIT", "UNPAID", shopId="C-2")],
    "clients": [{"id": "C-2", "tenant_id": T, "name": "Old Client", "deleted_at": "2026-10-01T00:00:00Z"}]},
   [{"function": "harness.stage_backup", "args": {"p_tenant": T}},
    {"function": "harness.update_row", "args": {"p_table": "clients", "p_id": "C-2", "p_set": {"deleted_at": None}}},
    {"function": "harness.apply_restore", "args": {"p_tenant": T}}],
   {"error": None, "returns": [None, None, None],
    "rows": {"clients": [{"match": {"id": "C-2"}, "expect": {"deleted": True}}]}},
   "Un-deleting is not guarded (only NULL -> time). The restore writes C-2 back with deleted_at set while "
   "app.restoring is on; the trigger function returns NEW under is_restoring().",
   role=None)

# ── client delete counts the opening balance (20270142) ───────────────────
OB = "20270142_client_delete_counts_opening_balance.sql"
OWE_MSG = ("This client still owes you {}. Collect it, or settle the account, then delete. "
           "A client with money owed either way stays on your list so the amount is not lost.")
ADV_MSG = ("This client has {} paid in advance. Use it on a bill or pay it back, then delete. "
           "A client with money owed either way stays on your list so the amount is not lost.")
PATCH_DEL = {"function": "harness.update_row",
             "args": {"p_table": "clients", "p_id": "C-1", "p_set": {"deleted_at": "2026-12-05T10:00:00Z"}}}
KEPT = {"clients": [{"match": {"id": "C-1"}, "expect": {"deleted": False}}]}


def fxo(fid, desc, opening, typ, given_extra, when, then, derivation, role="authenticated"):
    """fx with C-1 carrying an opening balance (BASE is put back afterwards)."""
    saved = copy.deepcopy(BASE["clients"])
    BASE["clients"][0].update({"opening_balance": opening, "opening_balance_type": typ})
    try:
        fx(fid, "trg_clients_delete_needs_settled", OB, desc, given_extra, when, then, derivation, role=role)
    finally:
        BASE["clients"] = saved


fxo("del-client-opening-01-owed-only-refused", "A client whose only debt is an opening balance of 500 "
    "(debit) shows 0 on every screen; the web/desktop delete (PATCH deleted_at) is refused.",
    500, "debit", {}, PATCH_DEL,
    {"error": {"sqlstate": "P0001", "message": OWE_MSG.format("500.00")}, "rows": KEPT},
    "_client_balance = 0 -> opening 500 debit = +500 -> CLIENT_OWES.")

fxo("del-client-opening-02-credit-only-refused-raw-delete", "A client whose only balance is an opening "
    "credit of 300 (the shop owes them): a raw DELETE (soft_delete_row -> deleted_at) is refused.",
    300, "credit", {}, {"function": "harness.delete_row", "args": {"p_table": "clients", "p_id": "C-1"}},
    {"error": {"sqlstate": "P0001", "message": ADV_MSG.format("300.00")}, "rows": KEPT},
    "_client_balance = 0 -> opening 300 credit = -300 -> CLIENT_HAS_ADVANCE.")

fxo("del-client-opening-03-owed-and-advance-refused-as-screen-shows", "Opening 500 owed and an "
    "unallocated receipt of 500. No receipt pays an opening balance down, so every screen shows 500 "
    "advance: refused with the advance, as the screen says.",
    500, "debit",
    {"client_payments": [{"id": "ADV-1", "tenant_id": T, "client_id": "C-1", "amount": 500, "date": "2026-11-20",
                          "payment_method": "CASH", "allocated_to": [], "created_at": "2026-11-20T10:00:00Z"}]},
    PATCH_DEL,
    {"error": {"sqlstate": "P0001", "message": ADV_MSG.format("500.00")}, "rows": KEPT},
    "_client_balance = -500 (outstanding_balance, the screen figure) is not zero -> it decides; "
    "the opening balance is not netted against it.")

fxo("del-client-opening-04-bills-owing-message-is-the-screen-figure", "Opening 500 owed and a credit "
    "bill of 300 unpaid: refused with 300, the figure the screen shows.",
    500, "debit", {"sales": [sale("S-1", 300, 0, "CREDIT", "UNPAID")]}, PATCH_DEL,
    {"error": {"sqlstate": "P0001", "message": OWE_MSG.format("300.00")}, "rows": KEPT},
    "_client_balance = 300 -> CLIENT_OWES 300.")

fxo("del-client-opening-05-zero-opening-settled-deletes", "Opening balance 0 and every bill paid: "
    "the client is deleted.",
    0, "debit", {"sales": [sale("S-1", 100, 100, "CASH", "PAID")]}, PATCH_DEL,
    {"error": None, "returns": [None], "rows": {"clients": [{"match": {"id": "C-1"}, "expect": {"deleted": True}}]}},
    "_client_balance = 0, opening 0 -> allowed.")

fxo("del-client-opening-06-zero-and-delete-in-one-write-refused", "One PATCH that sets the opening "
    "balance to 0 and deletes the client is judged on the opening balance that stood: refused.",
    500, "debit", {},
    {"function": "harness.update_row", "args": {"p_table": "clients", "p_id": "C-1",
                                                "p_set": {"opening_balance": 0, "deleted_at": "2026-12-05T10:00:00Z"}}},
    {"error": {"sqlstate": "P0001", "message": OWE_MSG.format("500.00")},
     "rows": {"clients": [{"match": {"id": "C-1"}, "expect": {"deleted": False, "opening_balance": 500}}]}},
    "The opening balance is read from OLD.")

fxo("del-client-opening-07-another-shops-user-cannot-touch", "A signed-in user of another shop "
    "cannot see the client (opening 500) to delete it (RLS); nothing changes.",
    500, "debit", {},
    dict({"function": "harness.delete_row", "args": {"p_table": "clients", "p_id": "C-1"}}, as_user=U2),
    {"error": {"sqlstate": "P0001", "message": "harness.delete_row: no clients row C-1 visible to authenticated"},
     "rows": KEPT},
    "RLS tenant_id = current_tenant_id() hides the row from T2.")

fxo("del-client-opening-08-older-backup-with-deleted-opening-client-restores", "A backup holding a "
    "client deleted with an opening balance of 500 (before this rule) restores, and its Undo works: the "
    "guard stands aside under is_restoring().",
    0, "debit",
    {"clients": [{"id": "C-2", "tenant_id": T, "name": "Old Client", "opening_balance": 500,
                  "opening_balance_type": "debit", "deleted_at": "2026-10-01T00:00:00Z"}]},
    [{"function": "harness.stage_backup", "args": {"p_tenant": T}},
     {"function": "harness.apply_restore", "args": {"p_tenant": T}},
     {"function": "harness.undo_restore", "args": {"p_tenant": T}}],
    {"error": None, "returns": [None, None, None],
     "rows": {"clients": [{"match": {"id": "C-2"}, "expect": {"deleted": True, "opening_balance": 500}},
                          {"match": {"id": "C-1"}, "expect": {"deleted": False}}]}},
    "Trigger function returns NEW when is_restoring(); no new column.",
    role=None)

fxo("del-client-opening-09-undelete-untouched", "Un-deleting a deleted client that has an opening "
    "balance of 500 is not guarded (only NULL -> time is).",
    0, "debit",
    {"clients": [{"id": "C-2", "tenant_id": T, "name": "Old Client", "opening_balance": 500,
                  "opening_balance_type": "debit", "deleted_at": "2026-10-01T00:00:00Z"}]},
    {"function": "harness.update_row", "args": {"p_table": "clients", "p_id": "C-2", "p_set": {"deleted_at": None}}},
    {"error": None, "returns": [None], "rows": {"clients": [{"match": {"id": "C-2"}, "expect": {"deleted": False}}]}},
    "The trigger's WHEN is OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL.")
