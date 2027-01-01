#!/bin/sh
# 20270315 (a credit bill with payments on it cannot be made a cash bill) on a throwaway copy of
# production's functions, built by scripts/rules-db/replay.sh. Never on Supabase.
#
#   1. the fault: part paid at the counter, then edited to cash: the cash book has that part twice
#   2. refused, nothing written: paid at the counter or with Record payment, to Cash or UPI, whatever
#      is typed; the client taken off or changed, also with a payment of Collect payment on the bill
#   3. both ways out give the bill once: Collect payment for the rest; the payment deleted, then edited
#   4. not stopped, and the same rows as without the guard: plain edits of cash and credit bills, an
#      unpaid credit bill to cash, a ticked payment to cash, another client on credit, no client,
#      cash to credit, void and un-void, a return, an invoice, a sale sent twice, new payments spread
#   5. stands aside in a restore
#   6. apps cannot call it, no other function changed, run twice, check file, undone
#
#   supabase/tests/credit_bill_payments_guard_local.sh [port, default 54383]
#   READY=1 ... [port]    on a copy of the database "rules" that is up there already (one with more migrations in it)
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/../.." && pwd)
PORT=${1:-54383}
BIN=/Applications/Postgres.app/Contents/Versions/17/bin; DB=rules
DIR=$(mktemp -d "${TMPDIR:-/tmp}/creditguard.XXXXXX")
if [ -n "${READY:-}" ]; then
  DB=creditguard
  "$BIN/createdb" -h 127.0.0.1 -p "$PORT" -U postgres -T rules "$DB"
  trap '"$BIN/dropdb" -h 127.0.0.1 -p "$PORT" -U postgres "$DB"; rm -rf "$DIR"' EXIT INT TERM
else
  export RULES_DB_DIR="$DIR/db"
  trap 'sh "$ROOT/scripts/rules-db/replay.sh" stop >/dev/null 2>&1 || true; rm -rf "$DIR"' EXIT INT TERM
  sh "$ROOT/scripts/rules-db/replay.sh" "$PORT" >/dev/null
fi
q() { PGOPTIONS="-c client_min_messages=warning" "$BIN/psql" -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d "$DB" "$@"; }
die() { echo "FAIL $*" >&2; exit 1; }
M="$ROOT/supabase/migrations/20270315_credit_bill_payments_guard.sql"; UNDO="$HERE/credit_bill_payments_guard_undo.sql"
q -1 -f "$UNDO"   # the copy has every migration in it; back to the day before this one
OTHERS="SELECT md5(string_agg(pg_get_functiondef(p.oid) || COALESCE(p.proacl::text, ''), '' ORDER BY p.oid)) FROM pg_proc p WHERE pronamespace = 'public'::regnamespace AND prokind = 'f' AND proname <> 'refuse_credit_bill_payments_twice'"
WAS=$(q -c "$OTHERS")

q <<'SQL' >/dev/null
SET client_min_messages = warning;
ALTER TABLE public.audit_log ADD COLUMN IF NOT EXISTS deleted_at timestamptz;   -- the copy's stand-in has not got it
DROP SCHEMA IF EXISTS t CASCADE;  CREATE SCHEMA t;
CREATE FUNCTION t.id(n text) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT md5('guard shop ' || n)::uuid $$;
INSERT INTO public.tenants (id, name, plan, status) VALUES (t.id('a'), 'a', 'FREE', 'TRIAL');
INSERT INTO public.users (id, tenant_id, roles) VALUES (t.id('owner')::text, t.id('a'), '{OWNER}');
DELETE FROM public.inventory_locations WHERE tenant_id = t.id('a');
INSERT INTO public.inventory_locations (id, tenant_id, name, type, created_at) VALUES (t.id('main'), t.id('a'), 'Main', 'WAREHOUSE', '2025-01-01');
INSERT INTO public.clients (id, tenant_id, name) VALUES ('gC1', t.id('a'), 'One'), ('gC2', t.id('a'), 'Two');
INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice", stock) VALUES ('gP', t.id('a'), 'Rice', 30, 50, 0);
INSERT INTO public.accounts (id, tenant_id, name, type, is_default, opening_balance) SELECT 'g' || k, t.id('a'), k, k, true, 0 FROM unnest('{CASH,UPI,BANK}'::text[]) k;
INSERT INTO public.gl_accounts (tenant_id, code, name, type, category, normal_balance)
  SELECT t.id('a'), c, c, 'ASSET', 'x', 'DEBIT' FROM unnest('{1000,1010,1020,1030,1100,1200,1250,2000,2100,2200,4000,4100,4900,5000,5100}'::text[]) c;
