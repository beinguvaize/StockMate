#!/usr/bin/env python3
"""Fixtures for 20270161 (void brings back only what was not already
returned). Base: return-07's shop (a bill of 5 Salt sold at 43: 2 @ 8 from
B1, 3 @ 9 from B2; 10 left in the warehouse). Run with
scripts/rules-db/run.sh --migrated tests/fixtures/rules/void/*.json"""
import copy
import json
import os

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "void")
BASE_FX = os.path.join(HERE, "returns", "return-07-partial-return-costed-once.json")
T = "11111111-1111-4111-8111-111111111111"
U = "22222222-2222-4222-8222-222222222222"
W = "33333333-3333-4333-8333-333333333333"      # Main Warehouse (oldest)
VAN = "33333333-3333-4333-8333-3333333333aa"
B1 = "44444444-0000-4000-8000-000000000001"     # Salt 11-01 @ 8
B2 = "44444444-0000-4000-8000-000000000002"     # Salt 11-10 @ 9
B3 = "44444444-0000-4000-8000-000000000003"     # Sugar 11-05 @ 5
SRC = "20270161_void_restores_only_unreturned.sql"
REFUSED = "This bill is voided. Unvoid it first, then record or undo its return."

BASE = json.load(open(BASE_FX))["given"]


def ret(n, qty, pid="P-SALT", name="Salt", sale="S-R"):
    return {"function": "process_sales_return", "args": {
        "p_id": n, "p_tenant_id": T, "p_sale_id": sale, "p_invoice_id": None, "p_client_id": "C-1",
        "p_client_name": "Client One", "p_items": [{"id": pid, "name": name, "quantity": qty, "rate": 20}],
        "p_total_amount": 20 * qty, "p_reason": "damaged", "p_date": "2026-12-05"}}


VOID = {"function": "void_sale", "args": {"p_id": "S-R", "p_reason": "wrong bill", "p_user_id": U}}
UNVOID = {"function": "unvoid_sale", "args": {"p_id": "S-R", "p_paid_amount": None, "p_user_id": U}}
REVERSE = {"function": "reverse_sales_return", "args": {"p_return_id": "RET-01", "p_tenant_id": T}}
PL = {"function": "get_pl_ranged", "args": {"p_tenant_id": T, "p_from": "2026-11-01", "p_to": "2026-12-31"}}


def bal(qty, loc=W, pid="P-SALT"):
    return {"match": {"product_id": pid, "location_id": loc}, "expect": {"quantity": qty}}


def batch(bid, qty):
    return {"match": {"id": bid}, "expect": {"qty_remaining": qty}}


def mv(pid, typ, qty, reason):
    return {"match": {"product_id": pid, "reason": reason}, "expect": {"type": typ, "quantity": qty}}


def no_mv(pid, reason):
    return {"match": {"product_id": pid, "reason": reason}, "absent": True}


RET_REASON = "Sales return: S-R (original cost restored)"
VOID_REASON = "Void sale: S-R (wrong bill)"
UNVOID_REASON = "Unvoid sale: S-R"


def write(fid, desc, when, rows, derivation, given=None, returns=None, error=None, runs_on="migrated"):
    g = copy.deepcopy(BASE)
    for k, v in (given or {}).items():
        g[k] = v
    d = {"id": fid, "rule": "void_after_return", "rule_md5": None,
         "rule_source": "supabase/migrations/" + SRC, "runs_on": runs_on,
         "description": desc, "verified_against_sql": True,
         "environment": {"current_tenant_id": T, "is_global_admin": False, "now": "2026-12-05T10:00:00+05:30"},
         "given": g, "when": when,
         "then": {"error": error, "returns": returns if returns is not None else [None] * len(when), "rows": rows},
         "derivation": derivation}
    if error is not None:
        d["then"]["returns"] = None
    with open(os.path.join(OUT, fid + ".json"), "w") as f:
        json.dump(d, f, indent=2, ensure_ascii=False)
        f.write("\n")


