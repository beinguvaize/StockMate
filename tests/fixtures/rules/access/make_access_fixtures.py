#!/usr/bin/env python3
"""Write tests/fixtures/rules/access/*.json: the six access holes closed by
supabase/migrations/20270131_close_access_holes.sql.

Each hole gets a "captured" fixture (production today: the hole is open; it
must pass without the migration, which proves the "migrated" one can fail)
and a "migrated" one (the hole is closed), plus fixtures without "runs_on"
for what a legitimate caller does, which must pass in both modes.

The pre-migration state these run against is prod_access_state.sql (load it
after client_roles.sql; see its header). Re-run this after editing it, then
scripts/rules-db/run.sh --mark and run.sh --migrated --mark.
"""
import json
import os

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = "supabase/migrations/20270131_close_access_holes.sql"

T = "11111111-1111-4111-8111-111111111111"       # the shop
OTHER = "99999999-9999-4999-8999-999999999999"   # another shop
OWNER = "22222222-2222-4222-8222-222222222222"   # T's owner
STAFF = "22222222-2222-4222-8222-222222222223"   # T's staff (not owner)
OUTSIDER = "77777777-7777-4777-8777-777777777777"  # owner of OTHER, not in T
GADMIN = "77777777-7777-4777-8777-777777777778"  # global admin (home shop OTHER)
LOC = "33333333-3333-4333-8333-333333333333"


def users(first):
    rows = {
        OWNER: {"id": OWNER, "tenant_id": T, "roles": ["OWNER"]},
        STAFF: {"id": STAFF, "tenant_id": T, "roles": ["STAFF"]},
        OUTSIDER: {"id": OUTSIDER, "tenant_id": OTHER, "roles": ["OWNER"]},
        GADMIN: {"id": GADMIN, "tenant_id": OTHER, "roles": ["GLOBAL_ADMIN"]},
    }
    return [rows[first]] + [r for k, r in rows.items() if k != first]


def gl(code, name, typ, bal):
    return {"id": f"55555555-0000-4000-8000-00000000{code}", "tenant_id": T, "code": code,
            "name": name, "type": typ, "category": typ, "normal_balance": bal}


def base_given(first):
    return {
        "users": users(first),
        "business_profile": [{"id": "BP-1", "tenant_id": T, "block_negative_stock": False, "tax_mode": "EXCLUSIVE"}],
        "inventory_locations": [{"id": LOC, "tenant_id": T, "name": "Main Warehouse", "type": "WAREHOUSE",
                                 "created_at": "2026-01-01T00:00:00Z"}],
        "accounts": [{"id": "ACC-CASH", "tenant_id": T, "name": "Cash", "type": "CASH", "opening_balance": 0,
                      "is_default": True, "created_at": "2026-01-01T00:00:00Z"}],
        "products": [{"id": "P-SALT", "tenant_id": T, "name": "Salt", "costPrice": 10, "stock": 10,
                      "product_type": "STANDARD"}],
        "inventory_balances": [{"location_id": LOC, "product_id": "P-SALT", "tenant_id": T, "quantity": 10}],
        "gl_accounts": [gl("1000", "Cash", "ASSET", "DEBIT"), gl("1100", "Receivables", "ASSET", "DEBIT"),
                        gl("1200", "Inventory", "ASSET", "DEBIT"), gl("2000", "Payables", "LIABILITY", "CREDIT"),
                        gl("2200", "GST payable", "LIABILITY", "CREDIT"), gl("4000", "Sales", "INCOME", "CREDIT"),
                        gl("5000", "Cost of goods sold", "EXPENSE", "DEBIT")],
        "clients": [{"id": "C-1", "tenant_id": T, "name": "Client One", "credit_limit": 0, "outstanding_balance": 0}],
        "suppliers": [{"id": "SUP-1", "tenant_id": T, "name": "Supplier One", "balance": 0}],
    }


