#!/usr/bin/env python3
"""Write tests/fixtures/rules/access/access2-*.json: what
supabase/migrations/20270140_close_access_holes_2.sql closes.

Same pattern as make_access_fixtures.py: a "captured" fixture shows the hole
open today, a "migrated" one shows it closed, and fixtures without "runs_on"
show a legitimate caller still works. Needs prod_access_state.sql and
prod_access_state_2.sql loaded after client_roles.sql.

The trigger-function revokes have no fixture of their own: every sale,
purchase, payment, return and void fixture in the suite runs again as
`authenticated` (as-client/) and still fires those triggers.
"""
import json
import os

import make_access_fixtures as m

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = "supabase/migrations/20270140_close_access_holes_2.sql"
T, OWNER, STAFF, OUTSIDER = m.T, m.OWNER, m.STAFF, m.OUTSIDER
NOSHOP = "66666666-6666-4666-8666-666666666666"   # signed in, no users row: no shop

DENIED = {"sqlstate": "P0001", "message": "Access denied"}
DENIED_42501 = {"sqlstate": "42501", "message": "Access denied"}


def fx(*a, **k):
    f = m.fx(*a, **k)
    f["rule_source"] = SRC
    return f


def as_user(call, user):
    return {**call, "as_user": user}


F = []

# ── B. a caller with no shop ────────────────────────────────────────────────
SALE_ARGS = {"p_id": "S-NS", "p_shop_id": None, "p_items": [{"id": "P-SALT", "quantity": 1, "name": "Salt", "rate": 20}],
             "p_total_amount": 20, "p_payment_method": "CASH", "p_payment_status": "PAID", "p_date": "2026-12-06",
             "p_user_id": OWNER, "p_location_id": m.LOC, "p_tenant_id": T}
PROCESS_SALE = {"function": "process_sale", "args": SALE_ARGS}
F.append(fx("access2-noshop-process-sale-open-today", "process_sale",
            "NULL-shop gap on production today: a signed-in account with no shop records a sale in this shop.",
            OWNER, "authenticated", as_user(PROCESS_SALE, NOSHOP),
            {"rows": {"sales": {"count": 1, "rows": [{"match": {"id": "S-NS"}, "expect": {"tenant_id": T}}]}}},
            "p_tenant_id <> current_tenant_id() is NULL when the caller has no shop, so the IF does not fire.",
            runs_on="captured"))
F.append(fx("access2-noshop-process-sale-refused", "process_sale",
            "After 20270140: a signed-in account with no shop cannot record a sale in any shop.",
            OWNER, "authenticated", as_user(PROCESS_SALE, NOSHOP),
            {"error": DENIED, "rows": {"sales": {"count": 0}}},
            "NOT COALESCE(T = NULL, false) is true -> Access denied.", runs_on="migrated"))
F.append(fx("access2-member-process-sale-ok", "process_sale",
            "A staff member still records a sale in their own shop.",
            STAFF, "authenticated", PROCESS_SALE,
            {"rows": {"sales": {"count": 1, "rows": [{"match": {"id": "S-NS"}, "expect": {"tenant_id": T}}]}}},
            "COALESCE(T = T, false) is true; nothing else changed."))
F.append(fx("access2-other-shop-process-sale-refused", "process_sale",
            "Another shop's owner cannot record a sale in this shop, before and after.",
            OUTSIDER, "authenticated", PROCESS_SALE,
            {"error": DENIED, "rows": {"sales": {"count": 0}}}, "T <> OTHER."))

BAL = {"function": "get_account_balances", "args": {"p_tenant_id": T, "p_today": "2026-12-06"}}
F.append(fx("access2-noshop-account-balances-open-today", "get_account_balances",
            "NULL-shop gap on production today: an account with no shop reads this shop's cash balances.",
            OWNER, "authenticated", as_user(BAL, NOSHOP), {}, "Same NULL comparison.", runs_on="captured"))