CREATE FUNCTION t.items(n numeric DEFAULT 10) RETURNS jsonb LANGUAGE sql AS $$ SELECT jsonb_build_array(jsonb_build_object('id', 'gP', 'quantity', n, 'name', 'Rice', 'rate', 50)) $$;
-- what a shop does. B is the bill looked at, 500 on 29 Dec
CREATE FUNCTION t.sale(id text, paid numeric, method text, client text DEFAULT 'gC1', total numeric DEFAULT 500, d text DEFAULT '2026-12-29') RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM public.process_sale(p_id => id, p_shop_id => client, p_items => t.items(total / 50), p_total_amount => total, p_paid_amount => paid, p_payment_method => method,
    p_payment_status => CASE WHEN paid >= total THEN 'PAID' WHEN paid > 0 THEN 'PARTIAL' ELSE 'UNPAID' END, p_date => d, p_user_id => t.id('owner'), p_tenant_id => t.id('a'), p_location_id => t.id('main')); END $$;
CREATE FUNCTION t.edit(paid numeric, method text, client text DEFAULT 'gC1', total numeric DEFAULT 500) RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM public.edit_sale(p_id => 'B', p_items => t.items(total / 50), p_total_amount => total, p_payment_method => method, p_payment_status => 'PAID', p_paid_amount => paid,
    p_date => '2026-12-29', p_shop_id => client, p_user_id => t.id('owner'), p_tenant_id => t.id('a')); END $$;
CREATE FUNCTION t.record(a numeric) RETURNS void LANGUAGE plpgsql AS $$ BEGIN PERFORM public.settle_sale_payment(p_sale_id => 'B', p_tenant_id => t.id('a'), p_amount => a, p_method => 'CASH'); END $$;
CREATE FUNCTION t.collect(a numeric, VARIADIC bills text[]) RETURNS void LANGUAGE plpgsql AS $$ BEGIN PERFORM public.settle_client_payment('gR', t.id('a'), 'gC1', a, '2026-12-30', 'CASH', p_bills => bills); END $$;
CREATE FUNCTION t.book() RETURNS text LANGUAGE sql AS $$   -- the cash book, the bill, what the client owes
  SELECT 'cash book ' || (SELECT COALESCE(sum(CASE direction WHEN 'IN' THEN amount ELSE -amount END), 0)::float8 FROM public.account_transactions WHERE tenant_id = t.id('a'))
    || ', bill ' || COALESCE((SELECT concat_ws(' ', "paymentMethod", COALESCE("paidAmount", 0)::float8, "paymentStatus", CASE WHEN voided_at IS NOT NULL THEN 'void' END, COALESCE("shopId", '-')) FROM public.sales WHERE id = 'B'), 'none')
    || ', owes ' || (SELECT string_agg(COALESCE(outstanding_balance, 0)::float8::text, '/' ORDER BY id) FROM public.clients WHERE tenant_id = t.id('a')) $$;