def fx(fid, rule, desc, first, role, when, then, derivation, runs_on=None, extra_given=None):
    given = base_given(first)
    for k, v in (extra_given or {}).items():
        given[k] = v
    out = {"id": fid, "rule": rule, "rule_md5": None, "rule_source": SRC}
    if runs_on:
        out["runs_on"] = runs_on
    out.update({
        "description": desc,
        "verified_against_sql": False,
        "environment": {"current_tenant_id": T, "is_global_admin": False, "now": "2026-12-06T10:00:00+05:30",
                        **({"role": role} if role else {})},
        "given": given,
        "when": when,
        "then": {"error": None, "returns": None, "rows": {}, **then},
        "derivation": derivation,
    })
    return out


RLS_CP = {"sqlstate": "42501", "message": 'new row violates row-level security policy for table "client_payments"'}
DENIED = {"sqlstate": "42501", "message": "Access denied"}


def perm_fn(name):
    return {"sqlstate": "42501", "message": f"permission denied for function {name}"}


def perm_tbl(name):
    return {"sqlstate": "42501", "message": f"permission denied for table {name}"}


CP_ROW = {"id": "CP-NEW", "tenant_id": T, "client_id": "C-1", "amount": 5, "date": "2026-12-06",
          "payment_method": "CASH"}
INSERT_CP = {"function": "harness.insert_row", "args": {"p_table": "client_payments", "p_row": CP_ROW}}
CP_CREATED = {"client_payments": {"count": 1, "rows": [{"match": {"id": "CP-NEW"}, "expect": {"tenant_id": T, "amount": 5}}]}}
CP_NONE = {"client_payments": [{"match": {"id": "CP-NEW"}, "absent": True}]}

SP = [{"id": "SP-1", "tenant_id": T, "supplier_id": "SUP-1", "amount": 7, "date": "2026-12-01",
       "payment_method": "CASH"}]
DELETE_SP = {"function": "harness.delete_row", "args": {"p_table": "supplier_payments", "p_id": "SP-1"}}

SALE = [{"id": "S-D", "tenant_id": T, "date": "2026-12-06", "totalAmount": 40, "paymentMethod": "CASH",
         "items": [{"id": "P-SALT", "quantity": 2, "name": "Salt", "price": 20}],
         "fulfillment_status": "PENDING_DISPATCH"}]
DISPATCH = {"function": "dispatch_sale", "args": {"p_sale_id": "S-D", "p_user_id": None}}
DISPATCHED = {
    "sales": [{"match": {"id": "S-D"}, "expect": {"fulfillment_status": "DISPATCHED"}}],
    "inventory_balances": [{"match": {"product_id": "P-SALT"},
                            "expect": {"quantity": 8, "compare": "float8: abs(diff) < 1e-9"}}],
    "movement_log": {"count": 1, "rows": [{"match": {"reason": "Dispatched: S-D"},
                                            "expect": {"type": "OUT", "quantity": 2, "tenant_id": T}}]},
}
NOT_DISPATCHED = {
    "sales": [{"match": {"id": "S-D"}, "expect": {"fulfillment_status": "PENDING_DISPATCH"}}],
    "inventory_balances": [{"match": {"product_id": "P-SALT"},
                            "expect": {"quantity": 10, "compare": "float8: abs(diff) < 1e-9"}}],
    "movement_log": {"count": 0},
}

INVOICE = [{"id": "INV-1", "tenant_id": T, "invoice_number": "INV-0001", "grand_total": 100,
            "taxable_amount": 100, "client_id": "C-1", "client_name": "Client One", "items": []}]


def irn(user):
    return {"function": "enqueue_irn_request", "args": {"p_invoice_id": "INV-1", "p_user_id": user}}


QUEUED = {"e_invoice_irn": {"count": 1, "rows": [{"match": {"invoice_id": "INV-1"}, "expect": {"tenant_id": T, "status": "PENDING"}}]},
          "invoices": [{"match": {"id": "INV-1"}, "expect": {"irn_status": "PENDING"}}]}
NOT_QUEUED = {"e_invoice_irn": {"count": 0},
              "invoices": [{"match": {"id": "INV-1"}, "expect": {"irn_status": None}}]}

