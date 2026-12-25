#!/bin/sh
# 20270269 on a throwaway local Postgres 17: nothing here talks to a real project.
#   1. before: a second close writes over a closed day and posts the difference again
#   2. an opening, a count and a close save what the plain upsert saved
#   3. a closed day is refused for the function, an older app's upsert and a delete;
#      a close by an older app, a restore and support still work
#   4. a resend writes nothing; who may not is refused; bad figures are refused
#   5. a close from an old page is refused: the opening or an entry changed; a saved count
#      is used, a cleared one is not
#   6. 4,000 closes at once: each day closed once, its difference posted once
#   7. run twice; undone
#
#   supabase/tests/day_book_close_rule_local.sh     (under a minute)
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54365).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${PG_TEST_PORT:-54365}
HERE=$(cd "$(dirname "$0")" && pwd)
MIG="$HERE/../migrations"
REF="$HERE/../reference"
M="$MIG/20270269_day_book_close_rule.sql"
case "$PORT" in 5432) echo "refusing the default port 5432" >&2; exit 2;; esac
"$BIN/postgres" --version | grep -q ' 17\.' || { echo "need Postgres 17 at $BIN" >&2; exit 2; }
DIR=$(mktemp -d "${TMPDIR:-/tmp}/daybook.XXXXXX")
cleanup() { "$BIN/pg_ctl" -D "$DIR/data" -m fast stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM
"$BIN/initdb" -D "$DIR/data" -U postgres -A trust -E UTF8 --locale=C >/dev/null
"$BIN/pg_ctl" -D "$DIR/data" -l "$DIR/pg.log" -w \
  -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off -c TimeZone=UTC" start >/dev/null
CONN="-h 127.0.0.1 -p $PORT -U postgres"
PSQL="$BIN/psql -X -q -At -v ON_ERROR_STOP=1 $CONN -d postgres"
die() { echo "FAIL $*" >&2; exit 1; }
is() { [ "$2" = "$3" ] || die "$1: got [$2], wanted [$3]"; }

# the tables as production has them
$PSQL -v j="$(cat "$REF/prod-tables.json")" <<'SQL'
SET client_min_messages = warning;
CREATE ROLE anon NOLOGIN;  CREATE ROLE authenticated NOLOGIN;  CREATE ROLE service_role NOLOGIN BYPASSRLS;
CREATE SCHEMA auth;  GRANT USAGE ON SCHEMA auth, public TO authenticated, anon, service_role;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT NULLIF(current_setting('test.uid', true), '')::uuid $$;
CREATE TEMP TABLE j AS SELECT :'j'::jsonb -> 'tables' AS t;
DO $$
DECLARE k text; r record; c_here constant text[] := '{users,accounts,account_transactions,day_book,inventory_locations,processed_ops,sales,expenses,purchases,client_payments,supplier_payments}';
BEGIN
  FOREACH k IN ARRAY c_here LOOP
    EXECUTE (SELECT format('CREATE TABLE public.%I (%s)', k, string_agg(format('%I %s %s %s', c ->> 'name', replace(c ->> 'type', 'ARRAY', 'text[]'),
        CASE WHEN c ->> 'default' ~ 'nextval|current_tenant' THEN '' ELSE 'DEFAULT ' || (c ->> 'default') END,
        CASE WHEN NOT (c ->> 'nullable')::boolean THEN 'NOT NULL' END), ', ' ORDER BY o))
      FROM j, jsonb_array_elements(t -> k -> 'columns') WITH ORDINALITY x(c, o));
  END LOOP;
  FOR r IN SELECT x.k, c ->> 'name' AS name, c ->> 'def' AS def FROM j, unnest(c_here) x(k), jsonb_array_elements(t -> x.k -> 'constraints') c
            WHERE c ->> 'kind' IN ('primary key', 'unique') LOOP
    EXECUTE format('ALTER TABLE public.%I ADD CONSTRAINT %I %s', r.k, r.name, r.def);
  END LOOP;
END $$;
CREATE UNIQUE INDEX day_book_tenant_date_location_key ON day_book (tenant_id, date, location_id);   -- 20260601
SQL
for f in current_tenant_id is_global_admin is_restoring set_updated_at; do cat "$REF/prod-functions/$f.sql"; echo ';'; done | $PSQL
sed -n '/^CREATE OR REPLACE FUNCTION public.can_write_daybook/,/^\$function\$;/p' "$MIG/20261128_daybook_writes_need_edit.sql" | $PSQL
$PSQL <<'SQL'
CREATE TRIGGER trg_set_updated_at BEFORE UPDATE ON day_book FOR EACH ROW EXECUTE FUNCTION set_updated_at();
ALTER TABLE day_book ENABLE ROW LEVEL SECURITY;  ALTER TABLE account_transactions ENABLE ROW LEVEL SECURITY;
GRANT ALL ON day_book, account_transactions, accounts TO authenticated;
CREATE POLICY t ON day_book USING (tenant_id = current_tenant_id() OR is_global_admin());
CREATE POLICY e ON day_book AS RESTRICTIVE FOR INSERT WITH CHECK ((SELECT can_write_daybook()));
CREATE POLICY u ON day_book AS RESTRICTIVE FOR UPDATE USING ((SELECT can_write_daybook()));
CREATE POLICY t ON account_transactions USING (tenant_id = current_tenant_id());
INSERT INTO users (id, tenant_id, roles, email, name) SELECT u, s, r, u, u FROM (VALUES
  ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000b1'::uuid, '{OWNER}'::text[]),
  ('00000000-0000-0000-0000-0000000000a2', '00000000-0000-0000-0000-0000000000b1', '{DRIVER}'),
  ('00000000-0000-0000-0000-0000000000a3', '00000000-0000-0000-0000-0000000000b2', '{OWNER}'),
  ('00000000-0000-0000-0000-0000000000a4', '00000000-0000-0000-0000-0000000000b3', '{OWNER}')) x(u, s, r);
INSERT INTO accounts (id, tenant_id, name, type, is_default, created_at) VALUES
  ('BANK1', '00000000-0000-0000-0000-0000000000b1', 'Bank', 'BANK', true, '2026-01-01'),
  ('CASH2', '00000000-0000-0000-0000-0000000000b1', 'Old till', 'CASH', false, '2026-01-02'),
  ('CASH1', '00000000-0000-0000-0000-0000000000b1', 'Cash', 'CASH', true, '2026-01-03');
INSERT INTO inventory_locations (id, tenant_id, name, type) VALUES
  ('c1a5b2d3-0000-4000-8000-0000000000c1', '00000000-0000-0000-0000-0000000000b1', 'Store', 'WAREHOUSE'),
  ('d7e1f004-0000-4000-8000-0000000000c2', '00000000-0000-0000-0000-0000000000b2', 'Other shop', 'WAREHOUSE');
-- what the web does today: the upsert, then the difference on its own
CREATE FUNCTION old_close(d text, closing numeric, physical numeric) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO day_book (id, tenant_id, date, location_id, opening_balance, closing_balance, total_sales, total_expenses, is_closed, closed_at, closed_by, physical_cash, variance)
  VALUES ('DB-' || d || '-00000000-00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000b1', d, '00000000-0000-0000-0000-000000000000', 100, closing, 900, 300, true, now(), auth.uid(), physical, physical - closing)
  ON CONFLICT (tenant_id, date, location_id) DO UPDATE SET opening_balance = EXCLUDED.opening_balance, closing_balance = EXCLUDED.closing_balance, total_sales = EXCLUDED.total_sales,
    total_expenses = EXCLUDED.total_expenses, is_closed = true, closed_at = now(), closed_by = EXCLUDED.closed_by, physical_cash = EXCLUDED.physical_cash, variance = EXCLUDED.variance;
  INSERT INTO account_transactions (id, tenant_id, account_id, date, direction, amount, mode, ref_type, note)
  VALUES (gen_random_uuid()::text, '00000000-0000-0000-0000-0000000000b1', 'CASH1', d::date, CASE WHEN physical > closing THEN 'IN' ELSE 'OUT' END, abs(physical - closing), 'CASH', 'DAY_CLOSE_VARIANCE', 'Day close variance ' || d);
END $$;
SQL
# as USER SQL: run as a signed-in app; prints the answer or the error
as() { u=$1; shift; printf "SET test.uid = '00000000-0000-0000-0000-0000000000%s'; SET ROLE authenticated; %s;\n" "$u" "$*" | $PSQL 2>&1 | grep -v '^CONTEXT\|^PL/pgSQL\|^SQL ' || true; }
q() { $PSQL -c "$1"; }
T="'00000000-0000-0000-0000-0000000000b1'"
CLOSED='This day is already closed. Nothing was changed.'
posted() { q "SELECT count(*) || ':' || COALESCE(sum(CASE direction WHEN 'IN' THEN amount ELSE -amount END), 0)::float8 FROM account_transactions WHERE date = '$1'"; }

# ── 1. before
as a1 "SELECT old_close('2026-01-01', 700, 650)" > /dev/null; as a1 "SELECT old_close('2026-01-01', 700, 650)" > /dev/null
is "1. today" "$(posted 2026-01-01)" "2:-100"
echo "ok 1  before: the second close went through and the difference of 50 was posted twice"

$PSQL -1 -f "$M" 2> /dev/null; $PSQL -1 -f "$M" 2> /dev/null

# a close by an app that has just read the day: its opening and its entries as they are now
$PSQL <<'SQL'
CREATE FUNCTION shut(t uuid, a text, d date, op text, loc uuid DEFAULT '00000000-0000-0000-0000-000000000000', p_closing numeric DEFAULT NULL, p_physical numeric DEFAULT NULL,
  p_total_sales numeric DEFAULT NULL, p_total_expenses numeric DEFAULT NULL, p_note text DEFAULT NULL, p_count_cleared boolean DEFAULT false) RETURNS jsonb LANGUAGE sql AS $$
  SELECT save_day_book(t, a, d, op, loc, COALESCE((SELECT opening_balance FROM day_book WHERE tenant_id = t AND date = d::text AND location_id = loc AND deleted_at IS NULL), 0),
    p_closing, p_physical, p_total_sales, p_total_expenses, p_note, day_book_stamp(t, d, loc), p_count_cleared) $$;
SQL

# ── 2. the same rows as the plain upsert
as a1 "SELECT old_close('2026-01-02', 700.10, 649.95)" > /dev/null
r=$(as a1 "SELECT save_day_book($T, 'OPENING', '2026-01-03', 'o1', p_opening => 100) ->> 'duplicate'"); is "2. opening" "$r" false
is "2. opening row" "$(q "SELECT opening_balance::float8, closing_balance::float8, is_closed, physical_cash IS NULL FROM day_book WHERE date = '2026-01-03'")" "100|0|f|t"
as a1 "SELECT save_day_book($T, 'COUNT', '2026-01-03', 'o2', p_opening => 100, p_closing => 500, p_physical => 510.5)" > /dev/null
is "2. count row" "$(q "SELECT opening_balance::float8, closing_balance::float8, is_closed, physical_cash::float8, variance::float8 FROM day_book WHERE date = '2026-01-03'")" "100|0|f|510.5|10.5"
is "2. a count posts nothing" "$(posted 2026-01-03)" "0:0"
as a1 "SELECT save_day_book($T, 'COUNT', '2026-02-01', 'p1', p_opening => 40, p_closing => 60, p_physical => 61)" > /dev/null
as a1 "SELECT save_day_book($T, 'OPENING', '2026-02-01', 'p2', p_opening => 100)" > /dev/null
as a1 "SELECT save_day_book($T, 'COUNT', '2026-02-01', 'p3', p_opening => 40, p_closing => 60, p_physical => 118)" > /dev/null
is "2. a count from an old page keeps the opening saved since" "$(q "SELECT opening_balance::float8, physical_cash::float8, variance::float8 FROM day_book WHERE date = '2026-02-01'")" "100|118|-2"
r=$(as a1 "SELECT shut($T, 'CLOSE', '2026-01-03', 'o3', p_closing => 700.10, p_physical => 649.95, p_total_sales => 900, p_total_expenses => 300) ->> 'difference_posted'")
is "2. close" "$r" "-50.15"
row() { q "SELECT replace(id, date, ''), tenant_id, location_id, opening_balance::float8, closing_balance::float8, total_sales::float8, total_expenses::float8, is_closed, closed_at IS NOT NULL, closed_by, physical_cash::float8, variance::float8 FROM day_book WHERE date = '$1'"; }
txn() { q "SELECT tenant_id, account_id, direction, amount::float8, mode, ref_type, replace(note, date::text, '') FROM account_transactions WHERE date = '$1'"; }
is "2. the closed row" "$(row 2026-01-03)" "$(row 2026-01-02)"
is "2. the posting" "$(txn 2026-01-03)" "$(txn 2026-01-02)"
as a1 "SELECT shut($T, 'CLOSE', '2026-01-04', 'o4', p_closing => 0.3, p_physical => 0.3)" > /dev/null
as a1 "SELECT shut($T, 'CLOSE', '2026-01-05', 'o5', p_closing => 80)" > /dev/null
is "2. exact, and not counted" "$(posted 2026-01-04) $(posted 2026-01-05)" "0:0 0:0"
as a1 "SELECT shut($T, 'CLOSE', '2026-01-03', 'o6', 'c1a5b2d3-0000-4000-8000-0000000000c1', p_closing => 5)" > /dev/null
is "2. a store's drawer is its own" "$(q "SELECT count(*) FROM day_book WHERE date = '2026-01-03' AND is_closed")" 2
as a4 "SELECT shut('00000000-0000-0000-0000-0000000000b3', 'CLOSE', '2026-01-03', 'o7', p_closing => 5, p_physical => 6, p_note => ' To office ')" > /dev/null
is "2. a shop with no accounts gets one" "$(q "SELECT a.name, a.type, a.is_default, t.amount::float8, t.note FROM account_transactions t JOIN accounts a ON a.id = t.account_id WHERE t.tenant_id = '00000000-0000-0000-0000-0000000000b3'")" "Cash|CASH|t|1|Day close variance · To office"
echo "ok 2  opening, count and close save the row and the posting the web saves today; the account is the shop's cash account"

# ── 3. closed stays closed
snap() { q "SELECT md5(string_agg(d::text, '|' ORDER BY id)) FROM day_book d"; q "SELECT count(*) FROM account_transactions"; }
B=$(snap)
for a in OPENING COUNT CLOSE; do
  case "$(as a1 "SELECT save_day_book($T, '$a', '2026-01-03', 'x$a', p_opening => 1, p_closing => 1, p_physical => 2, p_seen => 'x')")" in *"$CLOSED"*DAY_CLOSED*) ;; *) die "3. $a on a closed day";; esac