F.append(fx("access2-noshop-account-balances-refused", "get_account_balances",
            "After 20270140: an account with no shop cannot read any shop's balances.",
            OWNER, "authenticated", as_user(BAL, NOSHOP), {"error": DENIED}, "Unknown shop never matches.",
            runs_on="migrated"))
F.append(fx("access2-member-account-balances-ok", "get_account_balances",
            "The owner still reads their own shop's balances.", OWNER, "authenticated", BAL, {}, "Same shop."))

OWED = {"function": "get_supplier_owed", "args": {"p_tenant_id": T}}
F.append(fx("access2-noshop-supplier-owed-refused", "get_supplier_owed",
            "After 20270140: an account with no shop cannot read what a shop owes suppliers.",
            OWNER, "authenticated", as_user(OWED, NOSHOP), {"error": DENIED}, "Unknown shop never matches.",
            runs_on="migrated"))

# ── complete_appointment ────────────────────────────────────────────────────
APPT = [{"id": "aaaaaaaa-0000-4000-8000-000000000001", "tenant_id": T, "start_at": "2026-12-06T10:00:00+05:30",
         "service_id": "P-SALT", "price": 20, "status": "BOOKED"}]
COMPLETE = {"function": "complete_appointment",
            "args": {"p_appointment_id": APPT[0]["id"], "p_user_id": OWNER}}
F.append(fx("access2-appointment-anon-open-today", "complete_appointment",
            "On production today: signed out, completing any shop's appointment reaches the shop check, which a caller with no shop passes (it then bills it).",
            OWNER, "anon", COMPLETE, {"rows": {"appointments": [{"match": {"id": APPT[0]["id"]}, "expect": {"status": "COMPLETED"}}]}},
            "EXECUTE granted to anon; NOT (false OR NULL) is NULL.", runs_on="captured", extra_given={"appointments": APPT}))
F.append(fx("access2-appointment-anon-refused", "complete_appointment",
            "After 20270140: signed out, complete_appointment cannot be called.",
            OWNER, "anon", COMPLETE, {"error": m.perm_fn("complete_appointment"),
                                      "rows": {"appointments": [{"match": {"id": APPT[0]["id"]}, "expect": {"status": "BOOKED"}}]}},
            "REVOKE ... FROM PUBLIC, anon.", runs_on="migrated", extra_given={"appointments": APPT}))
F.append(fx("access2-appointment-noshop-refused", "complete_appointment",
            "After 20270140: a signed-in account with no shop cannot complete this shop's appointment.",
            OWNER, "authenticated", as_user(COMPLETE, NOSHOP),
            {"error": DENIED, "rows": {"appointments": [{"match": {"id": APPT[0]["id"]}, "expect": {"status": "BOOKED"}}]}},
            "COALESCE(T = NULL, false) is false -> Access denied.", runs_on="migrated", extra_given={"appointments": APPT}))
F.append(fx("access2-appointment-member-ok", "complete_appointment",
            "The owner still completes their own appointment: it is billed and marked completed.",
            OWNER, "authenticated", COMPLETE,
            {"rows": {"appointments": [{"match": {"id": APPT[0]["id"]}, "expect": {"status": "COMPLETED"}}]}},
            "Same shop; process_sale bills it.", extra_given={"appointments": APPT}))

# ── convert_sale_to_invoice ─────────────────────────────────────────────────
SALE = [{"id": "S-INV", "tenant_id": T, "date": "2026-12-06", "totalAmount": 100, "paymentMethod": "CASH",
         "paymentStatus": "PAID", "items": []}]


def convert(user):
    return {"function": "convert_sale_to_invoice",
            "args": {"p_sale_id": "S-INV", "p_user_id": user, "p_gstin": "29ABCDE1234F1Z5"}}


INVOICED = {"invoices": {"count": 1, "rows": [{"match": {"sale_id": "S-INV"}, "expect": {"tenant_id": T}}]}}
NOT_INVOICED = {"invoices": {"count": 0}}
F.append(fx("access2-convert-member-ok", "convert_sale_to_invoice",
            "The owner converts their own sale to a GST invoice with their own user id (web, phone): done.",
            OWNER, "authenticated", convert(OWNER), {"rows": INVOICED}, "p_user_id = auth.uid().",
            extra_given={"sales": SALE}))
