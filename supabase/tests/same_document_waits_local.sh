#!/bin/sh
# 20270274 on a throwaway local Postgres 17, never on Supabase: the same bill, return,
# purchase or production order twice at once is done once. The database, most kinds and the
# 2,500 made-up operations are those of stock_rows_in_one_order_2_local.sh, cut out of it at
# its section marks; the purchase side is added here.
#
#   1. the bodies are production's (md5)
#   2. two calls at once for the same document, 300 documents for each pair of kinds:
#      units moved with 20270272 alone, and with this one
#   3. the migration: wants 20270272 first and its bodies, run twice, grants kept; the
#      texts that 20270228, 20270232, 20270237 and 20270240 look for are still there
#   4. 2,500 operations, then 1,500 more with purchase edits, deletes and write-offs, one
#      after another: the same rows and the same answers
#   5. two bills of one customer at once, who has paid part of them: deadlocks before and
#      after (a deadlock refuses one of the two and writes nothing of it), and how often
#      the customer's balance is off: not more than before, counted by turns (how often
#      hangs on how busy the machine is). Right each time only with
#      20270277 (sums_after_the_wait_local.sh)
#   6. 20270272's 95 pairs of kinds, and 85 more with the purchase edit and delete, the
#      write-off, the bulk add and van damage: no deadlock
#   7. undone together with 20270272, and never without it; the undo of 20270265 and of
#      20270262 refuse until then, and go in that order
#
#   supabase/tests/same_document_waits_local.sh     (about 8 minutes)
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54363).
eval "$(awk '/^# ---- 2 and 3\. before/ { exit } /^eval / { on = 1 } on' "$(dirname "$0")/stock_rows_in_one_order_2_local.sh")"
N="$MIG/20270274_same_document_waits.sql"
TEN="'void_sale', 'unvoid_sale', 'reverse_sales_return', 'complete_production_order', 'process_sales_return', 'process_purchase_return', 'delete_purchase', 'edit_purchase_bill', 'edit_purchase', 'write_off_batch', 'edit_sale', 'delete_sale'"

# ---- the purchase side
$PSQL -v j="$(cat "$REF/prod-tables.json")" <<'SQL'
SET client_min_messages = warning;
CREATE TEMP TABLE j AS SELECT :'j'::jsonb -> 'tables' AS t;
DO $$ DECLARE k text; BEGIN
  FOREACH k IN ARRAY '{supplier_payments,expenses,account_transactions}'::text[] LOOP
    CONTINUE WHEN to_regclass('public.' || k) IS NOT NULL;
    EXECUTE (SELECT format('CREATE TABLE public.%I (%s)', k, string_agg(format('%I %s %s', c ->> 'name', replace(c ->> 'type', 'ARRAY', 'text[]'),
        CASE WHEN c ->> 'default' ~ 'nextval|current_tenant' THEN '' ELSE 'DEFAULT ' || (c ->> 'default') END), ', ' ORDER BY o))
      FROM j, jsonb_array_elements(t -> k -> 'columns') WITH ORDINALITY x(c, o));
  END LOOP;
END $$;
CREATE FUNCTION caller_may(text, text) RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT true $$;   -- asked for signed-in callers only
CREATE TABLE van_damage_records (tenant_id uuid, vehicle_id text, product_id text, route_id text, qty numeric, reason text, batch_number text, recorded_by text);
CREATE TABLE van_trip_stock_log (tenant_id uuid, vehicle_id text, route_id text, product_id text, damaged_qty numeric);
SQL
{ echo 'SET client_min_messages = warning; SET check_function_bodies = off;'
  def purchase_line_tax_verdict 20261202_purchase_bill_edit_keeps_tax.sql
  def purchase_paid_at_counter 20270108_purchase_posts_what_was_paid.sql
  def reconcile_purchase_money 20270112_purchase_edit_posts_once.sql
  def recost_purchase_batches 20260722_recost_refreshes_product_cost.sql
  def delete_sale 20270134_delete_sale_refusals.sql | sed "s/IF NOT (is_global_admin() OR p_tenant_id = current_tenant_id())/IF NOT (is_global_admin() OR COALESCE(p_tenant_id = current_tenant_id(), false))/"   # 20270141
  awk '/FUNCTION public.record_van_damage/ { on = 1 } on { print } on && /^\$\$;/ { exit }' "$MIG/20260521_vehicle_inventory_management.sql"   # production adds the shop check
} > "$DIR/buy_bodies.sql"
$PSQL -f "$DIR/buy_bodies.sql" -f "$HERE/same_document_waits_bodies.sql" 2> "$DIR/err" || die "1. $(cat "$DIR/err")"
LIVE5="SELECT string_agg(md5(prosrc), ' ' ORDER BY proname) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ('bulk_add_products', 'delete_purchase', 'edit_purchase', 'edit_purchase_bill', 'edit_sale', 'recost_purchase_batches', 'resync_purchase_batch', 'write_off_batch')"
[ "$($PSQL -c "$LIVE5")" = "7c3da9e38d996eae6df3a283b83c5237 1c5feed90d8044efaff87877450ab387 1c79a08cf0706e77f5af764c9bf029d5 556345d17ff2d7b999bd3ee2df70a947 b33024bd3a670eaf4909477ea6724c04 831e1c902f32cbb44d8012b0c1ec1819 3856c0732062525a120ad6841be8bcbd 992959b6511fb4f625c7d396798cd912" ] || die "1. the purchase side is not production's: $($PSQL -c "$LIVE5")"
echo "ok 1  so are edit_sale and the seven of the purchase side"
DEFS=$(echo "$DEFS" | sed "s/proname IN (/proname IN ($TEN, /; s/proacl::text/COALESCE(proacl::text, 'none')/")
$PSQL <<'SQL'
-- a purchase bill of two lines, 5 of each; b1 and b2 name its items
CREATE FUNCTION buy(p_bill text, p_items jsonb, p_supplier text DEFAULT NULL, p_type text DEFAULT 'CASH') RETURNS void LANGUAGE plpgsql AS $$ DECLARE e jsonb; o bigint; BEGIN
  FOR e, o IN SELECT * FROM jsonb_array_elements(p_items) WITH ORDINALITY LOOP
    PERFORM process_purchase(p_bill || '-' || o, e ->> 'id', 5, 50, p_supplier, p_type, '2026-12-05', 'x', u()::text, w(), t());
    UPDATE purchases SET bill_id = p_bill, created_at = timestamptz '2026-12-05' + o * interval '1 second' WHERE id = p_bill || '-' || o;
  END LOOP;
