#!/bin/sh
# 20270286 on a throwaway local Postgres 17, never on Supabase: the tables and functions of
# supabase/reference, all with row level security off except product_batches.
#
#   1. before: the phone's way (its own dated lot) makes two lots, the web's way one
#   2. after: buy 10 @5, sell 10, buy 10 @8, sell 10, buy 10 @12 without a date, sell 10:
#      lots, stock, average cost and cost of sales are the same for phone and web
#   3. the date sent again after a sale; a changed date; a second lot from before this file
#   4. the lot before its purchase; two lines of one product on one bill; a GST bill whose
#      typed price is not the line's cost; an edit of the purchase
#   5. every other insert is as before, row for row; a restore puts both old lots back
#   6. a signed-in user of the shop, and of another shop
#   7. run twice, undone, the catalog as it was
#
#   supabase/tests/purchase_one_lot_local.sh     (about 10 seconds)
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54364).
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); REF="$HERE/../reference"; MIG="$HERE/../migrations"
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}; PORT=${PG_TEST_PORT:-54364}
DIR=$(mktemp -d "${TMPDIR:-/tmp}/onelot.XXXXXX")
trap '"$BIN/pg_ctl" -D "$DIR/data" -m immediate stop >/dev/null 2>&1; rm -rf "$DIR"' EXIT
die() { echo "FAIL $*" >&2; exit 1; }
"$BIN/initdb" -D "$DIR/data" -U postgres -A trust >/dev/null
"$BIN/pg_ctl" -D "$DIR/data" -l "$DIR/log" -w -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off" start >/dev/null
PSQL="$BIN/psql -X -q -A -t -v ON_ERROR_STOP=1 -h 127.0.0.1 -p $PORT -U postgres postgres"
. "$HERE/reference.sh"
$PSQL -c "CREATE ROLE anon" -c "CREATE ROLE authenticated" -c "CREATE ROLE service_role"
# the recorded bodies as they are now, not the older ones the rules-db fixtures need
python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); sys.dont_write_bytecode = True; import build_schema as b; b.CAPTURED = "/none"; b.main()' "$HERE/../../scripts/rules-db" > "$DIR/schema.sql"
$PSQL -f "$DIR/schema.sql" >/dev/null 2> "$DIR/err" || die "0. $(head -3 "$DIR/err")"
def() { awk -v n="FUNCTION public.$1(" 'index($0, n) && /^CREATE/ { on = 1 } on { print } on && /^\$[a-z]*\$;/ { exit }' "$MIG/$2"; }
{ echo 'SET client_min_messages = warning; SET check_function_bodies = off;'
  ref process_purchase process_sale write_sale_lines edit_purchase edit_purchase_bill adjust_inventory_atomic recompute_product_cost
  def purchase_line_input_gst 20270163_purchase_bill_total_with_gst.sql
  def purchase_line_stock_amount 20270163_purchase_bill_total_with_gst.sql
  def recost_purchase_batches 20260722_recost_refreshes_product_cost.sql
  def resync_purchase_batch 20260722_resync_purchase_batch.sql
  def purchase_line_tax_verdict 20261202_purchase_bill_edit_keeps_tax.sql
} > "$DIR/ref.sql"
$PSQL -f "$DIR/ref.sql" >/dev/null 2> "$DIR/err" || die "0. $(head -3 "$DIR/err")"