-- everything the shop has, without ids and times that differ from run to run
CREATE FUNCTION t.all_rows() RETURNS text LANGUAGE sql AS $$
  SELECT md5(concat_ws(E'\n', t.book(),
    (SELECT string_agg(concat_ws(' ', id, "shopId", "paymentMethod", "paidAmount", receipt_paid, "totalAmount", "totalCogs", "paymentStatus", voided_at IS NULL, deleted_at IS NULL), ',' ORDER BY id) FROM public.sales WHERE tenant_id = t.id('a')),
    (SELECT string_agg(concat_ws(' ', ref_type, direction, amount, mode, date, note), ',' ORDER BY ref_type, direction, amount, mode, note) FROM public.account_transactions WHERE tenant_id = t.id('a')),
    (SELECT string_agg(concat_ws(' ', amount, deleted_at IS NULL, client_id), ',' ORDER BY amount, client_id) FROM public.client_payments WHERE tenant_id = t.id('a')),
    (SELECT string_agg(concat_ws(' ', product_id, quantity), ',' ORDER BY product_id) FROM public.inventory_balances WHERE tenant_id = t.id('a')),
    (SELECT string_agg(concat_ws(' ', sale_id, paid_amount, payment_status, grand_total, client_id), ',' ORDER BY sale_id, id) FROM public.invoices WHERE tenant_id = t.id('a')),
    (SELECT string_agg(concat_ws(' ', a.code, s.b), ',' ORDER BY a.code) FROM (SELECT account_id, sum(COALESCE(debit, 0) - COALESCE(credit, 0)) b FROM public.gl_lines GROUP BY 1) s JOIN public.gl_accounts a ON a.id = s.account_id AND a.tenant_id = t.id('a')))) $$;
-- does the steps, reads what `see` says and puts everything back. A refused last step: 'refused: ' and
-- the hint, and what the steps before it left must still be there unchanged
CREATE FUNCTION t.try(steps text[], see text DEFAULT 't.book()', sentence boolean DEFAULT false) RETURNS text LANGUAGE plpgsql AS $$
DECLARE s text; r text; h text; w text; b text; n int := cardinality(steps); BEGIN
  PERFORM set_config('request.jwt.claim.sub', t.id('owner')::text, true), set_config('request.jwt.claims', jsonb_build_object('sub', t.id('owner'), 'role', 'authenticated')::text, true);
  BEGIN
    FOR i IN 1 .. n LOOP
      IF i < n THEN EXECUTE 'SELECT ' || steps[i]; CONTINUE; END IF;
      b := t.all_rows();
      BEGIN
        IF steps[i] ~ '^(UPDATE|DELETE|SET)' THEN EXECUTE steps[i]; ELSE EXECUTE 'SELECT ' || steps[i]; END IF;
        SET CONSTRAINTS ALL IMMEDIATE;
        EXECUTE 'SELECT ' || see INTO r;
      EXCEPTION WHEN raise_exception THEN
        GET STACKED DIAGNOSTICS h = PG_EXCEPTION_HINT;
        r := CASE WHEN sentence THEN SQLERRM ELSE 'refused: ' || h END || CASE WHEN t.all_rows() IS DISTINCT FROM b THEN ', but something was written' ELSE '' END;
      END;
    END LOOP;
    RAISE EXCEPTION USING ERRCODE = 'TT000';
  EXCEPTION WHEN SQLSTATE 'TT000' THEN NULL; END;
  RETURN r; END $$;
CREATE FUNCTION t.want(what text, got text, VARIADIC expected text[]) RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  IF got IS NULL OR NOT got = ANY (expected) THEN RAISE EXCEPTION E'FAIL %\ngot:      %\nexpected: %', what, got, array_to_string(expected, E'\n or       '); END IF; END $$;
-- 20270235 puts a rule of its own in edit_sale, asked before this one, with its own words
CREATE FUNCTION t.no(what text, VARIADIC steps text[]) RETURNS void LANGUAGE sql AS $$ SELECT t.want(what, t.try(steps), 'refused: PAYMENTS_ON_CREDIT_BILL', 'refused: CLIENT_MONEY_ON_BILL') $$;
CREATE FUNCTION t.rule235() RETURNS boolean LANGUAGE sql AS $$ SELECT prosrc LIKE '%CLIENT_MONEY_ON_BILL%' FROM pg_proc WHERE oid = 'public.edit_sale'::regproc $$;

