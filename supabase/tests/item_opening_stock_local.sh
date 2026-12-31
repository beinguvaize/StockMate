#!/bin/sh
# 20270310 (an item added with stock opens its stock row) on a throwaway copy of production's
# functions, built by scripts/rules-db/replay.sh. Never on Supabase.
#
#   1. the fault: stock 10, add 5 gives 5; stock 10, sell 2 gives 0
#   2. after it, the same item: 15 and 8, with a batch at the cost price; the same rows as the
#      web's bulk_add_products makes
#   3. no cost price: stock and no batch, as the web's import; stock 0, a service: nothing
#   4. no double: bulk_add_products, the import, the same item sent twice, a script's own rows
#   5. stands aside in a restore; a refusal leaves no item and says why; another shop's
#   6. apps cannot call it, no other function or row changed, run twice, check file, undone
#
#   supabase/tests/item_opening_stock_local.sh [port, default 54381]
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/../.." && pwd)
PORT=${1:-54381}
DIR=$(mktemp -d "${TMPDIR:-/tmp}/openstock.XXXXXX"); export RULES_DB_DIR="$DIR/db"
cleanup() { sh "$ROOT/scripts/rules-db/replay.sh" stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM
sh "$ROOT/scripts/rules-db/replay.sh" "$PORT" >/dev/null
q() { /Applications/Postgres.app/Contents/Versions/17/bin/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d rules "$@"; }
die() { echo "FAIL $*" >&2; exit 1; }
M="$ROOT/supabase/migrations/20270310_item_added_with_stock_opens_its_balance.sql"
UNDO="$HERE/item_opening_stock_undo.sql"
q -1 -f "$UNDO" 2>/dev/null   # the copy has every migration in it; back to the day before this one
# the web's add, and the chart of accounts of a new shop, which the copy does not have
sed -n '/^CREATE OR REPLACE FUNCTION public\.bulk_add_products/,/^\$function\$;/p' "$ROOT/supabase/migrations/20261128_b_bulk_add_products.sql" > "$DIR/bulk.sql"
[ -s "$DIR/bulk.sql" ] || die "bulk_add_products not found in 20261128_b"
{ cat "$HERE/prod_bodies_20261206/gl/seed_tenant_chart_of_accounts.def.sql"; echo ';'
  echo 'CREATE TRIGGER trg_seed_chart_of_accounts AFTER INSERT ON public.tenants FOR EACH ROW EXECUTE FUNCTION public.seed_tenant_chart_of_accounts();'; } > "$DIR/chart.sql"
q -f "$DIR/bulk.sql"; q -f "$DIR/chart.sql"

q <<'SQL'
SET client_min_messages = warning;
CREATE SCHEMA t;
CREATE FUNCTION t.id(n text) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT md5('shop ' || n)::uuid $$;
CREATE FUNCTION t.shop(n text) RETURNS void LANGUAGE sql AS $$
  INSERT INTO public.tenants (id, name, plan, status) VALUES (t.id(n), n, 'FREE', 'TRIAL');
  INSERT INTO public.users (id, tenant_id, roles) VALUES (t.id('owner ' || n)::text, t.id(n), '{OWNER}'); $$;
CREATE FUNCTION t.as_owner(n text) RETURNS void LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claim.sub', t.id('owner ' || n)::text, true), set_config('request.jwt.claims', jsonb_build_object('sub', t.id('owner ' || n), 'role', 'authenticated')::text, true); $$;
-- what each app does with a first item: the web's add, a purchase, a sale
CREATE FUNCTION t.add_item(n text, p text, q numeric) RETURNS text LANGUAGE plpgsql AS $$ DECLARE r jsonb; BEGIN
  PERFORM t.as_owner(n);
  r := public.bulk_add_products(t.id(n), gen_random_uuid()::text, jsonb_build_array(jsonb_build_object('id', p, 'name', p, 'sellingPrice', 20, 'costPrice', 3, 'stock', q)));
  RETURN r::text; END $$;
CREATE FUNCTION t.buy(n text, p text, q numeric) RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.as_owner(n);
  PERFORM public.process_purchase(p_id => 'P' || gen_random_uuid(), p_product_id => p, p_quantity => q, p_total_amount => q * 3, p_supplier_id => NULL, p_payment_type => 'CREDIT', p_date => '2026-12-30',
    p_notes => NULL, p_user_id => t.id('owner ' || n)::text, p_tenant_id => t.id(n)); END $$;
CREATE FUNCTION t.sell(n text, p text, q numeric) RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.as_owner(n);
  PERFORM public.process_sale('S' || gen_random_uuid(), p_items => jsonb_build_array(jsonb_build_object('id', p, 'quantity', q, 'name', p, 'price', 20)), p_total_amount => q * 20, p_date => '2026-12-30',
    p_user_id => t.id('owner ' || n), p_tenant_id => t.id(n)); END $$;
CREATE FUNCTION t.places(n text) RETURNS text LANGUAGE sql AS $$ SELECT COALESCE(string_agg(concat_ws(' ', name, type, reference_id, deleted_at IS NOT NULL), ', ' ORDER BY created_at), 'none') FROM public.inventory_locations WHERE tenant_id = t.id(n) $$;
CREATE FUNCTION t.stock(p text) RETURNS text LANGUAGE sql AS $$ SELECT concat_ws(' ', trim_scale(stock), (SELECT COALESCE(sum(quantity), 0) FROM public.inventory_balances WHERE product_id = p), (SELECT trim_scale(COALESCE(sum(qty_remaining), 0)) FROM public.product_batches WHERE product_id = p)) FROM public.products WHERE id = p $$;
CREATE FUNCTION t.want(what text, got text, expected text) RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  IF got IS DISTINCT FROM expected THEN RAISE EXCEPTION E'FAIL %\ngot:      %\nexpected: %', what, got, expected; END IF; END $$;
-- one figure read after what stands before it in the same statement
CREATE FUNCTION t.now_(q text) RETURNS text LANGUAGE plpgsql AS $$ DECLARE x text; BEGIN EXECUTE q INTO x; RETURN x; END $$;

-- the phone's Add item: a plain insert, by the app's own role
CREATE FUNCTION t.phone(n text, p text, q numeric, c numeric, k text DEFAULT 'STANDARD') RETURNS text LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.as_owner(n);
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice", stock, product_type) VALUES (p, t.id(n), p, c, 20, q, k)
    ON CONFLICT (id) DO UPDATE SET name = EXCLUDED.name, stock = EXCLUDED.stock;
  RETURN 'saved'; END $$;
-- the same, for one that is refused (apart: a sub-transaction writes the movement twice)
CREATE FUNCTION t.refused(n text, p text, q numeric, c numeric) RETURNS text LANGUAGE plpgsql AS $$ BEGIN RETURN t.phone(n, p, q, c);
EXCEPTION WHEN OTHERS THEN RETURN SQLSTATE || ' ' || SQLERRM; END $$;
CREATE FUNCTION t.plus(n text, p text, q numeric) RETURNS void LANGUAGE plpgsql AS $$ BEGIN PERFORM t.as_owner(n);
  PERFORM public.adjust_inventory_atomic(p, NULL, q, 'Manual adjustment', 'u', t.id(n), p_consume_batches => true); END $$;
-- all an item left behind, without ids and times
CREATE FUNCTION t.left_(p text) RETURNS text LANGUAGE sql AS $$ SELECT concat_ws(' ; ', t.stock(p),
  (SELECT string_agg(concat_ws(' ', trim_scale(unit_cost), trim_scale(qty_received), trim_scale(qty_remaining), origin, cost_basis, received_date = CURRENT_DATE), ', ') FROM public.product_batches WHERE product_id = p),
  (SELECT string_agg(concat_ws(' ', type, trim_scale(quantity)), ', ') FROM public.movement_log WHERE product_id = p),
  (SELECT trim_scale("costPrice") FROM public.products WHERE id = p)) $$;

-- ── 1. the fault ──
SELECT t.shop('s');  INSERT INTO public.inventory_locations (tenant_id, name, type) VALUES (t.id('s'), 'Main Warehouse', 'WAREHOUSE');
SELECT t.want('1. added with 10', t.phone('s', 'old a', 10, 3) || ' ' || t.now_($$SELECT t.stock('old a')$$), 'saved 10 0 0');
SELECT t.plus('s', 'old a', 5);  SELECT t.want('1. and 5 more', t.stock('old a'), '5 5 5');
SELECT t.phone('s', 'old b', 10, 3);  SELECT t.sell('s', 'old b', 2);  SELECT t.want('1. 2 sold', t.stock('old b'), '0 0 0');
SELECT t.phone('s', 'old c', 10, 3);
SQL
echo "ok 1  before: 10 in stock and 5 more is 5; 10 in stock and 2 sold is 0"

ALLROWS="SELECT md5(string_agg(x, '')) FROM (SELECT p::text x FROM public.products p UNION ALL SELECT b::text FROM public.inventory_balances b UNION ALL SELECT c::text FROM public.product_batches c ORDER BY 1) z"
FN="SELECT md5(string_agg(proname || md5(prosrc), '' ORDER BY proname, oid)) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname <> 'open_item_stock'"
R0=$(q -c "$ALLROWS"); F0=$(q -c "$FN"); C0=$(q -f "$HERE/item_opening_stock_check.sql")
q -1 -f "$M" 2>/dev/null
[ "$(q -c "$ALLROWS")" = "$R0" ] || die "2. a row changed"
[ "$(q -c "$FN")" = "$F0" ] || die "2. another function changed"

q <<'SQL'
SELECT t.want('2. added with 10', t.phone('s', 'a', 10, 3) || ' ' || t.now_($$SELECT t.left_('a')$$), 'saved 10 10 10 ; 3 10 10 ADJUSTMENT ESTIMATED t ; IN 10 ; 3');
SELECT t.add_item('s', 'web', 10);
SELECT t.want('2. as the web adds it', t.left_('a'), t.left_('web'));
SELECT t.plus('s', 'a', 5);  SELECT t.want('2. and 5 more', t.stock('a'), '15 15 15');
SELECT t.phone('s', 'b', 10, 3);  SELECT t.sell('s', 'b', 2);  SELECT t.want('2. 2 sold', t.stock('b'), '8 8 8');
SELECT t.sell('s', 'web', 2);
SELECT t.want('2. the cost of that sale, as for the web''s item', (SELECT string_agg(DISTINCT trim_scale("totalCogs")::text, ' ') FROM public.sales s WHERE items::text ~ '"(b|web)"'), '6');
SELECT t.want('2. a part unit', t.phone('s', 'kg', 2.375, 3.3333) || ' ' || t.now_($$SELECT t.stock('kg')$$), 'saved 2.375 2.375 2.375');
SQL
echo "ok 2  after: 15 and 8, the same rows and the same cost of the sale as the web's add"

q <<'SQL'
SELECT t.phone('s', 'nocost', 10, 0);  SELECT t.phone('s', 'nullcost', 10, NULL);
SELECT t.want('3. no cost price', t.stock('nocost') || ' / ' || t.stock('nullcost'), '10 10 0 / 10 10 0');
-- the import: the item, then its stock
SELECT t.phone('s', 'import', 0, 0);  SELECT t.plus('s', 'import', 10);
SELECT t.want('3. as the import has it', t.left_('nocost'), t.left_('import'));
SELECT t.sell('s', 'nocost', 2);  SELECT t.sell('s', 'import', 2);
SELECT t.want('3. sold: 8 left, no cost', t.stock('nocost') || ' ' || (SELECT string_agg(DISTINCT COALESCE(trim_scale("totalCogs")::text, 'none'), ' ') FROM public.sales WHERE items::text ~ '"(nocost|import)"'), '8 8 0 0');
SELECT t.phone('s', 'zero', 0, 3);  SELECT t.phone('s', 'svc', 10, 3, 'SERVICE');  SELECT t.phone('s', 'less', -4, 3);
SELECT t.want('3. nothing to open', (SELECT count(*)::text FROM public.inventory_balances WHERE product_id IN ('zero', 'svc', 'less')), '0');
SQL
echo "ok 3  no cost price: stock and no batch, as the import; stock 0, below 0 and a service: nothing"

q <<'SQL'
SELECT t.want('4. the web', t.left_('web'), '8 8 8 ; 3 10 8 ADJUSTMENT ESTIMATED t ; IN 10, OUT 2 ; 3');
SELECT t.phone('s', 'twice', 10, 3);  SELECT t.phone('s', 'twice', 10, 3);
SELECT t.want('4. sent twice', t.stock('twice'), '10 10 10');
-- a script that is not signed in to the shop writes its own rows
SELECT set_config('request.jwt.claim.sub', '', false), set_config('request.jwt.claims', '', false);
INSERT INTO public.products (id, tenant_id, name, "costPrice", stock) VALUES ('script', t.id('s'), 'script', 3, 10);
INSERT INTO public.inventory_balances (product_id, tenant_id, quantity, location_id) SELECT 'script', t.id('s'), 10, id FROM public.inventory_locations WHERE tenant_id = t.id('s');
SELECT t.want('4. a script', t.stock('script'), '10 10 0');
SQL
echo "ok 4  no double: the web's add, the same item sent twice, a script's own rows"

q <<'SQL'
BEGIN;  SET LOCAL app.restoring = 'on';  SELECT t.phone('s', 'restored', 10, 3);  COMMIT;
SELECT t.want('5. in a restore', t.stock('restored'), '10 0 0');
SELECT t.shop('bare');  DELETE FROM public.inventory_balances b USING public.inventory_locations l WHERE l.id = b.location_id AND l.tenant_id = t.id('bare');
SET app.restoring = 'on';  DELETE FROM public.inventory_locations WHERE tenant_id = t.id('bare');  RESET app.restoring;
UPDATE public.inventory_locations SET type = 'VEHICLE' WHERE tenant_id = t.id('bare');  -- a soft delete leaves the row
SELECT t.want('5. no warehouse', t.refused('bare', 'lost', 10, 3), '23503 The item was not saved: this shop has no warehouse to keep its stock in. Add one, or save the item with stock 0.');
SELECT t.want('5. with stock 0 it is saved', t.phone('bare', 'fine', 0, 3), 'saved');
ALTER TABLE public.movement_log ADD CONSTRAINT made_to_fail CHECK (product_id <> 'stuck') NOT VALID;
SELECT t.want('5. another reason', t.refused('s', 'stuck', 10, 3), '23514 new row for relation "movement_log" violates check constraint "made_to_fail"');
ALTER TABLE public.movement_log DROP CONSTRAINT made_to_fail;
SELECT t.want('5. nothing is left of them', (SELECT count(*) FROM public.products WHERE id IN ('lost', 'stuck')) || ' ' || (SELECT count(*) FROM public.inventory_balances WHERE product_id IN ('lost', 'stuck')), '0 0');
SQL
echo "ok 5  stands aside in a restore; an item whose stock cannot be entered is refused with the reason and leaves nothing"

R1=$(q -c "$ALLROWS"); q -1 -f "$M" 2>/dev/null; [ "$(q -c "$ALLROWS")" = "$R1" ] || die "6. a second run changed a row"
[ "$(q -c "SELECT prosecdef, proconfig, has_function_privilege('anon', oid, 'EXECUTE'), has_function_privilege('authenticated', oid, 'EXECUTE') FROM pg_proc WHERE proname = 'open_item_stock'")" = 't|{search_path=public}|f|f' ] || die "6. rights"
BODY=$(q -c "SELECT md5(prosrc) FROM pg_proc WHERE proname = 'open_item_stock'")
grep -q "$BODY" "$HERE/item_opening_stock_check.sql" || die "6. the check file does not say $BODY"
C1=$(q -f "$HERE/item_opening_stock_check.sql")
case "$C0" in "|||"*) ;; *) die "6. check before: $C0";; esac
case "$C1" in "$BODY|CREATE TRIGGER trg_open_item_stock AFTER INSERT ON public.products "*"|f|"*) ;; *) die "6. check after: $C1";; esac
q -1 -f "$UNDO"; q -1 -f "$UNDO" 2>/dev/null
[ "$(q -c "SELECT count(*) FROM pg_proc WHERE proname = 'open_item_stock'")$(q -c "SELECT count(*) FROM pg_trigger WHERE tgname = 'trg_open_item_stock'")" = 00 ] || die "6. undo"
[ "$(q -c "$ALLROWS")" = "$R1" ] || die "6. the undo changed a row"
echo "ok 6  apps cannot call it, run twice, check file, undone (what it opened stays)"
echo "ALL OK"