$PSQL <<'SQL'
SET client_min_messages = warning;
CREATE FUNCTION t() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000a1'::uuid $$;
CREATE FUNCTION u() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000b1'::uuid $$;
CREATE FUNCTION w() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000c1'::uuid $$;
ALTER DATABASE postgres SET request.jwt.claim.sub = '00000000-0000-0000-0000-0000000000b1';
ALTER DATABASE postgres SET request.jwt.claim.role = 'authenticated';
SET session_replication_role = replica;
INSERT INTO users (id, tenant_id, name) VALUES (u(), t(), 'U'), ('00000000-0000-0000-0000-0000000000b2', '00000000-0000-0000-0000-0000000000a2', 'V');
INSERT INTO inventory_locations (id, tenant_id, name, type) VALUES (w(), t(), 'W', 'WAREHOUSE');
INSERT INTO suppliers (id, tenant_id, name) VALUES ('00000000-0000-0000-0000-000000000051', t(), 'S');
INSERT INTO gl_accounts (id, tenant_id, code, name, type, category, normal_balance) SELECT gen_random_uuid(), t(), c, c, 'ASSET', 'x', 'DEBIT' FROM (SELECT DISTINCT (regexp_matches(prosrc, '''([1-6][0-9]{3})''', 'g'))[1] FROM pg_proc WHERE proname LIKE 'gl\_%') x(c);
SET session_replication_role = DEFAULT;
CREATE FUNCTION n(numeric) RETURNS numeric LANGUAGE sql IMMUTABLE AS $$ SELECT trim_scale($1) $$;
CREATE FUNCTION n(double precision) RETURNS numeric LANGUAGE sql IMMUTABLE AS $$ SELECT trim_scale($1::numeric) $$;
CREATE FUNCTION item(p text) RETURNS void LANGUAGE sql AS $$ INSERT INTO products (id, tenant_id, name, "costPrice", stock) VALUES (p, t(), p, 0, 0) $$;
CREATE FUNCTION buy(p_id text, p text, q numeric, amt numeric, d text DEFAULT '2026-12-05') RETURNS void LANGUAGE sql AS $$
  SELECT process_purchase(p_id, p, q, amt, NULL, 'CASH', d, 'x', u()::text, w(), t()) $$;
-- the row the phone sends, as PostgREST writes an upsert
CREATE FUNCTION lot(p_lot text, p_id text, p text, q numeric, price numeric, exp date, d date DEFAULT '2026-12-05') RETURNS void LANGUAGE sql AS $$
  INSERT INTO product_batches (id, tenant_id, product_id, purchase_id, supplier_id, received_date, unit_cost, qty_received, qty_remaining, expiry_date)
  VALUES (md5(p_lot)::uuid, t(), p, p_id, NULL, d, price, q, q, exp)
  ON CONFLICT (id) DO UPDATE SET tenant_id = EXCLUDED.tenant_id, product_id = EXCLUDED.product_id, purchase_id = EXCLUDED.purchase_id, supplier_id = EXCLUDED.supplier_id,
    received_date = EXCLUDED.received_date, unit_cost = EXCLUDED.unit_cost, qty_received = EXCLUDED.qty_received, qty_remaining = EXCLUDED.qty_remaining, expiry_date = EXCLUDED.expiry_date $$;
CREATE FUNCTION sell(p_id text, p text, q numeric) RETURNS numeric LANGUAGE plpgsql AS $$ BEGIN
  PERFORM process_sale(p_id, p_items => jsonb_build_array(jsonb_build_object('id', p, 'quantity', q, 'name', p, 'rate', 20)), p_total_amount => q * 20, p_date => '2026-12-05', p_user_id => u(), p_location_id => w(), p_tenant_id => t());
  RETURN (SELECT "totalCogs" FROM sales WHERE id = p_id); END $$;
-- lots as left/received@cost, dated first; the shelf; the average cost
CREATE FUNCTION look(p text) RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws(' ', (SELECT string_agg(format('%s/%s@%s%s', n(qty_remaining), n(qty_received), n(unit_cost), COALESCE('!' || to_char(expiry_date, 'YYMM'), '')), '+' ORDER BY received_date, created_at, expiry_date) FROM product_batches WHERE product_id = p),
    'shelf', (SELECT n(sum(quantity)) FROM inventory_balances WHERE product_id = p), 'stock', n(stock), 'cost', n("costPrice")) FROM products WHERE id = p $$;