done
for s in "SELECT old_close('2026-01-03', 1, 2)" "UPDATE day_book SET is_closed = false WHERE date = '2026-01-03'" "UPDATE day_book SET deleted_at = now() WHERE date = '2026-01-03'" \
         "DELETE FROM day_book WHERE date = '2026-01-03'" "INSERT INTO day_book (id, tenant_id, date, opening_balance) VALUES ('n', $T, '2026-01-03', 9) ON CONFLICT (tenant_id, date, location_id) DO UPDATE SET opening_balance = 9"; do
  case "$(as a1 "$s")" in *"$CLOSED"*) ;; *) die "3. went through: $s";; esac
done
is "3. nothing written" "$(snap)" "$B"
as a1 "INSERT INTO day_book (id, tenant_id, date, opening_balance) VALUES ('old', $T, '2026-01-06', 9)" > /dev/null
as a1 "UPDATE day_book SET opening_balance = 10 WHERE date = '2026-01-06'" > /dev/null
as a1 "SELECT old_close('2026-01-06', 20, 25)" > /dev/null
is "3. an older app closes an open day" "$(q "SELECT is_closed, id FROM day_book WHERE date = '2026-01-06'") $(posted 2026-01-06)" "t|old 1:5"
as a1 "SET app.restoring = 'on'; UPDATE day_book SET total_sales = 1 WHERE date = '2026-01-06'" > /dev/null
q "UPDATE day_book SET total_expenses = 2 WHERE date = '2026-01-06'"
is "3. restore and support" "$(q "SELECT total_sales::float8, total_expenses::float8 FROM day_book WHERE date = '2026-01-06'")" "1|2"
q "UPDATE day_book SET deleted_at = now() WHERE date = '2026-01-05'"
as a1 "SELECT save_day_book($T, 'OPENING', '2026-01-05', 'o8', p_opening => 7)" > /dev/null
is "3. a day support removed starts again" "$(q "SELECT opening_balance::float8, closing_balance::float8, is_closed, closed_at IS NULL, deleted_at IS NULL FROM day_book WHERE date = '2026-01-05'")" "7|0|f|t|t"
echo "ok 3  a closed day is refused for the function, an older app's upsert, a change and a delete, nothing written; an older app's first close, a restore and support go through"

