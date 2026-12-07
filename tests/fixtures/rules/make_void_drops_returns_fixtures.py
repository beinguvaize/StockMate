#!/usr/bin/env python3
"""Fixtures for 20270167 (a voided bill takes its returns out of the P&L and
the GL). Base: return-07's shop (a bill of 5 Salt at 100, sold at cost 43:
2 @ 8 from B1, 3 @ 9 from B2). Run with
scripts/rules-db/run.sh --migrated tests/fixtures/rules/void/void-2[4-9]*.json"""
import copy
import json
import os

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "void")
BASE_FX = os.path.join(HERE, "returns", "return-07-partial-return-costed-once.json")
T = "11111111-1111-4111-8111-111111111111"
U = "22222222-2222-4222-8222-222222222222"
SRC = "20270167_void_bill_drops_its_returns.sql"
A4000 = "55555555-0000-4000-8000-000000004000"
A5000 = "55555555-0000-4000-8000-000000005000"

BASE = json.load(open(BASE_FX))["given"]


def ret(n, qty, sale="S-R"):
    return {"function": "process_sales_return", "args": {
        "p_id": n, "p_tenant_id": T, "p_sale_id": sale, "p_invoice_id": None, "p_client_id": "C-1",
        "p_client_name": "Client One", "p_items": [{"id": "P-SALT", "name": "Salt", "quantity": qty, "rate": 20}],
        "p_total_amount": 20 * qty, "p_reason": "damaged", "p_date": "2026-12-05"}}


VOID = {"function": "void_sale", "args": {"p_id": "S-R", "p_reason": "wrong bill", "p_user_id": U}}
UNVOID = {"function": "unvoid_sale", "args": {"p_id": "S-R", "p_paid_amount": None, "p_user_id": U}}
PL = {"function": "get_pl_ranged", "args": {"p_tenant_id": T, "p_from": "2026-11-01", "p_to": "2026-12-31"}}


def journal(ref, typ="SALE_RETURN", absent=False):
    e = {"match": {"reference_type": typ, "reference_id": ref}}
    if absent:
        e["absent"] = True
    else:
        e["expect"] = {"reference_type": typ}
    return e


def write(fid, desc, when, rows, derivation, returns, given=None):
    g = copy.deepcopy(BASE)
    for k, v in (given or {}).items():
        g[k] = v
    d = {"id": fid, "rule": "void_drops_returns", "rule_md5": None,
         "rule_source": "supabase/migrations/" + SRC, "runs_on": "migrated",
         "description": desc, "verified_against_sql": True,
         "environment": {"current_tenant_id": T, "is_global_admin": False, "now": "2026-12-05T10:00:00+05:30"},
         "given": g, "when": when,
         "then": {"error": None, "returns": returns, "rows": rows},
         "derivation": derivation}
    with open(os.path.join(OUT, fid + ".json"), "w") as f:
        json.dump(d, f, indent=2, ensure_ascii=False)
        f.write("\n")


# 1. the fault return-15 records, fixed
write("void-24-void-after-return-drops-return-from-pl-and-gl",
      "4 of 5 returned, then the bill is voided: the P&L and the GL drop the return with the bill. "
      "Revenue, cost and returns for the period are all 0, and neither the SALE nor the SALE_RETURN "
      "journal is left.",
      [ret("RET-01", 4), VOID, PL],
      {"gl_journals": [journal("S-R", "SALE", absent=True), journal("RET-01", absent=True)],
       "gl_lines": [{"match": {"account_id": A5000}, "absent": True}],
       "sales_returns": [{"match": {"id": "RET-01"}, "expect": {"cost_reversed": 0}}]},
      "Before 20270167 (return-15-RECORDED): get_pl_ranged skipped the voided bill but kept its return, "
      "cogs -35 and returns 80, and the SALE_RETURN journal stayed. Now the return's bill is voided "
      "(sale_void_for_books), so the returns CTE skips it and void_sale's UPDATE re-posts the return "
      "through gl_post_sales_return_row, which drops its journal.",
      [None, None, {"revenue_net": 0, "cogs": 0, "returns_total": 0, "gross_profit": 0}])

# 2. unvoid puts the return back
write("void-25-unvoid-puts-the-return-back",
      "4 returned, voided, then unvoided: the return comes back into the P&L and the GL with the bill. "
      "Same figures as void-14 (cost 43 - 35 = 8, returns 80), and the SALE_RETURN journal is posted again.",
      [ret("RET-01", 4), VOID, UNVOID, PL],
      {"gl_journals": [journal("S-R", "SALE"), journal("RET-01")],
       "gl_lines": [{"match": {"account_id": A5000, "credit": 35}, "expect": {"debit": 0}}]},
      "unvoid_sale clears voided_at; gl_post_sales sees the bill move back to counted and re-posts "
      "RET-01: Dr 4000 80, Cr 1100 80, Dr 1200 35, Cr 5000 35 (4 x 8.75 on the return line).",
      [None, None, None, {"revenue_net": 20, "cogs": 8, "returns_total": 80}])

# 3. control: a return on a bill that stays counted is untouched
write("void-26-return-on-a-counted-bill-unchanged",
      "Control: 4 returned and the bill is not voided. The P&L and the GL hold the return exactly as "
      "before 20270167.",
      [ret("RET-01", 4), PL],
      {"gl_journals": [journal("RET-01")],
       "gl_lines": [{"match": {"account_id": A5000, "credit": 35}, "expect": {"debit": 0}}]},
      "As return-07: revenue 100 - 80 = 20, cost 43 - 35 = 8.",
      [None, {"revenue_net": 20, "cogs": 8, "returns_total": 80}])

# 4. a return with no bill stays in, whatever else is voided
write("void-27-return-with-no-bill-stays-when-another-bill-is-voided",
      "A credit note with no bill (sale_id null) is never dropped: voiding a different bill leaves "
      "it in the P&L and the GL.",
      [ret("RET-NB", 1, sale=None), VOID, PL],
      {"gl_journals": [journal("S-R", "SALE", absent=True), journal("RET-NB")]},
      "The bill S-R is voided (out). RET-NB has no bill, so sale_void_for_books is never asked: "
      "returns 20 stays, revenue -20. Its line carries no cost (no bill to cost it from).",
      [None, None, {"returns_total": 20, "revenue_net": -20}])

if __name__ == "__main__":
    pass