# 1. partial return, then void
write("void-12-partial-return-then-void",
      "4 of 5 units returned, then the bill is voided: the void brings back only the 1 unit still out. "
      "Stock ends where it was before the sale (15), the batches hold all 12 again, and the bill keeps "
      "the 43 it was sold at.",
      [ret("RET-01", 4), VOID],
      {"inventory_balances": [bal(15)],
       "products": [{"match": {"id": "P-SALT"}, "expect": {"stock": 15}}],
       "product_batches": [batch(B1, 2), batch(B2, 10)],
       "sale_batch_consumption": [{"match": {"sale_id": "S-R"}, "absent": True}],
       "sales": [{"match": {"id": "S-R"}, "expect": {"totalCogs": 43, "voided": True, "status": "VOIDED"}}],
       "sales_returns": [{"match": {"id": "RET-01"}, "expect": {"cost_reversed": 0}}],
       "movement_log": {"count": 2, "rows": [mv("P-SALT", "IN", 4, RET_REASON), mv("P-SALT", "IN", 1, VOID_REASON)]}},
      "Return as return-07: balance 14, B1 1, B2 10, consumption B1 1. void_sale puts the consumption back "
      "(B1 2) and, per line, the units sold less the units returned: 5 - 4 = 1, balance 15. "
      "Before 20270161 it added all 5 (19; return-15-RECORDED).")

# 2. full return, then void
write("void-13-full-return-then-void",
      "All 5 units returned, then the bill is voided: nothing is still out, so the void moves no stock "
      "and writes no movement.",
      [ret("RET-01", 5), VOID],
      {"inventory_balances": [bal(15)],
       "product_batches": [batch(B1, 2), batch(B2, 10)],
       "sale_batch_consumption": [{"match": {"sale_id": "S-R"}, "absent": True}],
       "sales": [{"match": {"id": "S-R"}, "expect": {"totalCogs": 43, "voided": True}}],
       "movement_log": {"count": 1, "rows": [mv("P-SALT", "IN", 5, RET_REASON), no_mv("P-SALT", VOID_REASON)]}},
      "The return gives back B2 3 and B1 2 (balance 15, no consumption left, line cost 43 / 5 = 8.6). "
      "void_sale: 5 - 5 = 0 to bring back. Before 20270161: balance 20.")

# 3. void then unvoid after a partial return
write("void-14-unvoid-after-partial-return-retakes-only-unreturned",
      "4 returned, voided, then unvoided: the unvoid takes again only the 1 unit the void gave back. "
      "The bill's cost is that unit (8) plus the 35 the return carries, so the P&L shows 43 - 35 = 8, "
      "as before the void.",
      [ret("RET-01", 4), VOID, UNVOID, PL],
      {"inventory_balances": [bal(14)],
       "product_batches": [batch(B1, 1), batch(B2, 10)],
       "sale_batch_consumption": {"count": 1, "rows": [
           {"match": {"sale_id": "S-R", "batch_id": B1}, "expect": {"qty_taken": 1, "unit_cost": 8}}]},
       "sales": [{"match": {"id": "S-R"}, "expect": {"totalCogs": 43, "voided": False, "status": None}}],
       "movement_log": {"count": 3, "rows": [mv("P-SALT", "IN", 4, RET_REASON), mv("P-SALT", "IN", 1, VOID_REASON),
                                             mv("P-SALT", "OUT", 1, UNVOID_REASON)]}},
      "After the void: balance 15, B1 2, B2 10. unvoid_sale: 5 - 4 = 1 unit, FIFO takes B1 (received "
      "11-01) 1 @ 8; balance 14. totalCogs = 8 taken + 4 x 8.75 on the return line = 43. "
      "get_pl_ranged: 43 - 35 = 8.",
      returns=[None, None, None, {"cogs": 8, "returns_total": 80}])