# ── 4. resend, permission, figures
B=$(snap)
r=$(as a1 "SELECT j ->> 'duplicate', j -> 'day' ->> 'is_closed', j ->> 'difference_posted' FROM shut($T, 'CLOSE', '2026-01-03', 'o3', p_closing => 700.10, p_physical => 649.95) j")
is "4. resend" "$r" "true|true|-50.15"
q "UPDATE users SET roles = '{DRIVER}' WHERE id LIKE '%a1'"
is "4. resend after access is gone" "$(as a1 "SELECT shut($T, 'CLOSE', '2026-01-03', 'o3', p_closing => 1) ->> 'duplicate'")" true
q "UPDATE users SET roles = '{OWNER}' WHERE id LIKE '%a1'"
no() { case "$(as "$2" "SELECT shut($3)")" in *"$4"*) ;; *) die "4. $1 went through";; esac; }
no "a driver" a2 "$T, 'CLOSE', '2026-01-07', 'n1', p_closing => 1" "permission"
no "another shop" a3 "$T, 'CLOSE', '2026-01-07', 'n2', p_closing => 1" "Access denied"
no "another shop's resend" a3 "$T, 'CLOSE', '2026-01-03', 'o3', p_closing => 1" "Access denied"
no "a login of no shop" ff "$T, 'CLOSE', '2026-01-07', 'n3', p_closing => 1" "Access denied"
no "another shop's store" a1 "$T, 'CLOSE', '2026-01-07', 'n4', 'd7e1f004-0000-4000-8000-0000000000c2', p_closing => 1" "not one of this shop"
no "no request id" a1 "$T, 'CLOSE', '2026-01-07', NULL, p_closing => 1" "request id"
no "an unknown action" a1 "$T, 'REOPEN', '2026-01-07', 'n5', p_closing => 1" "OPENING, COUNT or CLOSE"
no "no closing" a1 "$T, 'CLOSE', '2026-01-07', 'n6'" "amount"
no "not a number" a1 "$T, 'CLOSE', '2026-01-07', 'n7', p_closing => 'NaN'" "amount"
no "infinity" a1 "$T, 'COUNT', '2026-01-07', 'n8', p_closing => 1, p_physical => 'Infinity'" "amount"
is "4. nothing written" "$(snap)" "$B"
is "4. a refused request can be sent again" "$(as a1 "SELECT shut($T, 'CLOSE', '2026-01-07', 'n1', p_closing => 1) ->> 'duplicate'")" false
is "4. anon" "$(q "SELECT has_function_privilege('anon', 'save_day_book(uuid,text,date,text,uuid,numeric,numeric,numeric,numeric,numeric,text,text,boolean)', 'EXECUTE')")" f
echo "ok 4  a resend writes nothing and says what the first try did, also after access was removed; ten kinds of wrong call are refused, nothing written"