END $$;
CREATE FUNCTION rebuy(p_bill text, p_items jsonb, q numeric, p_supplier text DEFAULT NULL, p_type text DEFAULT 'CASH') RETURNS jsonb LANGUAGE sql AS $$
  SELECT edit_purchase_bill(t(), p_bill, p_supplier, p_type, '2026-12-05', 'x', (SELECT jsonb_agg(jsonb_build_object('id', p_bill || '-' || o, 'product_id', e ->> 'id', 'quantity', q, 'total_amount', 70, 'unit_cost', 10)) FROM jsonb_array_elements(p_items) WITH ORDINALITY x(e, o)), 'x', NULL) $$;
-- the kinds that take two calls on different documents
DO $$ BEGIN
  EXECUTE replace(pg_get_functiondef('pair_turn()'::regprocedure), '  END CASE;', $n$
    WHEN 'pdelete' THEN PERFORM delete_purchase(t(), 'BD' || n || '-1', true);
    WHEN 'pedit' THEN PERFORM rebuy('BE' || n, mix(n, 0), 7);
    WHEN 'writeoff' THEN PERFORM write_off_batch(md5('w' || n), t(), 'x');
    WHEN 'damage' THEN PERFORM record_van_damage('V1', p, 1, 'x', p_tenant_id => t());
    WHEN 'bulk' THEN PERFORM bulk_add_products(t(), 'RQ' || n, jsonb_build_array(jsonb_build_object('id', 'A' || n, 'name', 'A' || n, 'sellingPrice', 5, 'costPrice', 3, 'stock', 3)));
  END CASE;$n$);
END $$;
ALTER PROCEDURE set_pair RENAME TO set_pair1;
CREATE PROCEDURE set_pair(p_one text, p_two text) LANGUAGE plpgsql AS $$ BEGIN
  TRUNCATE expenses, van_damage_records;
  CALL set_pair1(p_one, p_two);
  PERFORM buy('BD' || n, mix(n, 0)) FROM generate_series(2, 601) n WHERE 'pdelete' IN (p_one, p_two);
  PERFORM buy('BE' || n, mix(n, 0)) FROM generate_series(2, 601) n WHERE 'pedit' IN (p_one, p_two);
  INSERT INTO product_batches (id, product_id, tenant_id, unit_cost, qty_received, qty_remaining, received_date, origin)
    SELECT md5('w' || n)::uuid, 'P' || n / 2 % 60, t(), 8, 2, 2, '2026-12-01', 'PURCHASE' FROM generate_series(2, 601) n WHERE 'writeoff' IN (p_one, p_two);
  ALTER SEQUENCE turn RESTART 2;
END $$;
SQL
OLDPAIRS=$PAIRS;  BUYPAIRS=
for a in pdelete pedit writeoff bulk damage; do for b in sale dispatch return edit load unload trip count void unvoid undo purchase preturn make; do BUYPAIRS="$BUYPAIRS $a:$b"; done; done
BUYPAIRS="$BUYPAIRS pdelete:pdelete pdelete:pedit pdelete:writeoff pdelete:bulk pdelete:damage pedit:pedit pedit:writeoff pedit:bulk pedit:damage writeoff:writeoff writeoff:bulk writeoff:damage bulk:bulk bulk:damage damage:damage"