-- what must not be stopped, one list of steps a line
CREATE TABLE t.free (n serial, what text, steps text[]);
INSERT INTO t.free (what, steps) VALUES
  ('a cash bill, another amount',              ARRAY['t.sale(''B'', 100, ''CASH'')', 't.edit(500, ''CASH'')']),
  ('a cash bill to UPI',                       ARRAY['t.sale(''B'', 500, ''CASH'')', 't.edit(500, ''UPI'')']),
  ('a cash bill, the client taken off',        ARRAY['t.sale(''B'', 100, ''CASH'')', 't.edit(500, ''CASH'', NULL)']),
  ('a cash bill of no client gets one',        ARRAY['t.sale(''B'', 500, ''CASH'', NULL)', 't.edit(500, ''CASH'')']),
  ('a credit bill, a lower total',             ARRAY['t.sale(''B'', 100, ''CREDIT'')', 't.edit(100, ''CREDIT'', ''gC1'', 400)']),
  ('a credit bill, a higher total',            ARRAY['t.sale(''B'', 100, ''CREDIT'')', 't.edit(100, ''CREDIT'', ''gC1'', 600)']),
  ('an unpaid credit bill to cash',            ARRAY['t.sale(''B'', 0, ''CREDIT'')', 't.edit(500, ''CASH'')']),
  ('an unpaid credit bill, no client, cash',   ARRAY['t.sale(''B'', 0, ''CREDIT'')', 't.edit(500, ''CASH'', NULL)']),
  ('a ticked payment, then cash',              ARRAY['t.sale(''B'', 0, ''CREDIT'')', 't.collect(100, ''B'')', 't.edit(500, ''CASH'')']),
  ('a ticked payment in full, then UPI',       ARRAY['t.sale(''B'', 0, ''CREDIT'')', 't.collect(500, ''B'')', 't.edit(500, ''UPI'')']),
  ('a ticked payment on a cash bill, to UPI',  ARRAY['t.sale(''B'', 0, ''CASH'')', 't.collect(100, ''B'')', 't.edit(500, ''UPI'')']),
  ('a ticked payment on a cash bill, credit',  ARRAY['t.sale(''B'', 0, ''CASH'')', 't.collect(100, ''B'')', 't.edit(100, ''CREDIT'')']),
  ('a paid credit bill to another on credit',  ARRAY['t.sale(''B'', 100, ''CREDIT'')', 't.edit(100, ''CREDIT'', ''gC2'')']),
  ('a credit bill of no client to cash',       ARRAY['t.sale(''B'', 100, ''CREDIT'', NULL)', 't.edit(500, ''CASH'', NULL)']),
  ('a cash bill to credit',                    ARRAY['t.sale(''B'', 0, ''CASH'')', 't.edit(0, ''CREDIT'')']),
  ('credit, cash, credit again',               ARRAY['t.sale(''B'', 0, ''CREDIT'')', 't.edit(0, ''CASH'')', 't.edit(0, ''CREDIT'')']),
  ('void',                                     ARRAY['t.sale(''B'', 100, ''CREDIT'')', 'public.void_sale(''B'', ''x'', t.id(''owner''))']),
  ('un-void',                                  ARRAY['t.sale(''B'', 100, ''CREDIT'')', 'public.void_sale(''B'', ''x'', t.id(''owner''))', 'public.unvoid_sale(''B'', NULL, t.id(''owner''))']),
  ('un-void of a cash bill',                   ARRAY['t.sale(''B'', 500, ''CASH'')', 'public.void_sale(''B'', ''x'', t.id(''owner''))', 'public.unvoid_sale(''B'', NULL, t.id(''owner''))']),
  ('a return',                                 ARRAY['t.sale(''B'', 100, ''CREDIT'')', 'public.process_sales_return(''gRet'', t.id(''a''), ''B'', NULL, ''gC1'', ''One'', t.items(2), 100, ''x'', ''2026-12-30'')']),
  ('an invoice of it, then a payment',                    ARRAY['t.sale(''B'', 100, ''CREDIT'')', 'public.convert_sale_to_invoice(''B'', t.id(''owner''), ''gC1'', ''One'', ''29ABCDE1234F1Z5'')', 't.record(100)']),
  ('a cash bill of no client to an invoice',   ARRAY['t.sale(''B'', 500, ''CASH'', NULL)', 'public.convert_sale_to_invoice(''B'', t.id(''owner''), ''gC1'', ''One'', ''29ABCDE1234F1Z5'')']),
  ('the same sale sent again',                 ARRAY['t.sale(''B'', 100, ''CREDIT'')', 't.sale(''B'', 100, ''CREDIT'')']),
  ('sent again after an edit to cash',         ARRAY['t.sale(''B'', 0, ''CREDIT'')', 't.edit(500, ''CASH'')', 't.sale(''B'', 0, ''CREDIT'')']),
  ('a payment spread over old and new bills',  ARRAY['t.sale(''B'', 100, ''CREDIT'')', 't.sale(''B2'', 0, ''CREDIT'', ''gC1'', 200, ''2026-12-28'')', 't.record(300)']),
  ('its payment deleted',                      ARRAY['t.sale(''B'', 100, ''CREDIT'')', 'public.delete_client_payment(t.id(''a''), ''CP-B'')']),
  ('a new sale of each kind',                  ARRAY['t.sale(''B'', 100, ''CREDIT'')', 't.sale(''B2'', 500, ''UPI'')', 't.sale(''B3'', 500, ''CASH'', NULL)', 't.sale(''B4'', 0, ''CREDIT'')']);