CREATE FUNCTION story(p text, way text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE o text := ''; c numeric; r record; BEGIN
  PERFORM item(p);
  FOR r IN SELECT * FROM (VALUES (1, 50, DATE '2027-05-01'), (2, 80, '2027-08-01'), (3, 120, NULL)) v(n, amt, exp) LOOP
    PERFORM buy(p || r.n, p, 10, r.amt, '2026-12-0' || r.n);   -- a day apart, so the oldest is known
    IF r.exp IS NOT NULL AND way = 'phone' THEN PERFORM lot(p || r.n, p || r.n, p, 10, r.amt / 10.0, r.exp, ('2026-12-0' || r.n)::date);
    ELSIF r.exp IS NOT NULL THEN UPDATE product_batches SET expiry_date = r.exp WHERE purchase_id = p || r.n; END IF;
    o := o || ' | ' || (SELECT format('cost %s', n("costPrice")) FROM products WHERE id = p);
    o := o || ' sold at ' || n(sell(p || 'S' || r.n, p, 10));
  END LOOP;
  RETURN o || ' | ' || look(p) || ' lots ' || (SELECT count(*) FROM product_batches WHERE product_id = p); END $$;
SQL
is() { got=$($PSQL -c "$2" 2>&1 | grep -v '^$') || true; [ "$got" = "$3" ] || die "$1: got  $got
     want $3"; }
WEB=' | cost 5 sold at 50 | cost 8 sold at 80 | cost 12 sold at 120 | 0/10@5!2705+0/10@8!2708+0/10@12 shelf 0 stock 0 cost 12 lots 3'
CAT="SELECT md5(string_agg(x, E'\n' ORDER BY x)) FROM (SELECT pg_get_triggerdef(oid) FROM pg_trigger WHERE NOT tgisinternal UNION ALL SELECT pg_get_functiondef(oid) || proacl::text FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND prokind = 'f' UNION ALL SELECT attrelid::regclass || attname || atttypid FROM pg_attribute WHERE attrelid = 'product_batches'::regclass) y(x)"
CAT0=$($PSQL -c "$CAT")

# ---- 1. before
is "1. web" "SELECT story('W0', 'web')" "$WEB"
is "1. phone" "SELECT story('H0', 'phone')" ' | cost 5 sold at 50 | cost 6.5 sold at 80 | cost 8.3333 sold at 50 | 0/10@5!2705+0/10@5+0/10@8!2708+10/10@8+10/10@12 shelf 0 stock 0 cost 8.3333 lots 5'
echo "ok 1  before: the web's way keeps one lot a line, the phone's way two: $($PSQL -c "SELECT count(*) FROM product_batches WHERE product_id = 'H0'") lots for 3 purchases, the last 10 costed at $($PSQL -c "SELECT n(\"totalCogs\") FROM sales WHERE id = 'H0S3'") instead of 120"

# every other way a row gets in, before and after
cat > "$DIR/others.sql" <<'SQL'
SELECT item(:'k' || 'A');
INSERT INTO product_batches (id, product_id, tenant_id, unit_cost, qty_received, qty_remaining, expiry_date) VALUES (md5(:'k' || 'o')::uuid, :'k' || 'A', t(), 3, 7, 7, '2027-01-01');            -- opening stock with a date
INSERT INTO product_batches (id, product_id, tenant_id, unit_cost, qty_received, qty_remaining, note) VALUES (md5(:'k' || 'm')::uuid, :'k' || 'A', t(), 4, 7, 7, 'Manufactured');
SELECT adjust_inventory_atomic(:'k' || 'A', w(), 5, 'found', u()::text, t(), p_unit_cost => 6);
SELECT adjust_inventory_atomic(:'k' || 'A', w(), -3, 'lost', u()::text, t(), p_consume_batches => true);
SELECT buy(:'k' || 'B1', :'k' || 'A', 10, 50);
SELECT lot(:'k' || 'x', :'k' || 'B1', :'k' || 'A', 4, 5, '2027-06-01');                                                          -- another quantity
INSERT INTO product_batches (id, product_id, tenant_id, purchase_id, unit_cost, qty_received, qty_remaining) VALUES (md5(:'k' || 'n')::uuid, :'k' || 'A', t(), :'k' || 'B1', 5, 10, 10);   -- no date
SELECT buy(:'k' || 'B2', :'k' || 'A', 10, 50);
INSERT INTO product_batches (id, product_id, tenant_id, purchase_id, unit_cost, qty_received, qty_remaining) VALUES (md5(:'k' || 'd')::uuid, :'k' || 'A', t(), :'k' || 'B2', 5, 10, 10);
SELECT lot(:'k' || 'y', :'k' || 'B2', :'k' || 'A', 10, 5, '2027-06-01');                                                         -- two lots there already
SELECT sell(:'k' || 'S', :'k' || 'A', 12);
SELECT replace(purchase_id, :'k', ''), n(unit_cost), n(qty_received), n(qty_remaining), expiry_date, note, origin, cost_basis FROM product_batches WHERE product_id = :'k' || 'A' ORDER BY 1, 2, 3, 4, 5, 6;
SELECT type, n(quantity), replace(reason, :'k', '') FROM movement_log WHERE product_id = :'k' || 'A' ORDER BY 1, 2, 3;
SELECT n(stock), n("costPrice") FROM products WHERE id = :'k' || 'A';
SQL
$PSQL -v k=QA -f "$DIR/others.sql" > "$DIR/others.0" 2>&1 || die "5. $(tail -3 "$DIR/others.0")"

# an old double, from before this file, partly sold
$PSQL -c "SELECT item('OLD'), buy('OLD1', 'OLD', 10, 50), lot('OLD1', 'OLD1', 'OLD', 10, 5, '2027-05-01')" -c "SELECT sell('OLDS', 'OLD', 4)" >/dev/null

# ---- 2. after
cat "$MIG/20270286_purchase_one_lot.sql" > "$DIR/m.sql"
$PSQL -1 -f "$DIR/m.sql" 2> "$DIR/err" || die "2. $(cat "$DIR/err")"
is "2. web" "SELECT story('W1', 'web')" "$WEB"
is "2. phone" "SELECT story('H1', 'phone')" "$WEB"
echo "ok 2  after: phone and web the same: lots, shelf, stock, average, 50, 80 and 120"

# ---- 3. sent again
$PSQL -c "SELECT item('R'), buy('R1', 'R', 10, 50), lot('R1', 'R1', 'R', 10, 5, '2027-05-01')" -c "SELECT sell('RS', 'R', 4)" >/dev/null
is "3. sold 4" "SELECT look('R')" "6/10@5!2705 shelf 6 stock 6 cost 5"
is "3. again" "SELECT lot('R1', 'R1', 'R', 10, 5, '2027-05-01'); SELECT look('R')" "6/10@5!2705 shelf 6 stock 6 cost 5"
is "3. another date" "SELECT lot('R1', 'R1', 'R', 10, 5, '2027-07-01'); SELECT look('R')" "6/10@5!2707 shelf 6 stock 6 cost 5"
is "3. old double" "SELECT look('OLD')" "6/10@5!2705+10/10@5 shelf 6 stock 6 cost 5"
is "3. old double, again" "SELECT lot('OLD1', 'OLD1', 'OLD', 10, 5, '2027-06-01'); SELECT look('OLD')" "6/10@5!2706+10/10@5 shelf 6 stock 6 cost 5"
echo "ok 3  sent again after a sale: only the date is written, the lot is not set back to full, an old second lot neither"

# ---- 4. order, two lines, GST, edit
$PSQL -c "SELECT item('E')" >/dev/null
got=$($PSQL -c "SELECT lot('E1', 'E1', 'E', 10, 5, '2027-05-01')" 2>&1) && die "4. a lot without its purchase was taken"
case "$got" in *product_batches_purchase_id_fkey*) ;; *) die "4. $got";; esac
$PSQL -c "SELECT buy('E1', 'E', 10, 50), lot('E1', 'E1', 'E', 10, 5, '2027-05-01')" >/dev/null
is "4. order" "SELECT look('E')" "10/10@5!2705 shelf 10 stock 10 cost 5"
$PSQL -c "SELECT item('L'), buy('L1', 'L', 10, 50), lot('L1', 'L1', 'L', 10, 5, '2027-05-01'), buy('L2', 'L', 10, 60), lot('L2', 'L2', 'L', 10, 6, '2027-09-01')" -c "UPDATE purchases SET bill_id = 'LB' WHERE id IN ('L1', 'L2')" >/dev/null
is "4. two lines" "SELECT string_agg(purchase_id || ' ' || n(unit_cost) || ' ' || to_char(expiry_date, 'YYMM'), ', ' ORDER BY purchase_id) || ' ' || count(*) FROM product_batches WHERE product_id = 'L'" "L1 5 2705, L2 6 2709 2"
$PSQL -c "SELECT item('G')" -c "SELECT process_purchase('G1', 'G', 10, 118, '00000000-0000-0000-0000-000000000051', 'CREDIT', '2026-12-05', 'x', u()::text, w(), t(), p_taxable_amount => 100, p_tax_rate => 18, p_cgst_amount => 9, p_sgst_amount => 9)" \
  -c "SELECT lot('G1', 'G1', 'G', 10, 10, '2027-05-01')" >/dev/null