F = []

# ── 1. client_payments insert ───────────────────────────────────────────────
F.append(fx("access-cp-insert-member-own-shop", "client_payments.tenant_insert",
            "A staff member (not owner) of the shop inserts a client payment for their own shop directly, as the phone's settlement screen and the web's payment audit row do: allowed.",
            STAFF, "authenticated", INSERT_CP, {"rows": CP_CREATED},
            "Before: WITH CHECK (true). After: tenant_id = current_tenant_id() (the caller's users row: T) -> passes."))
F.append(fx("access-cp-insert-global-admin-other-shop", "client_payments.tenant_insert",
            "A global admin whose own shop is another one inserts into this shop (impersonation): allowed, as on supplier_payments.",
            GADMIN, "authenticated", INSERT_CP, {"rows": CP_CREATED},
            "After: tenant_id <> current_tenant_id() but is_global_admin() -> passes."))
F.append(fx("access-cp-insert-nonmember-open-today", "client_payments.tenant_insert",
            "HOLE 1 on production today: the owner of another shop inserts a payment into this shop and it is saved.",
            OUTSIDER, "authenticated", INSERT_CP, {"rows": CP_CREATED},
            "WITH CHECK (true) admits any row.", runs_on="captured"))
F.append(fx("access-cp-insert-nonmember-refused", "client_payments.tenant_insert",
            "After 20270131: the owner of another shop cannot insert a payment into this shop.",
            OUTSIDER, "authenticated", INSERT_CP, {"error": RLS_CP, "rows": CP_NONE},
            "current_tenant_id() = OTHER <> T and not a global admin -> the WITH CHECK fails.", runs_on="migrated"))
F.append(fx("access-cp-insert-anon-refused", "client_payments.tenant_insert",
            "Signed out: no client payment can be inserted (no jwt, current_tenant_id() is NULL).",
            OWNER, "anon", INSERT_CP, {"error": RLS_CP, "rows": CP_NONE},
            "NULL = T is not true and is_global_admin() is false.", runs_on="migrated"))

# ── 2. supplier_payments delete ─────────────────────────────────────────────
F.append(fx("access-sp-delete-owner-allowed", "supplier_payments.tenant_delete",
            "The shop's owner hard-deletes a supplier payment directly: allowed before and after.",
            OWNER, "authenticated", DELETE_SP,
            {"rows": {"supplier_payments": [{"match": {"id": "SP-1"}, "absent": True}]}},
            "Same shop and is_tenant_admin() (roles has OWNER).", extra_given={"supplier_payments": SP}))
F.append(fx("access-sp-delete-staff-open-today", "supplier_payments.tenant_delete",
            "HOLE 2 on production today: a staff member (not owner) hard-deletes a supplier payment.",
            STAFF, "authenticated", DELETE_SP,
            {"rows": {"supplier_payments": [{"match": {"id": "SP-1"}, "absent": True}]}},
            "USING only checks the shop.", runs_on="captured", extra_given={"supplier_payments": SP}))
F.append(fx("access-sp-delete-staff-refused", "supplier_payments.tenant_delete",
            "After 20270131: a staff member (not owner) cannot hard-delete a supplier payment (the row is not visible to the DELETE, as with client_payments).",
            STAFF, "authenticated", DELETE_SP,
            {"error": {"message": "harness.delete_row: no supplier_payments row SP-1 visible to authenticated"},
             "rows": {"supplier_payments": [{"match": {"id": "SP-1"}, "expect": {"amount": 7}}]}},
            "is_tenant_admin() is false for roles {STAFF}; a DELETE whose USING fails removes 0 rows.",
            runs_on="migrated", extra_given={"supplier_payments": SP}))

# ── 3. dispatch_sale ────────────────────────────────────────────────────────
F.append(fx("access-dispatch-member-ok", "dispatch_sale",
            "A staff member of the shop dispatches the shop's pending sale (the web's dispatchSale): stock leaves the warehouse.",
            STAFF, "authenticated", {**DISPATCH, "args": {"p_sale_id": "S-D", "p_user_id": STAFF}},
            {"rows": DISPATCHED}, "Same shop; body otherwise unchanged: 10 - 2 = 8, one OUT movement, DISPATCHED.",
            extra_given={"sales": SALE}))