# 1,500 operations of the purchase side, each committed on its own; refused ones are in it too
{ cat <<'SQL'
SET client_min_messages = warning;
SELECT wipe();  TRUNCATE purchases, purchase_returns, suppliers, production_orders, production_order_materials, production_costs, expenses, account_transactions, supplier_payments, said;
SELECT setseed(0.274);
INSERT INTO suppliers (id, tenant_id, name) SELECT '00000000-0000-0000-0000-00000000005' || i, t(), 'S' || i FROM generate_series(1, 3) i;
INSERT INTO products (id, tenant_id, name, "costPrice", stock, product_type) SELECT 'P' || i, t(), 'P' || i, 10 + i, 0, CASE WHEN i > 28 THEN 'SERVICE' ELSE 'GOODS' END FROM generate_series(1, 30) i;
INSERT INTO inventory_balances (location_id, product_id, tenant_id, quantity) SELECT w(), 'P' || i, t(), 3 FROM generate_series(1, 24) i;
DROP TABLE todo;
CREATE UNLOGGED TABLE todo AS SELECT n, 1 + floor(random() * 12)::int AS k, 1 + floor(random() * n)::int AS b, 1 + floor(random() * 9)::numeric AS q, random() AS r,
  (SELECT jsonb_agg(li('P' || p, (1 + floor(random() * 3))::numeric) ORDER BY p) FROM (SELECT DISTINCT 1 + floor(random() * 30)::int AS p FROM generate_series(1, 1 + (n * 7 % 3))) z) AS items FROM generate_series(1, 1500) n;
-- no product twice on one bill: its two batches have one date and one time, and nothing says which of them is sold first
CREATE OR REPLACE FUNCTION other_item(p_bill text, p_new text, p_old text) RETURNS text LANGUAGE sql AS $$ SELECT CASE WHEN EXISTS (SELECT 1 FROM purchases WHERE bill_id = p_bill AND linked_product_id = p_new) THEN p_old ELSE p_new END $$;
CREATE OR REPLACE FUNCTION buy_one(n int, k int, b int, q numeric, r float8, items jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE a text; v text; l text; i text; c bigint; x text := 'ok'; s text := '00000000-0000-0000-0000-00000000005' || (1 + n % 4); y text := CASE n % 3 WHEN 0 THEN 'CREDIT' ELSE 'CASH' END; BEGIN
  SELECT p.bill_id, p.id, p.linked_product_id INTO v, l, i FROM purchases p WHERE p.deleted_at IS NULL OR r < 0.1 ORDER BY abs(split_part(substr(p.id, 2), '-', 1)::int - b), p.id LIMIT 1;
  SELECT count(*) INTO c FROM purchases p WHERE p.bill_id = v AND p.deleted_at IS NULL;
  BEGIN
    IF n < 60 OR k <= 4 THEN a := 'buy';  PERFORM buy('B' || n, items, s, y);
    ELSIF k <= 6 THEN a := 'edit bill';
      x := rebuy(v, (SELECT jsonb_agg(CASE WHEN r > 0.7 AND o = 1 THEN li(other_item(v, 'P' || (1 + b % 30), p.linked_product_id)) ELSE li(p.linked_product_id) END ORDER BY o) FROM (SELECT z.*, row_number() OVER (ORDER BY z.id) o FROM purchases z WHERE z.bill_id = v AND z.deleted_at IS NULL) p WHERE o < c OR r < 0.95), q, s, y)::text;
    ELSIF k = 7 THEN a := 'edit line';  PERFORM edit_purchase(l, t(), CASE WHEN r > 0.8 THEN other_item(v, 'P' || (1 + b % 30), i) ELSE i END, s, q, q * 11, CASE WHEN r < 0.6 THEN 11 END, y, '2026-12-06', 'x', 'x');
    ELSIF k = 8 THEN a := 'delete';  x := delete_purchase(t(), CASE WHEN r < 0.05 THEN 'none' ELSE l END, r < 0.7)::text;
    ELSIF k = 9 THEN a := 'preturn';  PERFORM process_purchase_return('PR' || n, t(), CASE WHEN r < 0.8 THEN l END, s::uuid, 'x', i, i, LEAST(q, 5), 5, q * 5, 'x', '2026-12-05', w());
    ELSIF k = 10 THEN a := 'write-off';  SELECT z.id::text INTO v FROM product_batches z WHERE z.tenant_id = t() AND (z.qty_remaining > 0 OR r < 0.2) ORDER BY abs(hashtext(z.product_id || z.unit_cost || z.qty_received || z.received_date || COALESCE(z.purchase_id, '')) % 1000 - b), z.product_id, z.purchase_id LIMIT 1;
      x := write_off_batch(CASE WHEN r < 0.05 THEN md5('none') ELSE v END, t(), 'x')::text;
    ELSIF k = 11 OR r < 0.5 THEN a := 'sale';  PERFORM sale('N' || n, items);
    ELSE a := 'edit sale';  SELECT z.id INTO v FROM sales z ORDER BY abs(substr(z.id, 2)::int - b), z.id LIMIT 1;  PERFORM edit(v, items); END IF;
  EXCEPTION WHEN OTHERS THEN x := SQLSTATE || ' ' || SQLERRM; END;
  INSERT INTO said VALUES (n, a, x);
END $$;
DO $$ DECLARE d record; BEGIN
  FOR d IN SELECT * FROM todo ORDER BY n LOOP PERFORM buy_one(d.n, d.k, d.b, d.q, d.r, d.items);  COMMIT; END LOOP;
END $$;
SQL
  sed -n "/^SELECT 'said'/,\$p" "$DIR/six.sql"
  echo "SELECT 'gone', id, deleted_at IS NOT NULL, bill_id, payment_type, date FROM purchases ORDER BY 2;"
  echo "SELECT 'expense', category, amount, payment_method, note FROM expenses ORDER BY 2, 5, 3;"
} | sed "s/reason, warehouse_id FROM movement_log/regexp_replace(reason, 'batch [0-9a-f-]*', 'batch'), warehouse_id FROM movement_log/" > "$DIR/buys.sql"
buys() { $PSQL -f "$DIR/buys.sql" > "$DIR/buys.$1" 2> "$DIR/err" && [ ! -s "$DIR/err" ] || die "4. $(head -5 "$DIR/err")"
  [ "$($PSQL -c "SELECT count(*) FROM (SELECT FROM product_batches WHERE purchase_id IS NOT NULL GROUP BY product_id, received_date, created_at HAVING count(*) > 1) z")" = 0 ] || die "4. two batches of one product with one date and time"
  LC_ALL=C sort -o "$DIR/buys.$1" "$DIR/buys.$1"; }   # equal rows come in any order

$PSQL <<'SQL'
-- both calls of a pair are for document e; n is the call's own number
CREATE TABLE answers (e bigint, what text, answer text);
CREATE FUNCTION act(p_what text, e bigint, n bigint) RETURNS text LANGUAGE plpgsql AS $$ BEGIN
  CASE p_what
    WHEN 'void X' THEN PERFORM void_sale('X' || e, 'x', u());
    WHEN 'void Q' THEN PERFORM void_sale('Q' || e, 'x', u());
    WHEN 'void D' THEN PERFORM void_sale('D' || e, 'x', u());
    WHEN 'void U' THEN PERFORM void_sale('U' || e, 'x', u());
    WHEN 'unvoid U' THEN PERFORM unvoid_sale('U' || e, NULL, u());
    WHEN 'undo Q' THEN PERFORM reverse_sales_return('QR' || e, t());
    WHEN 'return X' THEN PERFORM ret('XR' || n, 'X' || e, mix(e, 0));
    WHEN 'return V' THEN PERFORM ret('RT' || e, 'V' || e, mix(e, 0));       -- the same return id
    WHEN 'dispatch D' THEN PERFORM dispatch_sale('D' || e, u());
    WHEN 'make' THEN RETURN complete_production_order(oid_of(e), t()) ->> 'success';
    WHEN 'edit X' THEN PERFORM edit('X' || e, (SELECT jsonb_agg(z || '{"quantity": 3}') FROM jsonb_array_elements(mix(e, 0)) z));
    WHEN 'edit V' THEN PERFORM edit('V' || e, (SELECT jsonb_agg(z || '{"quantity": 3}') FROM jsonb_array_elements(mix(e, 0)) z));
    WHEN 'sale N' THEN PERFORM sale('N' || e, mix(e, 0));                   -- the same bill id
    WHEN 'damage' THEN PERFORM record_van_damage('V1', 'P' || e / 2 % 60, 1, 'x', p_tenant_id => t());
    -- the purchase bill B, 5 each of two items
    WHEN 'delete B' THEN IF (delete_purchase(t(), 'B' || e || '-1', true) ->> 'deleted_lines')::int = 0 THEN RETURN 'already'; END IF;
    WHEN 'delete B2' THEN IF (delete_purchase(t(), 'B' || e || '-2', true) ->> 'deleted_lines')::int = 0 THEN RETURN 'already'; END IF;   -- by its other line
    WHEN 'edit B' THEN PERFORM rebuy('B' || e, mix(e, 0), 7);
    WHEN 'preturn B' THEN PERFORM process_purchase_return('PR' || n, t(), 'B' || e || '-1', NULL, 'x', mix(e, 0) -> 0 ->> 'id', 'x', 5, 5, 25, 'x', '2026-12-05', w());
    WHEN 'writeoff B' THEN IF (write_off_batch((SELECT id::text FROM product_batches WHERE purchase_id = 'B' || e || '-1'), t(), 'x') ->> 'written_off')::numeric = 0 THEN RETURN 'already'; END IF;
    -- one customer, four credit bills of 100 with 250 paid on account
    WHEN 'void K1' THEN PERFORM void_sale('K1-' || e, 'x', u());
    WHEN 'delete K1' THEN PERFORM delete_sale('K1-' || e, t(), u());
    WHEN 'delete X' THEN PERFORM delete_sale('X' || e, t(), u());
    WHEN 'void K2' THEN PERFORM void_sale('K2-' || e, 'x', u());
    WHEN 'unvoid K4' THEN PERFORM unvoid_sale('K4-' || e, 0, u());
    WHEN 'undo K3' THEN PERFORM reverse_sales_return('KR-' || e, t());
    WHEN 'edit K2' THEN PERFORM edit_sale('K2-' || e, mix(e, 0), 100, p_shop_id => 'C' || e, p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_paid_amount => 0, p_user_id => u(), p_tenant_id => t());
    WHEN 'pay K2' THEN PERFORM settle_sale_payment('K2-' || e, 30, t(), 'CASH', '2026-12-07');
    WHEN 'pay K' THEN PERFORM settle_client_payment('CP' || n, t(), 'C' || e, 30, '2026-12-07', 'CASH');
    WHEN 'sale K' THEN PERFORM process_sale('KN' || n, 'C' || e, mix(e, 1), 100, 'CREDIT', 'UNPAID', '2026-12-08', u(), p_tenant_id => t(), p_paid_amount => 0);
  END CASE;
  RETURN 'ok';
END $$;
CREATE FUNCTION same_turn(p_apart int DEFAULT 0) RETURNS void LANGUAGE plpgsql AS $$
DECLARE n bigint := nextval('turn'); e bigint := n / 2 * 2; me text; a text; BEGIN
  SELECT CASE WHEN n % 2 = 0 THEN one ELSE two END INTO me FROM pair;
  WHILE (SELECT last_value FROM turn) < e + 1 LOOP EXIT WHEN clock_timestamp() > now() + interval '2 seconds'; END LOOP;   -- both start together
  -- or one of them up to p_apart ms later: evenly spread over the documents, as often the one as the other
  IF p_apart > 0 THEN PERFORM pg_sleep(GREATEST(0, (CASE WHEN n % 2 = 0 THEN 1 ELSE -1 END) * ((e / 2 * 7) % 30 - 14.5)) / 15 * p_apart / 1000.0); END IF;
  BEGIN a := act(me, e, n);
  EXCEPTION WHEN deadlock_detected THEN DECLARE d text; c text; BEGIN
      GET STACKED DIAGNOSTICS d = PG_EXCEPTION_DETAIL, c = PG_EXCEPTION_CONTEXT;  INSERT INTO failed VALUES (SQLSTATE, concat_ws(E'\n', me, d, c));  a := 'deadlock'; END;
    WHEN raise_exception OR check_violation OR unique_violation THEN a := SQLERRM; END;
  INSERT INTO answers VALUES (e, me, a);
END $$;
SQL
# the customer side, off unless wanted: balance, payments spread over the bills
{ echo 'SET client_min_messages = warning;'
  ref _recalc_outstanding_for_client _trg_sales_returns_recalc_outstanding
  for f in _client_balance _fifo_replay_client_payments _trg_payments_recalc_outstanding _trg_sales_recalc_outstanding settle_client_payment settle_sale_payment; do def $f 20270132_collections_are_receipts.sql; done
  for f in settle_client_payment settle_sale_payment; do same_shop $f; done
} > "$DIR/client.sql"
$PSQL -v j="$(cat "$REF/prod-tables.json")" <<'SQL'
CREATE TEMP TABLE j AS SELECT :'j'::jsonb -> 'tables' -> 'client_payments' AS t;
DO $$ BEGIN
  EXECUTE (SELECT format('CREATE TABLE public.client_payments (%s, PRIMARY KEY (id))', string_agg(format('%I %s %s', c ->> 'name', replace(c ->> 'type', 'ARRAY', 'text[]'), CASE WHEN c ->> 'default' ~ 'nextval|current_tenant' THEN '' ELSE 'DEFAULT ' || (c ->> 'default') END), ', ')) FROM j, jsonb_array_elements(t -> 'columns') c);
END $$;
ALTER TABLE client_payments ADD COLUMN IF NOT EXISTS allocated_to jsonb, ADD COLUMN IF NOT EXISTS for_sale_id text, ADD COLUMN IF NOT EXISTS for_bills text[];
ALTER TABLE sales ADD COLUMN IF NOT EXISTS receipt_paid numeric DEFAULT 0;
CREATE INDEX ON client_payments (client_id);  CREATE INDEX ON sales ("shopId");  CREATE INDEX ON sales_returns (client_id);
SQL
$PSQL -f "$DIR/client.sql" 2> "$DIR/err" || die "1. $(cat "$DIR/err")"
LIVE7="SELECT string_agg(left(md5(prosrc), 8), ' ' ORDER BY proname) FROM pg_proc WHERE proname IN ('_client_balance', '_fifo_replay_client_payments', '_recalc_outstanding_for_client', '_trg_payments_recalc_outstanding', '_trg_sales_recalc_outstanding', 'settle_client_payment', 'settle_sale_payment')"
[ "$($PSQL -c "$LIVE7")" = "42366ab8 e5691161 1bc22ac4 3985fab5 3cda38fc 08a42482 4568aea7" ] || die "1. the customer side is not production's: $($PSQL -c "$LIVE7")"
echo "ok 1  so is the customer side"
$PSQL <<'SQL'
CREATE TRIGGER trg_sales_outstanding AFTER INSERT OR DELETE OR UPDATE ON sales FOR EACH ROW EXECUTE FUNCTION _trg_sales_recalc_outstanding();
CREATE TRIGGER trg_payments_outstanding AFTER INSERT OR DELETE OR UPDATE ON client_payments FOR EACH ROW EXECUTE FUNCTION _trg_payments_recalc_outstanding();
CREATE TRIGGER trg_sales_returns_outstanding AFTER INSERT OR DELETE OR UPDATE ON sales_returns FOR EACH ROW EXECUTE FUNCTION _trg_sales_returns_recalc_outstanding();
CREATE PROCEDURE clients_on(p boolean) LANGUAGE plpgsql AS $$ DECLARE r record; BEGIN
  FOR r IN SELECT tgrelid::regclass AS t, tgname FROM pg_trigger WHERE tgname IN ('trg_sales_outstanding', 'trg_payments_outstanding', 'trg_sales_returns_outstanding') LOOP
    EXECUTE format('ALTER TABLE %s %s TRIGGER %I', r.t, CASE WHEN p THEN 'ENABLE' ELSE 'DISABLE' END, r.tgname); END LOOP;
END $$;
CALL clients_on(false);
CREATE PROCEDURE set_clients() LANGUAGE plpgsql SET enable_seqscan = off AS $$ DECLARE e int; BEGIN
  TRUNCATE clients, client_payments;
  FOR e IN SELECT generate_series(2, 600, 2) LOOP
    INSERT INTO clients (id, tenant_id, name) VALUES ('C' || e, t(), 'C' || e);
    PERFORM process_sale('K' || i || '-' || e, 'C' || e, mix(e, i % 2), 100, 'CREDIT', 'UNPAID', '2026-12-0' || i, u(), p_tenant_id => t(), p_paid_amount => 0) FROM generate_series(1, 4) i;
    PERFORM settle_client_payment('CP0-' || e, t(), 'C' || e, 250, '2026-12-05', 'CASH');
    PERFORM process_sales_return('KR-' || e, t(), 'K3-' || e, NULL, 'C' || e, 'C', mix(e, 0), 1, 'r', '2026-12-06');
    PERFORM void_sale('K4-' || e, 'x', u());
  END LOOP;
END $$;
SQL

# at_once "one" "two" DATA: 300 documents, each called by both at the same moment
ready() {
  $PSQL -c "CALL set_pair('${3%:*}', '${3#*:}')" -c "TRUNCATE answers" -c "SELECT count(buy('B' || n, mix(n, 0))::text) FROM generate_series(2, 601) n WHERE '$3' = 'buy:buy'" > /dev/null
  $PSQL -c "UPDATE pair SET one = '$1', two = '$2'"
  [ "$3" != sale:sale ] || $PSQL -c "CALL set_clients()"
  $PSQL -c "VACUUM ANALYZE"
  $PSQL -c "$TOTAL" > "$DIR/t0"
  $PSQL -c "ALTER SEQUENCE turn RESTART 2"
  echo "SELECT same_turn();" > "$DIR/turn.sql"
}
at_once() { ready "$@"
  "$BIN/pgbench" -n -c 2 -j 2 -t 300 -f "$DIR/turn.sql" -h 127.0.0.1 -p "$PORT" -U postgres postgres > "$DIR/bench" 2>&1 || die "$1 with $2: $(grep -m3 -i error "$DIR/bench")"
  $PSQL -c "$TOTAL" > "$DIR/t1"
}
# the units each pair may move, whichever of the two is first; on the batches the same, but for production: it
# makes a batch and draws no material from one
same() { while IFS='|' read -r A B D WANT BATCH; do
    at_once "$A" "$B" "$D"
    # one of the two goes through: what that one moves
    [ "$WANT" != one ] || WANT=$($PSQL -c "SELECT -sum(CASE WHEN n <> 1 THEN 100000 WHEN what LIKE 'delete%' THEN 10 ELSE 5 END) FROM (SELECT e, min(what) FILTER (WHERE answer = 'ok') AS what, count(*) FILTER (WHERE answer = 'ok') AS n FROM answers GROUP BY e) z")
    # a bill with a return cannot be edited; one that was edited first can be returned
    [ "$WANT" != edits ] || WANT=$($PSQL -c "SELECT 600 - 4 * count(*) FROM answers WHERE what = 'edit V' AND answer = 'ok'")
    [ "$WANT" != live ] || WANT=$($PSQL -c "SELECT -2 * count(*) FROM sales WHERE id LIKE 'U%' AND voided_at IS NULL AND substr(id, 2)::int % 2 = 0 AND substr(id, 2)::int BETWEEN 2 AND 601")
    echo "$A + $B|$WANT|${BATCH:-$WANT}|$(paste -d'|' "$DIR/t0" "$DIR/t1" | awk -F'|' '{ print $4 - $1 "|" $5 - $2 "|" $6 - $3 }')|$($PSQL -c "SELECT count(*) FROM failed")"
    $PSQL -c "SELECT what, answer, count(*) FROM answers GROUP BY 1, 2 ORDER BY 1, 2" > "$DIR/answers.$1.$(echo "$A.$B" | tr ' ' _)"
  done <<'LIST'
void X|void X|void:void|600
unvoid U|unvoid U|unvoid:unvoid|-600
undo Q|undo Q|undo:undo|-600
make|make|make:make|-300|300
return V|return V|return:return|600
void X|return X|void:void|600
void Q|undo Q|undo:undo|0
void D|dispatch D|dispatch:dispatch|0
void U|unvoid U|unvoid:unvoid|live
edit X|edit X|void:void|-1200
return V|edit V|return:return|edits
void X|edit X|void:void|600
delete X|delete X|void:void|600
delete X|void X|void:void|600
sale N|sale N|sale:sale0|-600
damage|damage|sale:sale0|-600|0
delete B|delete B|buy:buy|one
delete B|delete B2|buy:buy|one
edit B|edit B|buy:buy|1200
delete B|edit B|buy:buy|-3000
delete B|preturn B|buy:buy|one
delete B|writeoff B|buy:buy|one
preturn B|preturn B|buy:buy|one
edit B|preturn B|buy:buy|-300
writeoff B|writeoff B|buy:buy|one
LIST
}
off() { awk -F'|' '$2 != $4 || $2 != $5 || $3 != $6 { print }' "$1"; }
# the twelve as they are, to put them back
TEXTS="SELECT pg_get_functiondef(oid) || ';' FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ($TEN) ORDER BY proname"
customers() { $PSQL -c "CALL clients_on(true)"
  n=$1; shift;  for p in "$@"; do
    at_once "${p%:*}" "${p#*:}" sale:sale
    echo "$p|$($PSQL -c "SELECT count(*) FROM failed")|$($PSQL -c "SELECT count(*) FROM clients WHERE outstanding_balance IS DISTINCT FROM _client_balance(tenant_id, id)")"
    [ "$($PSQL -c "SELECT count(*) FROM answers WHERE answer NOT IN ('ok', 'deadlock')")" = 0 ] || die "5. $p: $($PSQL -c "SELECT DISTINCT what, answer FROM answers WHERE answer NOT IN ('ok', 'deadlock') LIMIT 3")"
    case "$n $p" in "1 delete K1:"*) [ "$($PSQL -c "SELECT count(*) FROM failed")" = 0 ] || die "5. $p locked each other out";; esac
  done; $PSQL -c "CALL clients_on(false)"; }