is "4. GST" "SELECT look('G')" "10/10@11.8!2705 shelf 10 stock 10 cost 11.8"
EDIT="SELECT edit_purchase_bill(t(), '%s', NULL, 'CASH', '2026-12-05', 'x', '[{\"id\": \"%s1\", \"product_id\": \"%s\", \"quantity\": 8, \"total_amount\": 40}]')"
$PSQL -c "SELECT item('X'), buy('X1', 'X', 10, 50), lot('X1', 'X1', 'X', 10, 5, '2027-05-01')" -c "UPDATE purchases SET bill_id = id WHERE id IN ('X1', 'OLD1')" >/dev/null
$PSQL -c "$(printf "$EDIT" X1 X X)" >/dev/null 2> "$DIR/err" || die "4. edit: $(cat "$DIR/err")"
is "4. edited" "SELECT split_part(look('X'), ' ', 1)" "8/8@5!2705"
got=$($PSQL -c "$(printf "$EDIT" OLD1 OLD OLD)" 2>&1) && die "4. an old double was edited"
case "$got" in *"has 2 batches"*) ;; *) die "4. $got";; esac
echo "ok 4  the lot before its purchase is refused (foreign key) and right when sent again; two lines keep two lots; the server's cost stays (11.80, not the 10 typed); the purchase can be edited"