# ── 5. a close from an old page
page() { q "SET test.uid = '00000000-0000-0000-0000-0000000000a1'; SELECT day_book_stamp($T, '$1')"; }   # what the page asks before it reads the day
# close DAY ID OPENING CLOSING COUNT STAMP [CLEARED]
close() { as a1 "SELECT 'difference ' || COALESCE((j ->> 'difference_posted')::float8::text, 'none') FROM save_day_book($T, 'CLOSE', '$1', '$2', p_opening => $3, p_closing => $4, p_physical => $5, p_total_sales => 1, p_total_expenses => 1, p_seen => '$6', p_count_cleared => ${7:-false}) j"; }
day() { q "SELECT opening_balance::float8, closing_balance::float8, is_closed, physical_cash::float8, variance::float8 FROM day_book WHERE date = '$1' AND location_id = '00000000-0000-0000-0000-000000000000'"; }
opening() { as a1 "SELECT save_day_book($T, 'OPENING', '$1', '$2', p_opening => $3)" > /dev/null; }
refused() { case "$1" in *"$2"*) ;; *) die "5. $2 expected: $1";; esac; }
# the page has 40; another device saves 100; 120 is counted: 20 came in, so nothing is over
q "INSERT INTO account_transactions (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id) VALUES ('s1', $T, 'CASH1', '2026-02-02', 'IN', 20, 'CASH', 'SALE', 'B1')"
opening 2026-02-02 c1 40;  P=$(page 2026-02-02);  opening 2026-02-02 c2 100;  B=$(snap)
refused "$(close 2026-02-02 c3 40 60 120 "$P")" OPENING_CHANGED
is "5. nothing written" "$(snap)" "$B"
is "5. read again" "$(close 2026-02-02 c4 100 120 120 "$(page 2026-02-02)") $(day 2026-02-02)" "difference none 100|120|t|120|0"
# an entry of the day added, changed or removed since
n=0
for w in "INSERT INTO account_transactions (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id) VALUES ('s2', $T, 'CASH1', '2026-02-03', 'IN', 20, 'CASH', 'SALE', 'B2')" \
         "INSERT INTO account_transactions (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id) VALUES ('s3', $T, 'CASH1', '2026-02-03', 'OUT', 5, 'CASH', 'CLIENT_REFUND', 'RF')" \
         "INSERT INTO sales (id, tenant_id, date, \"totalAmount\", \"paymentMethod\") VALUES ('B2', $T, '2026-02-03', 20, 'CREDIT')" "UPDATE sales SET \"paymentStatus\" = 'VOIDED' WHERE id = 'B2'" \
         "INSERT INTO expenses (id, tenant_id, date, amount, payment_method) VALUES ('E1', $T, '2026-02-03', 10, 'CASH')" "UPDATE expenses SET amount = 12 WHERE id = 'E1'" "UPDATE expenses SET deleted_at = now() WHERE id = 'E1'" \
         "INSERT INTO purchases (id, tenant_id, date, total_amount, payment_type) VALUES ('U1', $T, '2026-02-03', 10, 'CASH')" "UPDATE purchases SET payment_type = 'CREDIT' WHERE id = 'U1'" \
         "INSERT INTO client_payments (id, tenant_id, client_id, date, amount, payment_method) VALUES ('C1', $T, 'c', '2026-02-03', 10, 'CASH')" \
         "INSERT INTO supplier_payments (id, tenant_id, supplier_id, date, amount, payment_method) VALUES ('Y1', $T, 'y', '2026-02-03', 10, 'CASH')"; do
  n=$((n + 1));  P=$(page 2026-02-03);  q "$w";  B=$(snap)
  refused "$(close 2026-02-03 "e$n" 0 50 50 "$P")" DAY_CHANGED
  is "5. nothing written ($w)" "$(snap)" "$B"