# 4. void then unvoid after a full return
write("void-15-unvoid-after-full-return-takes-nothing",
      "All 5 returned, voided, then unvoided: nothing was given back, so nothing is taken. The bill's "
      "cost is the 43 the return carries; the P&L nets it to 0.",
      [ret("RET-01", 5), VOID, UNVOID, PL],
      {"inventory_balances": [bal(15)],
       "product_batches": [batch(B1, 2), batch(B2, 10)],
       "sale_batch_consumption": [{"match": {"sale_id": "S-R"}, "absent": True}],
       "sales": [{"match": {"id": "S-R"}, "expect": {"totalCogs": 43, "voided": False}}],
       "movement_log": {"count": 1, "rows": [no_mv("P-SALT", UNVOID_REASON)]}},
      "unvoid_sale: 5 - 5 = 0 units. totalCogs = 0 + 5 x 8.6 = 43; get_pl_ranged 43 - 43 = 0.",
      returns=[None, None, None, {"cogs": 0, "returns_total": 100}])

# 5. return reversed, then void
write("void-16-return-reversed-then-void-restores-all",
      "A return is undone, then the bill is voided: no return stands, so the void brings back all 5, "
      "exactly as a bill that was never returned.",
      [ret("RET-01", 4), REVERSE, VOID],
      {"inventory_balances": [bal(15)],
       "product_batches": [batch(B1, 2), batch(B2, 10)],
       "sale_batch_consumption": [{"match": {"sale_id": "S-R"}, "absent": True}],
       "sales_returns": [{"match": {"id": "RET-01"}, "absent": True}],
       "movement_log": {"count": 3, "rows": [mv("P-SALT", "IN", 5, VOID_REASON)]}},
      "Return: balance 14. Reverse (20270114): balance 10, B2 7, B1 0, consumption B2 3 + B1 1 + B1 1. "
      "Void: B1 2, B2 10, balance 10 + 5 = 15.")

# 6. multi-location: a van sale, returned to the warehouse
van_given = {
    "inventory_locations": BASE["inventory_locations"] + [
        {"id": VAN, "tenant_id": T, "name": "Van", "type": "VEHICLE", "reference_id": "VAN-1",
         "created_at": "2026-02-01T00:00:00Z"}],
    "inventory_balances": [{"location_id": W, "product_id": "P-SALT", "tenant_id": T, "quantity": 10},
                           {"location_id": VAN, "product_id": "P-SALT", "tenant_id": T, "quantity": 7}],
    "product_batches": [{"id": B1, "tenant_id": T, "product_id": "P-SALT", "purchase_id": None,
                         "received_date": "2026-11-01", "unit_cost": 8, "qty_received": 20, "qty_remaining": 17,
                         "expiry_date": None, "created_at": "2026-11-01T09:00:00Z"}],
    "products": [dict(BASE["products"][0], stock=17)],
    "sales": [dict(BASE["sales"][0], location_id=VAN, totalCogs=24, totalAmount=60,
                   items=[{"id": "P-SALT", "name": "Salt", "quantity": 3, "rate": 20}])],
    "sale_items": [dict(BASE["sale_items"][0], quantity=3)],
    "sale_batch_consumption": [{"tenant_id": T, "sale_id": "S-R", "product_id": "P-SALT", "batch_id": B1,
                                "qty_taken": 3, "unit_cost": 8, "created_at": "2026-11-20T10:00:00Z"}],
}
write("void-17-van-sale-partial-return-then-void",
      "3 sold from the van, 2 returned (they go to the warehouse, as every return does), then voided: "
      "the void puts the 1 unit still out back in the van. Van 8, warehouse 12: 20 in all, as before the sale.",
      [ret("RET-01", 2), VOID],
      {"inventory_balances": [bal(12, W), bal(8, VAN)],
       "products": [{"match": {"id": "P-SALT"}, "expect": {"stock": 20}}],
       "product_batches": [batch(B1, 20)],
       "sale_batch_consumption": [{"match": {"sale_id": "S-R"}, "absent": True}],
       "movement_log": {"count": 2, "rows": [mv("P-SALT", "IN", 1, VOID_REASON)]}},
      "Return: B1 17 + 2 = 19, consumption 1, warehouse 12. Void: B1 20; van 7 + (3 - 2) = 8.",
      given=van_given)