F.append(fx("access-dispatch-anon-open-today", "dispatch_sale",
            "HOLE 3 on production today: signed out, anyone who knows a sale id dispatches it and moves stock.",
            OWNER, "anon", DISPATCH, {"rows": DISPATCHED}, "EXECUTE granted to anon; no shop check.",
            runs_on="captured", extra_given={"sales": SALE}))
F.append(fx("access-dispatch-anon-refused", "dispatch_sale",
            "After 20270131: signed out, dispatch_sale cannot be called.",
            OWNER, "anon", DISPATCH, {"error": perm_fn("dispatch_sale"), "rows": NOT_DISPATCHED},
            "REVOKE ... FROM PUBLIC, anon.", runs_on="migrated", extra_given={"sales": SALE}))
F.append(fx("access-dispatch-other-shop-open-today", "dispatch_sale",
            "HOLE 3 on production today: the owner of another shop dispatches this shop's sale.",
            OUTSIDER, "authenticated", DISPATCH, {"rows": DISPATCHED}, "No shop check.",
            runs_on="captured", extra_given={"sales": SALE}))
F.append(fx("access-dispatch-other-shop-refused", "dispatch_sale",
            "After 20270131: the owner of another shop cannot dispatch this shop's sale; nothing moves.",
            OUTSIDER, "authenticated", DISPATCH, {"error": DENIED, "rows": NOT_DISPATCHED},
            "sale.tenant_id T IS DISTINCT FROM current_tenant_id() OTHER, not a global admin -> Access denied.",
            runs_on="migrated", extra_given={"sales": SALE}))

# ── 4. enqueue_irn_request ──────────────────────────────────────────────────
F.append(fx("access-irn-member-ok", "enqueue_irn_request",
            "The owner queues IRN for their own invoice with their own user id (web enqueueIrn, phone _enqueueIrn): queued.",
            OWNER, "authenticated", irn(OWNER),
            {"returns": [{"status": "PENDING", "already_existed": False}], "rows": QUEUED},
            "p_user_id = auth.uid(); tenant from users = T; invoice in T.", extra_given={"invoices": INVOICE}))
F.append(fx("access-irn-anon-open-today", "enqueue_irn_request",
            "HOLE 4 on production today: signed out, passing any shop user's id queues IRN for that shop's invoice.",
            OWNER, "anon", irn(OWNER), {"rows": QUEUED}, "EXECUTE granted to anon; the shop comes from p_user_id.",
            runs_on="captured", extra_given={"invoices": INVOICE}))
F.append(fx("access-irn-anon-refused", "enqueue_irn_request",
            "After 20270131: signed out, enqueue_irn_request cannot be called.",
            OWNER, "anon", irn(OWNER), {"error": perm_fn("enqueue_irn_request"), "rows": NOT_QUEUED},
            "REVOKE ... FROM PUBLIC, anon.", runs_on="migrated", extra_given={"invoices": INVOICE}))
F.append(fx("access-irn-spoofed-user-open-today", "enqueue_irn_request",
            "HOLE 4 on production today: signed in to another shop, passing this shop owner's id queues IRN here.",
            OUTSIDER, "authenticated", irn(OWNER), {"rows": QUEUED}, "The shop comes from p_user_id.",
            runs_on="captured", extra_given={"invoices": INVOICE}))
F.append(fx("access-irn-spoofed-user-refused", "enqueue_irn_request",
            "After 20270131: signed in to another shop, passing this shop owner's id is refused.",
            OUTSIDER, "authenticated", irn(OWNER), {"error": DENIED, "rows": NOT_QUEUED},
            "p_user_id IS DISTINCT FROM auth.uid(), not a global admin -> Access denied.",
            runs_on="migrated", extra_given={"invoices": INVOICE}))