done
# not this day's money: another day, another shop, a transfer, the note of an expense; and nobody opened it: the days since the last close count
q "INSERT INTO day_book (id, tenant_id, date, is_closed, closing_balance) VALUES ('anchor', $T, '2026-02-10', true, 50)"
opening 2026-02-13 g0 1
P=$(page 2026-02-13);  R=$(page 2026-02-12)
q "INSERT INTO expenses (id, tenant_id, date, amount) VALUES ('E2', $T, '2026-02-14', 10), ('E3', $T, '2026-02-10', 10), ('E4', '00000000-0000-0000-0000-0000000000b2', '2026-02-12', 10);
   INSERT INTO account_transactions (id, tenant_id, account_id, date, direction, amount, mode, ref_type) VALUES ('t1', $T, 'CASH1', '2026-02-12', 'IN', 20, 'CASH', 'TRANSFER')"
is "5. other money does not matter" "$(page 2026-02-13) $(page 2026-02-12)" "$P $R"
q "INSERT INTO expenses (id, tenant_id, date, amount) VALUES ('E5', $T, '2026-02-11', 10)"
is "5. an opened day has its own entries only" "$(page 2026-02-13)" "$P"
refused "$(close 2026-02-12 g1 50 50 50 "$R")" DAY_CHANGED
# nobody had opened it and the page showed 40 carried; another device then opens it, also with 40
P=$(page 2026-02-11);  opening 2026-02-11 g3 40;  B=$(snap)
refused "$(close 2026-02-11 g4 40 30 30 "$P")" DAY_CHANGED
is "5. nothing written (opened meanwhile)" "$(snap)" "$B"
is "5. a day nobody opened, read again" "$(close 2026-02-12 g2 40 40 40 "$(page 2026-02-12)") $(day 2026-02-12)" "difference none 40|40|t|40|0"
# the opening is carried from the last closed day, and an earlier day is closed meanwhile (days with no entries)
q "INSERT INTO day_book (id, tenant_id, date, is_closed, closing_balance) VALUES ('far', $T, '2026-03-10', true, 50)"
P=$(page 2026-03-13);  close 2026-03-11 i1 50 50 45 "$(page 2026-03-11)" > /dev/null;  B=$(snap)
refused "$(close 2026-03-13 i2 50 50 45 "$P")" DAY_CHANGED
is "5. nothing written (a day between closed)" "$(snap)" "$B"
is "5. read again (a day between closed)" "$(close 2026-03-13 i3 45 45 45 "$(page 2026-03-13)")" "difference none"
P=$(page 2025-12-13);  close 2025-12-10 i4 0 80 NULL "$(page 2025-12-10)" > /dev/null;  B=$(snap)
refused "$(close 2025-12-13 i5 0 0 80 "$P")" DAY_CHANGED
is "5. nothing written (the first close ever)" "$(snap)" "$B"
q "INSERT INTO expenses (id, tenant_id, date, amount) VALUES ('E9', $T, '2026-03-20', 20)";  P=$(page 2026-03-20);  q "UPDATE expenses SET amount = 20.00 WHERE id = 'E9'"
is "5. 20 and 20.00" "$(page 2026-03-20)" "$P"
# a count saved earlier, and a close that sends none
for d in 15 16 17; do opening "2026-02-$d" "k$d" 500;  as a1 "SELECT save_day_book($T, 'COUNT', '2026-02-$d', 'n$d', p_opening => 500, p_closing => 500, p_physical => 510)" > /dev/null; done
is "5. the saved count is the count" "$(close 2026-02-15 h1 500 520 NULL "$(page 2026-02-15)") $(day 2026-02-15) $(posted 2026-02-15)" "difference -10 500|520|t|510|-10 1:-10"
is "5. a cleared count" "$(close 2026-02-16 h2 500 520 NULL "$(page 2026-02-16)" true) $(day 2026-02-16) $(posted 2026-02-16)" "difference none 500|520|t|| 0:0"
is "5. a new count" "$(close 2026-02-17 h3 500 520 521 "$(page 2026-02-17)" true) $(day 2026-02-17) $(posted 2026-02-17)" "difference 1 500|520|t|521|1 1:1"
# another device counts 480 while this page still shows 510: the older count does not win
opening 2026-02-19 q0 500
count() { as a1 "SELECT save_day_book($T, 'COUNT', '2026-02-19', '$1', p_opening => 500, p_closing => 500, p_physical => $2)" > /dev/null; }
count q1 510;  P=$(page 2026-02-19);  count q2 510.00
is "5. the same count again" "$(page 2026-02-19)" "$P"
count q3 480;  B=$(snap)
for c in 510 NULL; do refused "$(close 2026-02-19 "q4$c" 500 500 $c "$P")" DAY_CHANGED; done
is "5. nothing written (another count)" "$(snap)" "$B"
is "5. read again (another count)" "$(close 2026-02-19 q5 500 500 480 "$(page 2026-02-19)")" "difference -20"
refused "$(as a1 "SELECT save_day_book($T, 'CLOSE', '2026-02-18', 'h4', p_opening => 0, p_closing => 1)")" "day_book_stamp"
refused "$(as a1 "SELECT save_day_book($T, 'CLOSE', '2026-02-18', 'h5', p_closing => 1, p_seen => 'x')")" "amount"
refused "$(as a3 "SELECT day_book_stamp($T, '2026-02-18')")" "Access denied"
is "5. anon" "$(q "SELECT has_function_privilege('anon', 'day_book_stamp(uuid,date,uuid,boolean)', 'EXECUTE')")" f
echo "ok 5  an old opening and an old count are refused, and $n kinds of change to the day's entries, nothing written; a close with no count uses the saved one, a cleared one posts nothing"