F.append(fx("access2-convert-spoofed-user-open-today", "convert_sale_to_invoice",
            "On production today: signed in to another shop, passing this shop owner's id issues an invoice here.",
            OUTSIDER, "authenticated", convert(OWNER), {"rows": INVOICED}, "The shop comes from p_user_id.",
            runs_on="captured", extra_given={"sales": SALE}))
F.append(fx("access2-convert-spoofed-user-refused", "convert_sale_to_invoice",
            "After 20270140: signed in to another shop, passing this shop owner's id is refused.",
            OUTSIDER, "authenticated", convert(OWNER), {"error": DENIED_42501, "rows": NOT_INVOICED},
            "p_user_id IS DISTINCT FROM auth.uid(), not a global admin.", runs_on="migrated",
            extra_given={"sales": SALE}))
F.append(fx("access2-convert-anon-refused", "convert_sale_to_invoice",
            "After 20270140: signed out, convert_sale_to_invoice cannot be called.",
            OWNER, "anon", convert(OWNER), {"error": m.perm_fn("convert_sale_to_invoice"), "rows": NOT_INVOICED},
            "REVOKE ... FROM PUBLIC, anon.", runs_on="migrated", extra_given={"sales": SALE}))

# ── gl_post_*_row ───────────────────────────────────────────────────────────
GL_SALE = [{"id": "S-GL", "tenant_id": T, "date": "2026-12-06", "totalAmount": 50, "paymentMethod": "CASH",
            "paymentStatus": "PAID", "items": [], "totalCogs": 0}]
CALL_GL = {"function": "harness.call_gl_post_sale_row", "args": {"p_sale_id": "S-GL"}}
F.append(fx("access2-gl-post-row-client-open-today", "gl_post_sale_row",
            "On production today: a signed-in client calls gl_post_sale_row directly with a sale row and a journal is posted.",
            OWNER, "authenticated", CALL_GL,
            {"rows": {"gl_journals": {"count": 1, "rows": [{"match": {"reference_id": "S-GL"}, "expect": {"tenant_id": T}}]}}},
            "EXECUTE granted to clients; it posts whatever row it is handed.", runs_on="captured",
            extra_given={"sales": GL_SALE}))
for role in ("authenticated", "anon"):
    F.append(fx(f"access2-gl-post-row-{role}-refused", "gl_post_sale_row",
                f"After 20270140: as {role}, gl_post_sale_row cannot be called directly.",
                OWNER, role, CALL_GL, {"error": m.perm_fn("gl_post_sale_row"), "rows": {"gl_journals": {"count": 0}}},
                "REVOKE ... FROM PUBLIC, anon, authenticated; only the trigger wrappers (owner) call it.",
                runs_on="migrated", extra_given={"sales": GL_SALE}))

# ── grants on helpers ───────────────────────────────────────────────────────
for fn, args in (("log_audit_event", {"p_action": "X", "p_entity_type": "Y", "p_entity_id": "1", "p_summary": "s"}),
                 ("get_cashier_names", {"user_ids": "{" + OWNER + "}"}),
                 ("get_my_tenant_context", {}),
                 ("is_staff", {})):
    F.append(fx(f"access2-{fn.replace('_', '-')}-anon-refused", fn,
                f"After 20270140: signed out, {fn} cannot be called.",
                OWNER, "anon", {"function": fn, "args": args}, {"error": m.perm_fn(fn)},
                "REVOKE ... FROM PUBLIC, anon.", runs_on="migrated"))
    F.append(fx(f"access2-{fn.replace('_', '-')}-member-ok", fn,
                f"A signed-in member still calls {fn}.",
                OWNER, "authenticated", {"function": fn, "args": args}, {}, "authenticated keeps EXECUTE."))