# 7. FIFO batches, two products, the returned product on two lines
two_given = {
    "products": BASE["products"] + [{"id": "P-SUGAR", "tenant_id": T, "name": "Sugar", "costPrice": 5,
                                     "stock": 6, "product_type": "STANDARD"}],
    "inventory_balances": BASE["inventory_balances"] + [
        {"location_id": W, "product_id": "P-SUGAR", "tenant_id": T, "quantity": 6}],
    "product_batches": BASE["product_batches"] + [
        {"id": B3, "tenant_id": T, "product_id": "P-SUGAR", "purchase_id": None, "received_date": "2026-11-05",
         "unit_cost": 5, "qty_received": 10, "qty_remaining": 6, "expiry_date": None,
         "created_at": "2026-11-05T09:00:00Z"}],
    "sales": [dict(BASE["sales"][0], totalCogs=63, totalAmount=180,
                   items=[{"id": "P-SALT", "name": "Salt", "quantity": 3, "rate": 20},
                          {"id": "P-SUGAR", "name": "Sugar", "quantity": 4, "rate": 20},
                          {"id": "P-SALT", "name": "Salt", "quantity": 2, "rate": 20}])],
    "sale_items": [dict(BASE["sale_items"][0], line_no=1, quantity=3),
                   dict(BASE["sale_items"][0], line_no=2, product_id="P-SUGAR", product_name="Sugar", quantity=4),
                   dict(BASE["sale_items"][0], line_no=3, quantity=2)],
    "sale_batch_consumption": BASE["sale_batch_consumption"] + [
        {"tenant_id": T, "sale_id": "S-R", "product_id": "P-SUGAR", "batch_id": B3, "qty_taken": 4,
         "unit_cost": 5, "created_at": "2026-11-20T10:00:02Z"}],
}
write("void-18-two-products-batches-back-only-unreturned",
      "A bill of Salt 3 + Sugar 4 + Salt 2; 4 Salt returned, then voided. Every batch gets back exactly "
      "what is still out (Salt B1 +1, Sugar B3 +4); stock: Salt 1 more (the first Salt line is fully "
      "returned, the second has 1 left), Sugar 4 more.",
      [ret("RET-01", 4), VOID],
      {"inventory_balances": [bal(15), bal(10, pid="P-SUGAR")],
       "product_batches": [batch(B1, 2), batch(B2, 10), batch(B3, 10)],
       "sale_batch_consumption": [{"match": {"sale_id": "S-R"}, "absent": True}],
       "sales": [{"match": {"id": "S-R"}, "expect": {"totalCogs": 63}}],
       "movement_log": {"count": 3, "rows": [mv("P-SUGAR", "IN", 4, VOID_REASON), mv("P-SALT", "IN", 1, VOID_REASON)]}},
      "Return: Salt B2 +3, B1 +1 (balance 14). Void: consumption left B1 1 + B3 4 go back. The 4 returned "
      "Salt are set against the Salt lines in line order: line 1 (3) is fully returned (no movement), "
      "line 3 (2) has 1 returned, 1 back.",
      given=two_given)

# 8. another bill's return does not count; no return = unchanged
write("void-19-another-bills-return-does-not-count",
      "The bill has no return (another bill of the same product does): the void brings back all 5, "
      "exactly as before 20270161.",
      [VOID],
      {"inventory_balances": [bal(15)],
       "product_batches": [batch(B1, 2), batch(B2, 10)],
       "sale_batch_consumption": [{"match": {"sale_id": "S-R"}, "absent": True}],
       "movement_log": {"count": 1, "rows": [mv("P-SALT", "IN", 5, VOID_REASON)]}},
      "Only returns whose sale_id is this bill count. 10 + 5 = 15; consumption back: B1 2, B2 10.",
      given={"sales": BASE["sales"] + [dict(BASE["sales"][0], id="S-X", totalCogs=0, items=[])],
             "sales_returns": [{"id": "RET-X", "tenant_id": T, "sale_id": "S-X", "client_id": "C-1",
                                "client_name": "Client One", "items": [{"id": "P-SALT", "name": "Salt", "quantity": 4, "rate": 20}],
                                "total_amount": 80, "reason": "damaged", "date": "2026-12-01", "cost_reversed": 0}],
             "sales_return_items": [{"tenant_id": T, "return_id": "RET-X", "line_no": 1, "product_id": "P-SALT",
                                     "product_name": "Salt", "quantity": 4, "rate": 20, "cost_price": 9}]},
      runs_on="both")