# ── 6. at once: 8 devices, 20 days; new requests, resends of one request, and older apps
cat > "$DIR/close.sql" <<'SQL'
\set d 1 + mod(:n, 20)
\set n :n + 1
\set k random(1, 3)
SET test.uid = '00000000-0000-0000-0000-0000000000a1';
SELECT try_close(:d, :k);
SQL
$PSQL <<'SQL'
CREATE TABLE seen (what text);  GRANT ALL ON seen TO authenticated;
CREATE FUNCTION try_close(d int, k int) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_d date := '2026-03-01'::date + d; r jsonb;
BEGIN
  SET LOCAL ROLE authenticated;
  IF k = 3 THEN PERFORM old_close(v_d::text, 100, 107);  INSERT INTO seen VALUES ('old');  RETURN; END IF;
  r := shut('00000000-0000-0000-0000-0000000000b1', 'CLOSE', v_d, CASE k WHEN 1 THEN 'same-' || d ELSE gen_random_uuid()::text END, p_closing => 100, p_physical => 107);
  INSERT INTO seen VALUES (CASE WHEN (r ->> 'duplicate')::boolean THEN 'resend' ELSE 'new' END);
EXCEPTION WHEN raise_exception THEN
  INSERT INTO seen VALUES (CASE WHEN SQLERRM = 'This day is already closed. Nothing was changed.' THEN 'refused' ELSE SQLERRM END);
