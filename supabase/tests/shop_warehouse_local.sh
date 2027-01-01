#!/bin/sh
# 20270309 (every shop has a warehouse) on a throwaway copy of production's functions, built
# by scripts/rules-db/replay.sh. Never on Supabase.
#
#   1. the fault: a new shop cannot add its first item; a first purchase books money and a
#      batch and no stock
#   2. the shops of today get one, deleted shops and shops that have one do not; no other row
#   3. a shop made after it: the first item, a purchase, a count and a sale all use one place,
#      the same row a first sale used to make
#   4. it stands aside in a restore; when it fails the shop is still made and the reason kept
#   5. a first sale at the same moment as the apply: one warehouse
#   6. apps cannot call it, run twice, the check file, undone
#
#   supabase/tests/shop_warehouse_local.sh [port, default 54377]
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/../.." && pwd)
PORT=${1:-54377}
DIR=$(mktemp -d "${TMPDIR:-/tmp}/shopwh.XXXXXX"); export RULES_DB_DIR="$DIR/db"
cleanup() { sh "$ROOT/scripts/rules-db/replay.sh" stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM
sh "$ROOT/scripts/rules-db/replay.sh" "$PORT" >/dev/null
q() { /Applications/Postgres.app/Contents/Versions/17/bin/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d rules "$@"; }
die() { echo "FAIL $*" >&2; exit 1; }
M="$ROOT/supabase/migrations/20270309_every_shop_has_a_warehouse.sql"
UNDO="$HERE/shop_warehouse_undo.sql"
q -1 -f "$UNDO"   # the copy has every migration in it; back to the day before this one
# the web's add, which the copy does not have
sed -n '/^CREATE OR REPLACE FUNCTION public\.bulk_add_products/,/^\$function\$;/p' "$ROOT/supabase/migrations/20261128_b_bulk_add_products.sql" > "$DIR/bulk.sql"
[ -s "$DIR/bulk.sql" ] || die "bulk_add_products not found in 20261128_b"
q -f "$DIR/bulk.sql"
# and the other sign-up trigger, the chart of accounts
{ cat "$HERE/prod_bodies_20261206/gl/seed_tenant_chart_of_accounts.def.sql"; echo ';'
  echo 'CREATE TRIGGER trg_seed_chart_of_accounts AFTER INSERT ON public.tenants FOR EACH ROW EXECUTE FUNCTION public.seed_tenant_chart_of_accounts();'; } > "$DIR/chart.sql"
q -f "$DIR/chart.sql"

q <<'SQL'
SET client_min_messages = warning;
ALTER TABLE public.inventory_locations ADD FOREIGN KEY (tenant_id) REFERENCES public.tenants(id) NOT VALID;  -- as production; the copy leaves it out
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
  RETURN r::text;
EXCEPTION WHEN foreign_key_violation THEN RETURN 'foreign key'; END $$;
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

-- ── 1. the fault ──
SELECT t.shop('old');  SELECT t.shop('sold');  SELECT t.shop('gone');  SELECT t.shop('own');  SELECT t.shop('closed');
SELECT t.want('1. the first item with stock 10', t.add_item('old', 'old rice', 10), 'foreign key');
SELECT t.want('1. nor with stock 0, one at a time', (SELECT count(*)::text FROM public.products WHERE tenant_id = t.id('old')), '0');
INSERT INTO public.products (id, tenant_id, name, "costPrice", stock) VALUES ('old rice', t.id('old'), 'old rice', 3, 0), ('sold rice', t.id('sold'), 'sold rice', 3, 0);
SELECT t.buy('old', 'old rice', 5);
SELECT t.want('1. bought 5: a batch of 5, no stock', t.stock('old rice'), '0 0 5');
-- a first sale makes the place
SELECT t.sell('sold', 'sold rice', 1);
SELECT t.want('1. after a first sale', t.places('sold'), 'Main Warehouse WAREHOUSE f');
INSERT INTO public.inventory_locations (tenant_id, name, type) VALUES (t.id('own'), 'Godown', 'WAREHOUSE');
INSERT INTO public.inventory_locations (tenant_id, name, type, deleted_at) VALUES (t.id('closed'), 'Old godown', 'WAREHOUSE', now());
INSERT INTO public.inventory_locations (tenant_id, name, type, reference_id) VALUES (t.id('old'), 'Van', 'VEHICLE', 'V1');
UPDATE public.tenants SET deleted_at = now() WHERE id = t.id('gone');
-- every row of every other table
CREATE FUNCTION t.rows_() RETURNS text LANGUAGE plpgsql AS $$ DECLARE r record; x text; a text := ''; BEGIN
  FOR r IN SELECT relname FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind = 'r' AND relname <> 'inventory_locations' ORDER BY 1 LOOP
    EXECUTE format('SELECT md5(COALESCE(string_agg(x::text, ''|'' ORDER BY x::text), '''')) FROM public.%I x', r.relname) INTO x;  a := a || r.relname || x; END LOOP;
  RETURN md5(a); END $$;
SQL
echo "ok 1  before: a new shop's first item is refused by the foreign key; 5 bought makes a batch and no stock"

FN="SELECT md5(string_agg(proname || md5(prosrc), '' ORDER BY proname, oid)) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname <> 'make_main_warehouse'"
R0=$(q -c 'SELECT t.rows_()'); F0=$(q -c "$FN"); C0=$(q -f "$HERE/shop_warehouse_check.sql")
q -1 -f "$M" 2> "$DIR/notice"
[ "$(q -c 'SELECT t.rows_()')" = "$R0" ] || die "2. another row changed"
[ "$(q -c "$FN")" = "$F0" ] || die "2. another function changed"
q <<'SQL'
SELECT t.want('2. ' || n, t.places(n), w) FROM (VALUES ('old', 'Van VEHICLE V1 f, Main Warehouse WAREHOUSE f'), ('sold', 'Main Warehouse WAREHOUSE f'), ('own', 'Godown WAREHOUSE f'),
  ('closed', 'Old godown WAREHOUSE t'), ('gone', 'none')) v(n, w);
SELECT t.want('2. now the item can be added', (t.add_item('old', 'old dal', 10)::jsonb ->> 'saved') || ' / ' || t.now_($$SELECT t.stock('old dal')$$), '1 / 10 10 10');
SQL
echo "ok 2  the shop without one got its Main Warehouse; a deleted shop, one with its own and one that deleted it did not; no other row or function changed"

q <<'SQL'
SELECT t.shop('new');
SELECT t.want('3. from the first moment', t.places('new'), 'Main Warehouse WAREHOUSE f');
SELECT t.want('3. the row a first sale made: same columns filled', (SELECT array_agg(k ORDER BY k)::text FROM public.inventory_locations l, jsonb_each_text(to_jsonb(l)) e(k, v) WHERE tenant_id = t.id('new') AND v IS NOT NULL),
  (SELECT array_agg(k ORDER BY k)::text FROM public.inventory_locations l, jsonb_each_text(to_jsonb(l)) e(k, v) WHERE tenant_id = t.id('sold') AND v IS NOT NULL));
SELECT t.add_item('new', 'rice', 10);  SELECT t.add_item('new', 'salt', 0);
SELECT t.want('3. first items', t.stock('rice') || ' / ' || t.stock('salt'), '10 10 10 / 0 0 0');
SELECT t.buy('new', 'rice', 5);
SELECT t.want('3. a purchase', t.stock('rice'), '15 15 15');
SELECT t.sell('new', 'rice', 2);
SELECT t.want('3. a sale', t.stock('rice') || ', ' || t.places('new'), '13 13 13, Main Warehouse WAREHOUSE f');
-- the sign-up function's own way in: the service role
SET ROLE service_role;
INSERT INTO public.tenants (id, name, plan, status) VALUES (md5('shop sr')::uuid, 'sr', 'FREE', 'TRIAL');
RESET ROLE;
SELECT t.want('3. made by the service role', t.places('sr'), 'Main Warehouse WAREHOUSE f');
SQL
echo "ok 3  a new shop: item 10, bought 5, sold 2, 13 left in stock, at the place and in the batches; one warehouse"

q <<'SQL'
SET client_min_messages = error;
BEGIN;  SET LOCAL app.restoring = 'on';  SELECT t.shop('restoring');  COMMIT;
SELECT t.want('4. in a restore', t.places('restoring'), 'none');
ALTER TABLE public.inventory_locations ADD CONSTRAINT made_to_fail CHECK (name <> 'Main Warehouse') NOT VALID;
SELECT t.shop('unlucky');
SELECT t.want('4. it fails: the shop is there', (SELECT name FROM public.tenants WHERE id = t.id('unlucky')) || ' ' || t.places('unlucky'), 'unlucky none');
SELECT t.want('4. and the reason', (SELECT concat_ws(' ', module, action, error_code, severity, status, error_message ~ 'no Main Warehouse: .*made_to_fail') FROM public.platform_error_logs WHERE tenant_id = t.id('unlucky')),
  'Sign-up make_main_warehouse 23514 High New t');
ALTER TABLE public.platform_error_logs ADD CONSTRAINT made_to_fail CHECK (action <> 'make_main_warehouse') NOT VALID;
SELECT t.shop('unluckier');
SELECT t.want('4. the log fails too', (SELECT name FROM public.tenants WHERE id = t.id('unluckier')), 'unluckier');
ALTER TABLE public.inventory_locations DROP CONSTRAINT made_to_fail;  ALTER TABLE public.platform_error_logs DROP CONSTRAINT made_to_fail;
SQL
grep -q "make_main_warehouse: shop .* has no warehouse: 23514" "$DIR/db/pg.log" || die "4. not in the database log"
echo "ok 4  stands aside in a restore; when it fails the shop is made and the reason is in the table and the log, or the log alone"

# a first sale has made its warehouse and not finished; the apply waits, then makes no second one
q -1 -f "$UNDO";  q -c "SELECT t.shop('race')" -c "INSERT INTO public.products (id, tenant_id, name, \"costPrice\", stock) VALUES ('race rice', t.id('race'), 'race rice', 3, 0)" >/dev/null
q -c "BEGIN; SELECT t.sell('race', 'race rice', 1); SELECT pg_sleep(2); COMMIT;" >/dev/null & A=$!
sleep 1
q -1 -f "$M" 2>/dev/null
wait $A
[ "$(q -c "SELECT t.places('race')")" = 'Main Warehouse WAREHOUSE f' ] || die "5. $(q -c "SELECT t.places('race')")"
[ "$(q -c "SELECT t.places('unlucky')")" = 'Main Warehouse WAREHOUSE f' ] || die "5. a shop whose sign-up failed is not filled by the next run"
echo "ok 5  a first sale at the same moment: one warehouse"

ROWS="SELECT md5(string_agg(x::text, '' ORDER BY id)) FROM public.inventory_locations x"
L=$(q -c "$ROWS"); q -1 -f "$M" 2>/dev/null; [ "$(q -c "$ROWS")" = "$L" ] || die "6. a second run changed a place"
[ "$(q -c "SELECT prosecdef, proconfig, has_function_privilege('anon', oid, 'EXECUTE'), has_function_privilege('authenticated', oid, 'EXECUTE') FROM pg_proc WHERE proname = 'make_main_warehouse'")" = 't|{search_path=public}|f|f' ] || die "6. rights"
BODY=$(q -c "SELECT md5(prosrc) FROM pg_proc WHERE proname = 'make_main_warehouse'")
grep -q "$BODY" "$HERE/shop_warehouse_check.sql" || die "6. the check file does not say $BODY"
C1=$(q -f "$HERE/shop_warehouse_check.sql")
case "$C0" in "|||"*) ;; *) die "6. check before: $C0";; esac
case "$C1" in "$BODY|CREATE TRIGGER trg_make_main_warehouse AFTER INSERT ON public.tenants FOR EACH ROW EXECUTE FUNCTION make_main_warehouse()|f|"*"|0|"*) ;; *) die "6. check after: $C1";; esac
q -1 -f "$UNDO"; q -1 -f "$UNDO" 2>/dev/null
[ "$(q -c "SELECT count(*) FROM pg_proc WHERE proname = 'make_main_warehouse'")$(q -c "SELECT count(*) FROM pg_trigger WHERE tgname = 'trg_make_main_warehouse'")" = 00 ] || die "6. undo"
[ "$(q -c "$ROWS")" = "$L" ] || die "6. the undo changed a place"
echo "ok 6  apps cannot call it, run twice, check file, undone (the places stay)"
echo "ALL OK"
