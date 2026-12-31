"""For replay.sh: the functions that the night of 20270262 patches and the copy of 5 Dec 2026 does
not have, as production had them before that night. Printed as SQL for the throwaway database.
The night's migrations check the md5 of each, so a wrong text here stops them."""
import os
import re

HERE = os.path.dirname(os.path.abspath(__file__))
SUPABASE = os.path.join(HERE, "..", "..", "supabase")


def read(*path):
    return open(os.path.join(*path), encoding="utf-8").read()


def made_by(file, name):
    """The function as that migration makes it, with the shop check 20270141 gave it."""
    sql = read(SUPABASE, "migrations", file)
    sql = re.search(r"CREATE OR REPLACE FUNCTION (public\.)?" + name + r"\s*\(.*?AS (\$\w*\$).*?\2[^;]*;", sql, re.S).group(0)
    return sql.replace("IF p_tenant_id <> public.current_tenant_id() AND",
                       "IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND")


CLOSED = ("complete_production_order", "set_production_order_qty", "transfer_inventory_atomic")
print("SET check_function_bodies = off;")
print(read(SUPABASE, "tests", "transfer_resend_guard_body.sql"))
print(read(SUPABASE, "tests", "same_document_waits_bodies.sql"))
print(made_by("20260722_guard_client_facing_definer_rpcs.sql", "complete_production_order"))
print("ALTER FUNCTION public.complete_production_order SET search_path = public;")
print(made_by("20261128_set_production_order_qty.sql", "set_production_order_qty"))
print(made_by("20260722_recost_refreshes_product_cost.sql", "recost_purchase_batches"))
print(read(HERE, "as_captured", "reconcile_vehicle_route.sql") + ";")
for name in CLOSED:
    print(f"REVOKE ALL ON FUNCTION public.{name} FROM PUBLIC, anon;")
    print(f"GRANT EXECUTE ON FUNCTION public.{name} TO authenticated, service_role;")