WHEN unique_violation THEN
  -- an older app's upsert names one of the row's two keys and can meet the other: refused, nothing written, as today
  IF k <> 3 THEN RAISE; END IF;
  INSERT INTO seen VALUES ('old app, duplicate key');
END $$;
SQL
i=0
while [ $i -lt 10 ]; do i=$((i + 1))
  q "DELETE FROM day_book WHERE date LIKE '2026-03%'; DELETE FROM account_transactions WHERE date >= '2026-03-01'; DELETE FROM processed_ops WHERE op_id LIKE '%same-%'"
  # in every second round the days are open already: then only the lock on the row keeps two closes apart
  [ $((i % 2)) -eq 0 ] || q "INSERT INTO day_book (id, tenant_id, date) SELECT 'open-' || d, $T, ('2026-03-01'::date + d)::text FROM generate_series(1, 20) d"
  "$BIN/pgbench" $CONN -n -c 8 -j 2 -t 50 -D n=0 -f "$DIR/close.sql" postgres > "$DIR/bench" 2>&1 || die "6. $(tail -3 "$DIR/bench")"
  is "6. round $i: each day once" "$(q "SELECT count(*), count(DISTINCT date), sum(amount)::float8 FROM account_transactions WHERE date >= '2026-03-01'")" \
     "$(q "SELECT count(*), count(*), 7 * count(*) FROM day_book WHERE date LIKE '2026-03%' AND is_closed AND variance = 7")"
done
is "6. calls" "$(q "SELECT count(*) FROM seen")" 4000
is "6. only these answers" "$(q "SELECT string_agg(DISTINCT what, ',' ORDER BY what) FROM seen WHERE what NOT LIKE 'old app%'")" "new,old,refused,resend"
echo "ok 6  4,000 closes, 8 at once, 10 rounds of 20 days ($(q "SELECT string_agg(what || ' ' || n, ', ' ORDER BY what) FROM (SELECT what, count(*) n FROM seen GROUP BY 1) x")): every day closed once, its difference posted once"

# ── 7. undo
$PSQL -1 -f "$HERE/day_book_close_rule_undo.sql"
is "7. undone" "$(q "SELECT count(*) FROM pg_proc WHERE proname IN ('save_day_book', 'day_book_stamp', 'tg_day_book_stays_closed')") $(q "SELECT count(*) FROM pg_trigger WHERE tgname = 'trg_day_book_stays_closed'")" "0 0"
is "7. the index" "$(q "SELECT count(*) FROM pg_indexes WHERE indexname = 'idx_account_transactions_tenant_date'")" 0
echo "ok 7  run twice; undone"
echo "ALL OK"