F.append(fx("access2-reconciliation-client-refused", "run_sale_items_reconciliation",
            "After 20270140: a signed-in client cannot run the nightly reconciliation (pg_cron runs it as the owner).",
            OWNER, "authenticated", {"function": "run_sale_items_reconciliation", "args": {}},
            {"error": m.perm_fn("run_sale_items_reconciliation")}, "Service role only.", runs_on="migrated"))
F.append(fx("access2-policy-helper-anon-kept", "current_tenant_id",
            "Kept on purpose: signed out, current_tenant_id() still runs (row policies call it) and returns nothing.",
            OWNER, "anon", {"function": "current_tenant_id", "args": {}}, {"returns": [None]},
            "auth.uid() is NULL, no users row matches."))

# ── C. hard delete on five tables ───────────────────────────────────────────
RET = [{"id": "SR-1", "tenant_id": T}]
RET_ITEM = [{"id": "bbbbbbbb-0000-4000-8000-000000000001", "tenant_id": T, "return_id": "SR-1", "line_no": 1,
             "product_name": "Salt", "quantity": 1, "rate": 20}]
DEL_RI = {"function": "harness.delete_row", "args": {"p_table": "sales_return_items", "p_id": RET_ITEM[0]["id"]}}
GONE = {"sales_return_items": [{"match": {"id": RET_ITEM[0]["id"]}, "absent": True}]}
KEPT = {"sales_return_items": [{"match": {"id": RET_ITEM[0]["id"]}, "expect": {"quantity": 1}}]}
EG = {"sales_returns": RET, "sales_return_items": RET_ITEM}
F.append(fx("access2-return-line-delete-owner-ok", "sales_return_items_tenant_delete",
            "The owner hard-deletes a return line directly: allowed before and after.",
            OWNER, "authenticated", DEL_RI, {"rows": GONE}, "Same shop, owner.", extra_given=EG))
F.append(fx("access2-return-line-delete-staff-open-today", "sales_return_items_tenant_delete",
            "On production today: a staff member hard-deletes a return line directly.",
            STAFF, "authenticated", DEL_RI, {"rows": GONE}, "Shop check only.", runs_on="captured", extra_given=EG))
F.append(fx("access2-return-line-delete-staff-refused", "sales_return_items_tenant_delete",
            "After 20270140: a staff member cannot hard-delete a return line (no app does; returns are reversed by reverse_sales_return).",
            STAFF, "authenticated", DEL_RI,
            {"error": {"message": f"harness.delete_row: no sales_return_items row {RET_ITEM[0]['id']} visible to authenticated"},
             "rows": KEPT}, "is_tenant_admin() false for STAFF.", runs_on="migrated", extra_given=EG))
SUP2 = [{"id": "SUP-2", "tenant_id": T, "name": "Supplier Two", "balance": 0}]
DEL_SUP = {"function": "harness.delete_row", "args": {"p_table": "suppliers", "p_id": "SUP-2"}}
# (No hard-delete fixture for suppliers: a BEFORE DELETE trigger turns a
# supplier DELETE into a soft delete, so the policy cannot be seen from a
# fixture. The same ALTER POLICY is proved on sales_return_items above.)
F.append(fx("access2-supplier-soft-delete-staff-ok", "suppliers.tenant_update",
            "A staff member still soft-deletes a supplier the way the apps do (UPDATE deleted_at).",
            STAFF, "authenticated",
            {"function": "harness.update_row", "args": {"p_table": "suppliers", "p_id": "SUP-2",
                                                        "p_set": {"deleted_at": "2026-12-06T10:00:00+05:30"}}},
            {"rows": {"suppliers": [{"match": {"id": "SUP-2"}, "expect": {"deleted": True}}]}},
            "UPDATE policy unchanged.", extra_given={"suppliers": m.base_given(OWNER)["suppliers"] + SUP2}))

for f in F:
    with open(os.path.join(HERE, f["id"] + ".json"), "w") as fh:
        json.dump(f, fh, indent=2)
        fh.write("\n")
print(f"wrote {len(F)} fixtures")