# ---- 5. everything else, and a restore
$PSQL -v k=QB -f "$DIR/others.sql" > "$DIR/others.1" 2>&1 || die "5. $(tail -3 "$DIR/others.1")"
[ "$(wc -l < "$DIR/others.0")" -gt 15 ] && cmp -s "$DIR/others.0" "$DIR/others.1" || die "5. $(diff "$DIR/others.0" "$DIR/others.1")"
is "5. restore" "SET app.restoring = 'on'; SELECT item('Z'), buy('Z1', 'Z', 10, 50), lot('Z1', 'Z1', 'Z', 10, 5, '2027-05-01'); SELECT count(*) FROM product_batches WHERE purchase_id = 'Z1'" "||
2"
echo "ok 5  opening stock, production, adjustments, another quantity, no date, two lots already there: row for row as before; a restore writes both lots"

# ---- 6. row level security
$PSQL > /dev/null <<'SQL'
GRANT USAGE ON SCHEMA public, auth TO authenticated;  GRANT SELECT, INSERT, UPDATE ON product_batches TO authenticated;
ALTER TABLE product_batches ENABLE ROW LEVEL SECURITY;
CREATE POLICY pb_tenant_read ON product_batches FOR SELECT TO authenticated USING (tenant_id = current_tenant_id());
CREATE POLICY pb_tenant_write ON product_batches FOR INSERT TO authenticated WITH CHECK (tenant_id = current_tenant_id());
CREATE POLICY pb_tenant_update ON product_batches FOR UPDATE TO authenticated USING (tenant_id = current_tenant_id());
SELECT item('P'), buy('P1', 'P', 10, 50), item('P9'), buy('P91', 'P9', 10, 50);
SQL
is "6. own shop" "SET ROLE authenticated; SELECT lot('P1', 'P1', 'P', 10, 5, '2027-05-01'); RESET ROLE; SELECT look('P')" "10/10@5!2705 shelf 10 stock 10 cost 5"
got=$($PSQL -c "SET request.jwt.claim.sub = '00000000-0000-0000-0000-0000000000b2'; SET ROLE authenticated; SELECT lot('P9', 'P91', 'P9', 10, 5, '2027-05-01')" 2>&1) && die "6. another shop was let in"
case "$got" in *"row-level security"*) ;; *) die "6. $got";; esac
is "6. other shop" "SELECT look('P9')" "10/10@5 shelf 10 stock 10 cost 5"
$PSQL -c "ALTER TABLE product_batches DISABLE ROW LEVEL SECURITY" -c "DROP POLICY pb_tenant_read ON product_batches" -c "DROP POLICY pb_tenant_write ON product_batches" -c "DROP POLICY pb_tenant_update ON product_batches"
echo "ok 6  a signed-in user dates a lot of their own shop; another shop's is refused and unchanged"

# ---- 7. twice, undone
CAT1=$($PSQL -c "$CAT");  $PSQL -1 -f "$DIR/m.sql" 2>/dev/null;  [ "$($PSQL -c "$CAT")" = "$CAT1" ] || die "7. run twice"
[ "$CAT1" != "$CAT0" ] || die "7. nothing was made"
$PSQL -1 -f "$HERE/purchase_one_lot_undo.sql";  [ "$($PSQL -c "$CAT")" = "$CAT0" ] || die "7. not as it was"
$PSQL -1 -f "$HERE/purchase_one_lot_undo.sql" 2>/dev/null || die "7. undone twice"
echo "ok 7  run twice the same; undone, the catalog is as it was"
echo "ALL OK"