# ── 5. snapshot tables ──────────────────────────────────────────────────────
COUNT_SNAP = {"function": "harness.count_rows", "args": {"p_table": "_phase5b_snapshot"}}
F.append(fx("access-snapshot-anon-read-open-today", "_phase5b_snapshot",
            "HOLE 5 on production today: signed out, a snapshot table of shop rows is readable.",
            OWNER, "anon", COUNT_SNAP, {"returns": [1]}, "RLS off, SELECT granted to anon.", runs_on="captured"))
for role in ("anon", "authenticated"):
    F.append(fx(f"access-snapshot-{role}-read-refused", "_phase5b_snapshot",
                f"After 20270131: as {role}, the snapshot table cannot be read.",
                OWNER, role, COUNT_SNAP, {"error": perm_tbl("_phase5b_snapshot")},
                "REVOKE ALL FROM PUBLIC, anon, authenticated.", runs_on="migrated"))
F.append(fx("access-snapshot-service-role-reads", "_phase5b_snapshot",
            "The service role still reads the snapshot table, before and after.",
            OWNER, "service_role", COUNT_SNAP, {"returns": [1]}, "service_role keeps ALL (and bypasses RLS)."))

# ── 6. CI-only functions ────────────────────────────────────────────────────
for fn in ("schema_signature", "audit_function_overloads"):
    F.append(fx(f"access-{fn.replace('_', '-')}-service-role-ok", fn,
                f"CI calls {fn}() with the service key: still allowed.",
                OWNER, "service_role", {"function": fn, "args": {}}, {}, "service_role keeps EXECUTE."))
    for role in ("anon", "authenticated"):
        F.append(fx(f"access-{fn.replace('_', '-')}-{role}-refused", fn,
                    f"After 20270131: as {role}, {fn}() cannot be called.",
                    OWNER, role, {"function": fn, "args": {}}, {"error": perm_fn(fn)},
                    "REVOKE ALL FROM PUBLIC, anon, authenticated.", runs_on="migrated"))
F.append(fx("access-schema-signature-anon-open-today", "schema_signature",
            "HOLE 6 on production today: signed out, schema_signature() lists every column and function.",
            OWNER, "anon", {"function": "schema_signature", "args": {}}, {},
            "EXECUTE granted to anon.", runs_on="captured"))

# ── restore: a backup taken before 20270131 restores after it ───────────────
CP_OLD = [{"id": "CP-OLD", "tenant_id": T, "client_id": "C-1", "amount": 5, "date": "2026-12-01",
           "payment_method": "CASH"}]
F.append(fx("access-restore-pre-migration-backup", "_restore_from",
            "The owner, signed in, restores a backup written before 20270131 (and before the device-id columns): the payments in it come back, the one added since goes. The restore runs as the functions' owner, so the new insert/delete policies do not stand in its way.",
            OWNER, "authenticated",
            [{"function": "harness.stage_backup",
              "args": {"p_tenant": T, "p_strip": {"client_payments": ["device_id"], "supplier_payments": ["device_id"]}}},
             {"function": "harness.insert_row",
              "args": {"p_table": "client_payments", "p_row": CP_ROW}},
             {"function": "harness.apply_restore", "args": {"p_tenant": T}}],
            {"returns": [None, None, None],
             "rows": {"client_payments": [{"match": {"id": "CP-OLD"}, "expect": {"amount": 5}},
                                          {"match": {"id": "CP-NEW"}, "absent": True}],
                      "supplier_payments": [{"match": {"id": "SP-1"}, "expect": {"amount": 7}}]}},
            "restore_apply/_restore_from are SECURITY DEFINER and check the owner; the file has no device_id (stripped).",
            extra_given={"client_payments": CP_OLD, "supplier_payments": SP}))

if __name__ == "__main__":
    for f in F:
        with open(os.path.join(HERE, f["id"] + ".json"), "w") as fh:
            json.dump(f, fh, indent=2)
            fh.write("\n")
    print(f"wrote {len(F)} fixtures")