SELECT set_config('request.jwt.claim.sub', t.id('owner')::text, false), set_config('request.jwt.claims', jsonb_build_object('sub', t.id('owner'), 'role', 'authenticated')::text, false);
SELECT public.adjust_inventory_atomic('gP', t.id('main'), 1000, 'x', 'u', t.id('a'));
-- without the guard
CREATE TABLE t.before AS SELECT n, t.try(steps, 't.all_rows()') AS rows FROM t.free;
SELECT t.want('4. does not work without the guard either: ' || what, rows, '') FROM t.before JOIN t.free USING (n) WHERE rows IS NULL OR rows LIKE 'refused%';

-- ── 1. ── (with 20270235 in, edit_sale refuses that one itself; a client taken off is still open)
SELECT t.want('1. before', t.try('{"t.sale(''B'', 100, ''CREDIT'')"}'), 'cash book 100, bill CREDIT 100 PARTIAL gC1, owes 400/0');
SELECT t.want('1. to cash', t.try('{"t.sale(''B'', 100, ''CREDIT'')","t.edit(500, ''CASH'')"}'),
  CASE WHEN t.rule235() THEN 'refused: CLIENT_MONEY_ON_BILL' ELSE 'cash book 600, bill CASH 500 PAID gC1, owes -100/0' END);
SELECT t.want('1. a payment stays behind with a client who has no bill', t.try('{"t.sale(''B'', 0, ''CREDIT'')","t.collect(100, ''B'')","t.edit(500, ''CASH'', NULL)"}'), 'cash book 500, bill CASH 500 PAID -, owes -100/0');
SQL
echo "ok 1  before: 100 paid at the counter on a credit bill of 500, edited to cash: 600 in the cash book$(q -c "SELECT CASE WHEN t.rule235() THEN ' (refused by edit_sale itself here: 20270235 is in)' ELSE '' END")"
q -1 -f "$M"

q <<'SQL' >/dev/null
-- ── 2. ──
SELECT t.no('2. counter, ' || m || ' ' || p, 't.sale(''B'', 100, ''CREDIT'')', format('t.edit(%s, %L)', p, m)) FROM unnest('{CASH,UPI,BANK,CARD}'::text[]) m, unnest('{500,100,400,0}'::int[]) p;
SELECT t.no('2. counter in full',         't.sale(''B'', 500, ''CREDIT'')', 't.edit(500, ''CASH'')');
SELECT t.no('2. Record payment',          't.sale(''B'', 0, ''CREDIT'')', 't.record(100)', 't.edit(500, ''CASH'')');
SELECT t.no('2. counter and ticked',      't.sale(''B'', 100, ''CREDIT'')', 't.collect(100, ''B'')', 't.edit(500, ''CASH'')');
SELECT t.no('2. counter, client off',     't.sale(''B'', 100, ''CREDIT'')', 't.edit(500, ''CASH'', NULL)');
SELECT t.no('2. counter, client changed', 't.sale(''B'', 100, ''CREDIT'')', 't.edit(500, ''CASH'', ''gC2'')');
SELECT t.no('2. ticked, client off',      't.sale(''B'', 0, ''CREDIT'')', 't.collect(100, ''B'')', 't.edit(500, ''CASH'', NULL)');
SELECT t.no('2. ticked, client changed',  't.sale(''B'', 0, ''CREDIT'')', 't.collect(100, ''B'')', 't.edit(500, ''CASH'', ''gC2'')');
SELECT t.no('2. ticked on a cash bill, client off', 't.sale(''B'', 0, ''CASH'')', 't.collect(100, ''B'')', 't.edit(500, ''CASH'', NULL)');
-- not through edit_sale: the trigger's own words, the same with any version of edit_sale
SELECT t.want('2. words', t.try('{"t.sale(''B'', 100, ''CREDIT'')","UPDATE public.sales SET \"paymentMethod\" = ''CASH'', \"paidAmount\" = 500 WHERE id = ''B''"}', sentence => true),
  '₹100.00 was already received on this credit bill. Keep it on Credit and record the rest with Collect payment. If that payment was a mistake, delete it first, then edit the bill.');