# ---- 2. with 20270272 alone
for f in 20270261_first_sales_at_once 20270262_first_stock_at_once 20270265_stock_rows_in_one_order; do $PSQL -1 -f "$MIG/$f.sql" 2> "$DIR/err" || die "2. $(cat "$DIR/err")"; done
$PSQL -1 -f "$N" > "$DIR/err" 2>&1 && die "3. it ran without 20270272"
grep -q 'apply 20270272 first' "$DIR/err" || die "3. $(cat "$DIR/err")"
$PSQL -c "$DEFS" > "$DIR/defs0"
$PSQL -1 -f "$M" 2> "$DIR/err" || die "2. $(cat "$DIR/err")"
same before > "$DIR/s0"
for a in 'void X + void X' 'unvoid U + unvoid U' 'undo Q + undo Q' 'make + make' 'void Q + undo Q' 'delete B + preturn B'; do off "$DIR/s0" | grep -qF "$a|" || die "2. the fault did not show: $a"; done
six before
buys before
for a in buy 'edit bill' 'edit line' delete preturn write-off sale 'edit sale'; do
  [ "$(grep -cE "^said\|[0-9]+\|$a\|(ok|\{)" "$DIR/buys.before")" -ge 25 ] || die "4. too few $a: $(grep -E "^said\|[0-9]+\|$a\|" "$DIR/buys.before" | head -5)"
done
PAIRS="writeoff:preturn pdelete:pdelete pdelete:pedit pedit:pedit";  all_pairs > "$DIR/q0"
$PSQL -c "$TEXTS" > "$DIR/as_before.sql"

# ---- 3. the migration
$PSQL -c "$DEFS" > "$DIR/defs1"
$PSQL -c "DO \$x\$ BEGIN EXECUTE replace(pg_get_functiondef('process_sales_return'::regproc), 'This bill is voided', 'The bill is voided'); END \$x\$"
$PSQL -c "$DEFS" > "$DIR/defs.other"
$PSQL -1 -f "$N" > "$DIR/err" 2>&1 && die "3. it changed a body it was not written for"
grep -q 'not the body this was written for' "$DIR/err" || die "3. $(cat "$DIR/err")"
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs.other" || die "3. a refused run changed something"
$PSQL -c "DO \$x\$ BEGIN EXECUTE replace(pg_get_functiondef('process_sales_return'::regproc), 'The bill is voided', 'This bill is voided'); END \$x\$"
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs1" || die "3. not put back"
$PSQL -1 -f "$N" 2> "$DIR/notes" || die "3. $(cat "$DIR/notes")"
[ "$(grep -c 'held first' "$DIR/notes")" = 12 ] || die "3. $(cat "$DIR/notes")"
$PSQL -c "$DEFS" > "$DIR/defs2"
$PSQL -1 -f "$N" 2> "$DIR/notes" || die "3. $(cat "$DIR/notes")"
[ "$(grep -c 'already has it' "$DIR/notes")" = 12 ] || die "3. $(cat "$DIR/notes")"
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs2" || die "3. a second run changed something"
[ "$($PSQL <<'SQL'
SELECT count(*) FROM (VALUES
  ('void_sale', E'  SELECT * INTO v_sale FROM public.sales WHERE id = p_id;\n'),
  ('unvoid_sale', E'  SELECT * INTO v_sale FROM public.sales WHERE id = p_id;\n'),
  ('unvoid_sale', E'    RAISE EXCEPTION ''Access denied'';\n  END IF;\n'),
  ('reverse_sales_return', E'  IF NOT FOUND THEN RAISE EXCEPTION ''Return % not found'', p_return_id; END IF;\n'),
  ('process_sales_return', E'  IF p_sale_id IS NOT NULL AND jsonb_typeof(p_items) = ''array'' THEN\n    SELECT CASE WHEN jsonb_typeof(s.items) = ''array'' THEN s.items END\n'),
  ('process_sales_return', E'  -- A voided bill already brought back every unit not returned before it\n'),
  ('process_sales_return', E'    v_ql_found := FOUND;\n')
) a(fn, txt) JOIN pg_proc p ON p.proname = a.fn WHERE length(p.prosrc) - length(replace(p.prosrc, a.txt, '')) = length(a.txt);
SQL
)" = 7 ] || die "3. a text that a waiting migration looks for is gone"
# they also ask by their own number whether they are in already: no body may name one of them
[ "$($PSQL -c "SELECT count(*) FROM pg_proc WHERE proname IN ($TEN) AND prosrc ~ '202702(2[0-9]|3[0-57-9]|4[0-9]|5[0-9])'")" = 0 ] || die "3. a body names a waiting migration by its number"
echo "ok 3  twelve functions, one place each; wants 20270272 first and its bodies; run twice; grants kept"

# ---- 4. nothing else changed
six after
cmp "$DIR/six.before" "$DIR/six.after" || die "4. $(diff "$DIR/six.before" "$DIR/six.after" | head)"
buys after
cmp "$DIR/buys.before" "$DIR/buys.after" || die "4. $(diff "$DIR/buys.before" "$DIR/buys.after" | head)"
echo "ok 4  4,000 operations one after another: all $(cat "$DIR/six.after" "$DIR/buys.after" | wc -l | tr -d ' ') rows and answers the same"

# ---- 2. again, with it
same after > "$DIR/s1"
echo "      300 documents, both calls at once. Units on the shelf / on batches: right, moved, deadlocks | the same with 20270274"
paste -d'|' "$DIR/s0" "$DIR/s1" | awk -F'|' '{ printf "      %-24s %5s/%-5s %5s/%-5s %3d | %5s/%-5s %5s/%-5s %3d\n", $1, ($2 < -9999 ? "one" : $2), ($3 < -9999 ? "one" : $3), $4, $6, $7, $9, $10, $11, $13, $14 }'
[ -z "$(off "$DIR/s1")" ] || die "2. units are off: $(off "$DIR/s1")"
[ -z "$(awk -F'|' '$7 != 0' "$DIR/s1")" ] || die "2. deadlocks: $(cat "$DIR/s1")"
A="$DIR/answers.after"
grep -q "edit X|This bill is cancelled" "$A.void_X.edit_X" && ! grep -q deadlock "$A.void_X.edit_X" || die "2. $(cat "$A.void_X.edit_X")"
[ "$(cat "$A.void_X.void_X")" = "void X|ok|600" ] || die "2. $(cat "$A.void_X.void_X")"
[ "$(cat "$A.return_V.return_V")" = "return V|ok|600" ] || die "2. $(cat "$A.return_V.return_V")"
[ "$(cut -d'|' -f2- "$A.make.make" | tr '\n' ' ')" = "false|300 true|300 " ] || die "2. $(cat "$A.make.make")"
[ "$(sed 's/Return QR[0-9]* not found/gone/' "$A.undo_Q.undo_Q" | awk -F'|' '{ n[$2] += $3 } END { print n["ok"], n["gone"] }')" = "300 300" ] || die "2. $(head "$A.undo_Q.undo_Q")"
echo "ok 2  each document done once; the second call gets the answer it gets when it comes later"

# ---- 5. two bills of one customer
$PSQL -c "$TEXTS" > "$DIR/as_after.sql"
use() { $PSQL -f "$DIR/as_$([ $1 = 0 ] && echo before || echo after).sql" 2> "$DIR/err" || die "5. $(cat "$DIR/err")"; }
for k in 0 1; do use $k;  customers $k "delete K1:void K1" "delete K1:delete K1" "delete K1:void K2" "delete K1:unvoid K4" "delete K1:undo K3" "void K1:void K2" "void K1:pay K" "void K1:sale K" "void K1:undo K3" "void K1:unvoid K4" "unvoid K4:pay K" "unvoid K4:sale K" "undo K3:pay K" "undo K3:sale K" "void K1:edit K2" "void K1:pay K2" "unvoid K4:edit K2" "unvoid K4:pay K2" "undo K3:edit K2" "undo K3:pay K2" "undo K3:unvoid K4" "sale K:edit K2" "sale K:pay K2" > "$DIR/c$k"; done
[ "$(cat "$DIR/c0" "$DIR/c1" | awk -F'|' 'NF == 3 && $2 != "" && $3 != ""' | wc -l | tr -d ' ')" = 46 ] || die "5. a pair was not counted"
# How often two calls started together leave a balance off hangs on how busy the machine is. So the pairs that
# have one off are counted again with starts up to 15 ms apart, evenly spread: that counts how long the one can
# disturb the other. 8 times 300 documents, and the bodies change every 30: both meet the same machine.
# Counted for 300 documents, the migration may have 20 more; 30 more is a slip.
cat "$DIR/c0" "$DIR/c1" | awk -F'|' '$3 > 0 && !had[$1]++ { print $1 }' > "$DIR/again"
$PSQL -c "CALL clients_on(true)"
: > "$DIR/turns"
while read -r p; do for i in 1 2 3 4 5 6 7 8; do
  ready "${p%:*}" "${p#*:}" sale:sale;  echo "SELECT same_turn(15);" > "$DIR/turn.sql"
  for b in 0 1 2 3 4 5 6 7 8 9; do use $(((b + i) % 2))
    "$BIN/pgbench" -n -c 2 -j 2 -t 30 -f "$DIR/turn.sql" -h 127.0.0.1 -p "$PORT" -U postgres postgres > "$DIR/bench" 2>&1 < /dev/null || die "5. $p: $(grep -m3 -i error "$DIR/bench")"; done
  echo "$p|$($PSQL -c "SELECT count(*) FILTER (WHERE k = 0), count(*) FILTER (WHERE k = 1) FROM (SELECT ((substr(id, 2)::int - 2) / 60 + $i) % 2 AS k FROM clients WHERE outstanding_balance IS DISTINCT FROM _client_balance(tenant_id, id)) z")" >> "$DIR/turns"
done; done < "$DIR/again"
$PSQL -c "CALL clients_on(false)"
use 1;  $PSQL -c "$DEFS" | cmp -s - "$DIR/defs2" || die "5. not the migration's bodies"
echo "      one customer, 300 pairs, deadlocks and balances off: 20270272 alone | with 20270274"
paste -d'|' "$DIR/c0" "$DIR/c1" | awk -F'|' '{ printf "      %-22s %4d %4d | %4d %4d\n", $1, $2, $3, $5, $6 }'
awk -F'|' '{ a[$1] += $2; b[$1] += $3 } END { for (p in a) printf "%s|%.0f|%.0f\n", p, a[p] / 4, b[p] / 4 }' "$DIR/turns" > "$DIR/off"
awk -F'|' '{ printf "      %-22s balances off, 0 to 15 ms apart: %4d | %4d\n", $1, $2, $3 }' "$DIR/off"
[ -z "$(awk -F'|' '$3 > $2 + 20' "$DIR/off")" ] || die "5. a customer's balance is off more often than before"
echo "ok 5  no customer's balance is off more often than before (never with 20270277); a delete and a void of one bill take turns; the deadlocks left are those of today (20270233 and 20270237 end them)"

# ---- 6. 20270272's pairs
PAIRS="$OLDPAIRS $BUYPAIRS";  all_pairs > "$DIR/p1"
echo "      deadlocks in 300 pairs: 20270272 alone | with 20270274"
while read -r p a; do echo "      $p $a $(awk -v p="$p" '$1 == p { print $2 }' "$DIR/p1")"; done < "$DIR/q0"
[ "$(awk '{ a += $2 } END { print a }' "$DIR/p1")" = 0 ] || { cat "$DIR"/why.*; die "6. $(awk '$2 > 0' "$DIR/p1")"; }
echo "ok 6  no deadlock in $(wc -l < "$DIR/p1" | tr -d ' ') pairs of kinds"

# ---- 7. undone
$PSQL -1 -f "$HERE/stock_rows_in_one_order_2_undo.sql" > "$DIR/err" 2>&1 && die "7. 20270272 was undone alone"
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs2" || die "7. a refused undo changed something"
U="$HERE/same_document_waits_undo.sql";  U265="$HERE/stock_rows_in_one_order_undo.sql";  U262="$HERE/first_stock_at_once_undo.sql"
refused() { $PSQL -1 -f "$1" > "$DIR/err" 2>&1 && die "7. $1 ran too early"; grep -q 'still in: undo them first' "$DIR/err" || die "7. $(cat "$DIR/err")"; $PSQL -c "$DEFS" | cmp -s - "$DIR/$2" || die "7. a refused undo changed something"; }
refused "$U265" defs2;  refused "$U262" defs2
$PSQL -1 -f "$U" 2> "$DIR/err" || die "7. $(cat "$DIR/err")"
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs0" || die "7. undo is not exact"
$PSQL -1 -f "$U" 2> "$DIR/err" || die "7. $(cat "$DIR/err")"
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs0" || die "7. a second undo changed something"
$PSQL -c "$BODIES" | cmp -s - "$DIR/live" || die "7. not production's bodies"
refused "$U262" defs0
$PSQL -1 -f "$M" 2> "$DIR/err" || die "7. $(cat "$DIR/err")";  $PSQL -c "$DEFS" > "$DIR/defs272"
refused "$U265" defs272;  refused "$U262" defs272        # 20270272 alone
$PSQL -1 -f "$HERE/stock_rows_in_one_order_2_undo.sql" 2> "$DIR/err" || die "7. $(cat "$DIR/err")"
$PSQL -1 -f "$U265" 2> "$DIR/err" || die "7. $(cat "$DIR/err")";  $PSQL -1 -f "$U262" 2> "$DIR/err" || die "7. $(cat "$DIR/err")"
[ "$($PSQL -c "SELECT count(*) FROM pg_proc WHERE prosrc ~ '202702(62|65|72|74)'")" = 0 ] || die "7. a part of the set is left"
echo "ok 7  undone exactly, together with 20270272, whose own undo refuses alone; run twice; then 20270265, then 20270262, which refuse any earlier"
echo "ALL OK"
