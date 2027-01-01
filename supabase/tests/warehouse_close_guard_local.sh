#!/bin/sh
# 20270314 (the main warehouse, or one that holds stock, cannot be closed) on a throwaway copy
# of production's functions, built by scripts/rules-db/replay.sh. Never on Supabase.
#
#   1. the fault: the oldest warehouse closed, then stock is added and goes into it
#   2. refused: the main one, the only one, one that holds stock; by an update and by DELETE; nothing written
#   3. allowed: after the stock is moved, stock of a deleted item, a van, open again, rename
#   4. stands aside in a restore and for a deleted shop; another shop's places do not count
#   5. a stock change under way is waited for and counted
#   6. apps cannot call it, no other function changed, run twice, check file, undone
#
#   supabase/tests/warehouse_close_guard_local.sh [port, default 54382]
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/../.." && pwd)
PORT=${1:-54382}
DIR=$(mktemp -d "${TMPDIR:-/tmp}/closeguard.XXXXXX"); export RULES_DB_DIR="$DIR/db"
cleanup() { sh "$ROOT/scripts/rules-db/replay.sh" stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM
sh "$ROOT/scripts/rules-db/replay.sh" "$PORT" >/dev/null
q() { /Applications/Postgres.app/Contents/Versions/17/bin/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d rules "$@"; }
die() { echo "FAIL $*" >&2; exit 1; }
M="$ROOT/supabase/migrations/20270314_warehouse_close_guard.sql"; UNDO="$HERE/warehouse_close_guard_undo.sql"
q -1 -f "$UNDO"   # the copy has every migration in it; back to the day before this one
# the shops made below place their own warehouses: without the one sign-up makes since 20270309
q -c "ALTER TABLE public.tenants DISABLE TRIGGER trg_make_main_warehouse"
OTHERS="SELECT md5(string_agg(pg_get_functiondef(p.oid) || COALESCE(p.proacl::text, ''), '' ORDER BY p.oid)) FROM pg_proc p WHERE pronamespace = 'public'::regnamespace AND prokind = 'f' AND proname <> 'refuse_warehouse_close'"
WAS=$(q -c "$OTHERS")

q <<'SQL'
SET client_min_messages = warning;
CREATE SCHEMA t;  GRANT USAGE ON SCHEMA t TO authenticated;
CREATE FUNCTION t.id(n text) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT md5('shop ' || n)::uuid $$;
CREATE FUNCTION t.as_owner(n text) RETURNS void LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claim.sub', t.id('owner ' || n)::text, true), set_config('request.jwt.claims', jsonb_build_object('sub', t.id('owner ' || n), 'role', 'authenticated')::text, true); $$;
CREATE FUNCTION t.shop(n text) RETURNS void LANGUAGE sql AS $$
  INSERT INTO public.tenants (id, name, plan, status) VALUES (t.id(n), n, 'FREE', 'TRIAL');
  INSERT INTO public.users (id, tenant_id, roles) VALUES (t.id('owner ' || n)::text, t.id(n), '{OWNER}');
  DELETE FROM public.inventory_locations WHERE tenant_id = t.id(n); $$;
CREATE FUNCTION t.place(n text, p text, d date, k text DEFAULT 'WAREHOUSE') RETURNS void LANGUAGE sql AS $$
  INSERT INTO public.inventory_locations (id, tenant_id, name, type, created_at) VALUES (t.id(n || p), t.id(n), p, k, d) $$;
CREATE FUNCTION t.item(n text, p text) RETURNS void LANGUAGE sql AS $$ INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice", stock) VALUES (n || p, t.id(n), p, 3, 5, 0) $$;
CREATE FUNCTION t.plus(n text, p text, q numeric, at_ text DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $$ BEGIN PERFORM t.as_owner(n);
  PERFORM public.adjust_inventory_atomic(n || p, CASE WHEN at_ IS NOT NULL THEN t.id(n || at_) END, q, 'x', 'u', t.id(n)); END $$;
-- close it: 'closed', or what it is told
CREATE FUNCTION t.close(n text, p text, how text DEFAULT 'update') RETURNS text LANGUAGE plpgsql AS $$ DECLARE h text; BEGIN
  IF how = 'update' THEN UPDATE public.inventory_locations SET deleted_at = now() WHERE id = t.id(n || p); ELSE DELETE FROM public.inventory_locations WHERE id = t.id(n || p); END IF;
  RETURN CASE WHEN (SELECT deleted_at IS NULL FROM public.inventory_locations WHERE id = t.id(n || p)) THEN 'still open' ELSE 'closed' END;
EXCEPTION WHEN raise_exception THEN GET STACKED DIAGNOSTICS h = PG_EXCEPTION_HINT;  RETURN h || ': ' || SQLERRM; END $$;
CREATE FUNCTION t.stock(n text) RETURNS text LANGUAGE sql AS $$ SELECT string_agg(concat_ws(' ', p.name, l.name, b.quantity), ', ' ORDER BY p.name, l.name) FROM public.inventory_balances b
  JOIN public.products p ON p.id = b.product_id JOIN public.inventory_locations l ON l.id = b.location_id WHERE b.tenant_id = t.id(n) $$;
CREATE FUNCTION t.want(what text, got text, expected text) RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  IF got IS DISTINCT FROM expected THEN RAISE EXCEPTION E'FAIL %\ngot:      %\nexpected: %', what, got, expected; END IF; END $$;

-- ── 1. ──
SELECT t.shop('a');  SELECT t.place('a', 'Old', '2025-01-01');  SELECT t.item('a', 'Rice');
SELECT t.want('1. closed without a word', t.close('a', 'Old'), 'closed');
SELECT t.place('a', 'New', '2026-01-01');  SELECT t.plus('a', 'Rice', 5);
SELECT t.want('1. new stock goes into the closed one', t.stock('a'), 'Rice Old 5');
SQL
echo "ok 1  before: the oldest warehouse closes without a word, and new stock goes into it"
q -1 -f "$M"

q <<'SQL'
-- ── 2. ──
SELECT t.shop('b');  SELECT t.place('b', 'Godown', '2025-01-01');
SELECT t.want('2. the only one', t.close('b', 'Godown'), 'WAREHOUSE_IS_MAIN: Godown is your main warehouse: sales and purchases use it, so it cannot be deleted. If your store has moved, rename it instead.');
SELECT t.place('b', 'Annexe', '2026-01-01');  SELECT t.place('b', 'Van', '2024-01-01', 'VEHICLE');
SELECT t.want('2. the oldest of two, a van is not one', left(t.close('b', 'Godown'), 17), 'WAREHOUSE_IS_MAIN');
SELECT t.item('b', x) FROM unnest('{Rice,Oil,Salt,Tea,Soap}'::text[]) x;
SELECT t.plus('b', 'Rice', 12.5, 'Annexe'), t.plus('b', 'Oil', 3, 'Annexe'), t.plus('b', 'Tea', 0, 'Annexe');
SELECT t.want('2. holds stock', t.close('b', 'Annexe'), 'WAREHOUSE_HOLDS_STOCK: Annexe still holds stock: Oil (3), Rice (12.5). Move it to another place first (Inventory, Transfer stock), then delete it.');
SELECT t.plus('b', 'Salt', 1, 'Annexe'), t.plus('b', 'Tea', 1, 'Annexe'), t.plus('b', 'Soap', 1, 'Annexe');
SELECT t.want('2. five of them, by DELETE', t.close('b', 'Annexe', 'delete'), 'WAREHOUSE_HOLDS_STOCK: Annexe still holds stock: Oil (3), Rice (12.5), Salt (1) and 2 more. Move it to another place first (Inventory, Transfer stock), then delete it.');
SELECT t.want('2. the main one by DELETE', left(t.close('b', 'Godown', 'delete'), 17), 'WAREHOUSE_IS_MAIN');
SELECT t.want('2. all still open', count(*)::text, '3') FROM public.inventory_locations WHERE tenant_id = t.id('b') AND deleted_at IS NULL;
-- two made in the same moment: neither is older, so neither goes
SELECT t.shop('c');  SELECT t.place('c', 'One', '2025-01-01');  SELECT t.place('c', 'Two', '2025-01-01');
SELECT t.want('2. the same age', left(t.close('c', 'One'), 17) || left(t.close('c', 'Two'), 17), 'WAREHOUSE_IS_MAINWAREHOUSE_IS_MAIN');
-- one with no date sorts last in a sale: it is not the main one
SELECT t.place('c', 'Undated', NULL);  SELECT t.want('2. no date', t.close('c', 'Undated'), 'closed');

-- ── 3. ──
DO $$ BEGIN PERFORM t.plus('b', x, -100, 'Annexe') FROM unnest('{Oil,Salt,Tea,Soap}'::text[]) x; END $$;
UPDATE public.products SET deleted_at = now() WHERE id = 'bRice';
SELECT t.want('3. a deleted item''s stock does not hold it', t.close('b', 'Annexe'), 'closed');
UPDATE public.inventory_locations SET deleted_at = NULL WHERE id = t.id('bAnnexe');
SELECT t.want('3. open again, closed by DELETE', t.close('b', 'Annexe', 'delete'), 'closed');
SELECT t.plus('b', 'Oil', 4, 'Van');  SELECT t.want('3. a van, with stock on it, as before', t.close('b', 'Van'), 'closed');
UPDATE public.inventory_locations SET name = 'New godown' WHERE id = t.id('bGodown');
SELECT t.want('3. renamed', name, 'New godown') FROM public.inventory_locations WHERE id = t.id('bGodown');

-- ── 4. ──
SELECT t.shop('d');  SELECT t.place('d', 'Main', '2027-01-01');
SELECT t.want('4. older ones of other shops do not count', left(t.close('d', 'Main'), 17), 'WAREHOUSE_IS_MAIN');
BEGIN;  SET LOCAL app.restoring = 'on';  SELECT t.want('4. in a restore', t.close('d', 'Main'), 'closed');  ROLLBACK;
UPDATE public.tenants SET deleted_at = now() WHERE id = t.id('d');  SELECT t.want('4. the shop is deleted', t.close('d', 'Main'), 'closed');
SQL
echo "ok 2  refused with what to do first: the main one, the only one, one that holds stock; also by DELETE"
echo "ok 3  allowed: emptied, only a deleted item's stock, a van, opened again, renamed"
echo "ok 4  stands aside in a restore and for a deleted shop; other shops do not count"

q -c "SELECT t.shop('e'), t.place('e', 'Main', '2025-01-01'), t.place('e', 'Side', '2026-01-01'), t.item('e', 'Oil'), t.plus('e', 'Oil', 0, 'Side')" >/dev/null
q -c "BEGIN" -c "SELECT t.plus('e', 'Oil', 2, 'Side')" -c "SELECT pg_sleep(1.2)" -c "COMMIT" >/dev/null & A=$!
sleep 0.5
GOT=$(q -c "SELECT left(t.close('e', 'Side'), 21)"); wait "$A"
[ "$GOT" = WAREHOUSE_HOLDS_STOCK ] || die "5. $GOT"
echo "ok 5  stock being added at that moment is waited for and counted"

[ "$(q -c "$OTHERS")" = "$WAS" ] || die "6. another function changed"
q -1 -f "$M"
[ "$(q -c "SELECT count(*) FROM pg_trigger WHERE tgname = 'trg_refuse_warehouse_close'")" = 1 ] || die "6. run twice"
SAID=$(sed -n 's/.*body = \([0-9a-f]\{32\}\).*/\1/p' "$HERE/warehouse_close_guard_check.sql")
CHECK=$(q -f "$HERE/warehouse_close_guard_check.sql")
case "$CHECK" in "1|$SAID|f|"*) ;; *) die "6. check file: $CHECK";; esac
q -1 -f "$UNDO";  q -1 -f "$UNDO"
[ "$(q -c "$OTHERS")" = "$WAS" ] || die "6. undo"
[ "$(q -c "SELECT t.close('e', 'Side')")" = closed ] || die "6. undone"
echo "ok 6  apps cannot call it, no other function changed, run twice, check file, undone"
echo "ALL OK"