SELECT t.want('2. words, client changed', t.try('{"t.sale(''B'', 100, ''CREDIT'')","UPDATE public.sales SET \"paymentMethod\" = ''CASH'', \"shopId\" = ''gC2'' WHERE id = ''B''"}', sentence => true),
  '₹100.00 was already received on this credit bill. Keep the client and Credit, and record the rest with Collect payment. If that payment was a mistake, delete it first, then edit the bill.');
SELECT t.want('2. words, cash bill', t.try('{"t.sale(''B'', 0, ''CASH'')","t.collect(100, ''B'')","t.edit(500, ''CASH'', NULL)"}', sentence => true),
  '₹100.00 was already received from the client on this bill. Keep the client on it. If that payment was a mistake, delete it first, then edit the bill.');

-- ── 3. ──
SELECT t.want('3. the rest with Collect payment', t.try('{"t.sale(''B'', 100, ''CREDIT'')","t.collect(400, ''B'')"}'), 'cash book 500, bill CREDIT 500 PAID gC1, owes 0/0');
SELECT t.want('3. deleted, then edited', t.try('{"t.sale(''B'', 100, ''CREDIT'')","public.delete_client_payment(t.id(''a''), ''CP-B'')","t.edit(500, ''CASH'')"}'), 'cash book 500, bill CASH 500 PAID gC1, owes 0/0');

-- ── 4. ──
SELECT t.want('4. ' || what, t.try(steps, 't.all_rows()'), rows) FROM t.free JOIN t.before USING (n) ORDER BY n;

-- ── 5. ──
SELECT t.want('5. a restore', t.try('{"t.sale(''B'', 100, ''CREDIT'')","set_config(''app.restoring'', ''on'', true)","UPDATE public.sales SET \"paymentMethod\" = ''CASH'' WHERE id = ''B''"}', '(SELECT "paymentMethod" FROM public.sales WHERE id = ''B'')'), 'CASH');
SQL
echo "ok 2  refused, nothing written: counter money and Record payment to any other method, the client taken off or changed"
echo "ok 3  both ways out: 500 once in the cash book, nothing owed"
echo "ok 4  $(q -c "SELECT count(*) FROM t.free") other things a shop does leave the same rows as without the guard"
echo "ok 5  stands aside in a restore"

[ "$(q -c "$OTHERS")" = "$WAS" ] || die "6. another function changed"
q -1 -f "$M"
SAID=$(sed -n 's/.*body = \([0-9a-f]\{32\}\).*/\1/p' "$HERE/credit_bill_payments_guard_check.sql")
CHECK=$(q -f "$HERE/credit_bill_payments_guard_check.sql")
[ "$CHECK" = "1|$SAID|f" ] || die "6. check file: $CHECK"
q -1 -f "$UNDO";  q -1 -f "$UNDO"
[ "$(q -c "$OTHERS")" = "$WAS" ] || die "6. undo"
[ "$(q -f "$HERE/credit_bill_payments_guard_check.sql")" = "0||" ] || die "6. undone"
echo "ok 6  apps cannot call it, no other function changed, run twice, check file, undone"
echo "ALL OK"