# 9. a return on a voided bill is refused
write("void-20-return-on-voided-bill-refused",
      "A return recorded against a bill already voided is refused (the void brought every unit back, "
      "so the return would bring them back a second time).",
      [VOID, ret("RET-01", 4)],
      {"inventory_balances": [bal(15)],
       "sales_returns": [{"match": {"id": "RET-01"}, "absent": True}]},
      "void_sale: balance 15. process_sales_return: the bill is voided, refused before anything is written.",
      error={"sqlstate": "P0001", "message": REFUSED})

# 10. undoing a return on a voided bill is refused
write("void-21-reverse-return-on-voided-bill-refused",
      "Undoing a return on a voided bill is refused: the void did not bring those units back, so "
      "taking them out again would leave them gone.",
      [ret("RET-01", 4), VOID, REVERSE],
      {"inventory_balances": [bal(15)],
       "sales_returns": [{"match": {"id": "RET-01"}, "expect": {"cost_reversed": 0}}]},
      "Return then void: balance 15. reverse_sales_return: the bill is voided, refused.",
      error={"sqlstate": "P0001", "message": REFUSED})

# 11. a resend of a return already recorded is still a quiet no-op
write("void-22-resent-return-on-voided-bill-is-a-no-op",
      "The outbox resends a return already recorded, after the bill was voided: the replay guard answers "
      "first, so nothing moves and nothing is refused.",
      [ret("RET-01", 4), VOID, ret("RET-01", 4)],
      {"inventory_balances": [bal(15)],
       "sales_returns": {"count": 1, "rows": [{"match": {"id": "RET-01"}, "expect": {"total_amount": 80}}]},
       "movement_log": {"count": 2}},
      "The replay guard (same return id) returns before the voided-bill refusal.")

# 12. an old return with no line rows: its items list counts
write("void-23-return-without-line-rows-counts-its-items",
      "An old return whose line rows were never written (only its items list): the void still sets its "
      "4 units against the bill and brings back 1.",
      [VOID],
      {"inventory_balances": [bal(15)],
       "product_batches": [batch(B1, 2), batch(B2, 10)],
       "movement_log": {"count": 1, "rows": [mv("P-SALT", "IN", 1, VOID_REASON)]}},
      "Given: the state after an old return of 4 (balance 14, B1 1, B2 10, consumption B1 1, totalCogs "
      "lowered to 8). No sales_return_items rows, so its items JSON is read: 5 - 4 = 1.",
      given={"inventory_balances": [dict(BASE["inventory_balances"][0], quantity=14)],
             "product_batches": [dict(BASE["product_batches"][0], qty_remaining=1),
                                 dict(BASE["product_batches"][1], qty_remaining=10)],
             "sales": [dict(BASE["sales"][0], totalCogs=8)],
             "sale_batch_consumption": [dict(BASE["sale_batch_consumption"][0], qty_taken=1)],
             "sales_returns": [{"id": "RET-OLD", "tenant_id": T, "sale_id": "S-R", "client_id": "C-1",
                                "client_name": "Client One",
                                "items": [{"id": "P-SALT", "name": "Salt", "quantity": 4, "rate": 20}],
                                "total_amount": 80, "reason": "damaged", "date": "2026-12-01", "cost_reversed": 35,
                                "batch_restores": [{"batch_id": B2, "product_id": "P-SALT", "qty": 3, "unit_cost": 9},
                                                   {"batch_id": B1, "product_id": "P-SALT", "qty": 1, "unit_cost": 8}]}]})
print("written")
