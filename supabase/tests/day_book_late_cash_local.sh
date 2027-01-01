#!/bin/sh
# 20270316 on a throwaway local Postgres 17: nothing here talks to a real project.
#   supabase/tests/day_book_late_cash_local.sh [TREE]      (about two minutes)
#
# TREE: another checkout whose migrations the copy is built from (say, one that also holds
# migrations waiting for the apply night); without it, this one. 20270316 itself is always
# taken from here, and put on last.
#   1. before: a late bill is in the cash account and in no day's expected cash
#   2. refused on a body that is not 20270269's, and gives up behind a long reader
#   3. put on twice; day_book_late_cash_test.sql: the cases, against the cash account
#   4. bills and expenses saved while days are closed, 8 at once: each is in its day's close
#      or late the day after, never both, never neither
#   5. how long a close takes in a shop with 200,000 cash-book rows
#   6. undone: the two bodies are the recorded ones again; put on once more
#
# Env: PG_TEST_PORT (default 54372).
set -eu
HERE=$(cd "$(dirname "$0")" && pwd);  ROOT=$(cd "$HERE/../.." && pwd);  TREE=${1:-$ROOT}
BIN=/Applications/Postgres.app/Contents/Versions/17/bin;  PORT=${PG_TEST_PORT:-54372}
M="$HERE/../migrations/20270316_day_book_late_cash.sql"
DIR=$(mktemp -d "${TMPDIR:-/tmp}/latecash.XXXXXX")
cleanup() { "$BIN/pg_ctl" -D "$DIR/db/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM
CONN="-h 127.0.0.1 -p $PORT -U postgres"
PSQL="$BIN/psql -X -q -At -v ON_ERROR_STOP=1 $CONN -d rules"
die() { echo "FAIL $*" >&2; exit 1; }
is() { [ "$2" = "$3" ] || die "$1: got [$2], wanted [$3]"; }
q() { $PSQL -c "$1"; }

# the copy of production, without 20270316
mkdir -p "$DIR/tree/tests/fixtures"
(cd "$TREE" && tar cf - scripts/rules-db supabase/migrations supabase/reference tests/fixtures/rules) | tar xf - -C "$DIR/tree"
rm -f "$DIR/tree/supabase/migrations/20270316"*
if ! RULES_DB_DIR="$DIR/db" sh "$DIR/tree/scripts/rules-db/replay.sh" "$PORT" > "$DIR/replay" 2>&1; then
  # another tree's waiting migrations change bodies that the reference has as they are live, and
  # some of them may need what this copy lacks: those are named here
  [ "$TREE" != "$ROOT" ] || die "the copy: $(tail -5 "$DIR/replay")"
  sed -n 's/^> /   not in this copy: /p; s/^not the body/   other bodies than live: &/p' "$DIR/replay"
fi
# what the copy lacks: the permission, the cash-book entry of an expense, one key
sed -n '/^CREATE OR REPLACE FUNCTION public.can_write_daybook/,/^\$function\$;/p' "$HERE/../migrations/20261128_daybook_writes_need_edit.sql" | $PSQL
sed -n '/^CREATE OR REPLACE FUNCTION public.post_expense_to_ledger/,/^END \$function\$;/p' "$HERE/../migrations/20261007_the_triggers_that_post_money.sql" \
  | sed 's/^BEGIN$/BEGIN IF public.is_restoring() THEN RETURN NEW; END IF;/' | $PSQL          # the guard of 20261022
q "CREATE TRIGGER trg_expenses_post_ledger AFTER INSERT OR UPDATE ON expenses FOR EACH ROW EXECUTE FUNCTION post_expense_to_ledger()"
q "CREATE UNIQUE INDEX IF NOT EXISTS day_book_tenant_date_location_key ON day_book (tenant_id, date, location_id)"   # 20260601
bodies() { q "SELECT string_agg(md5(prosrc), ' ' ORDER BY proname) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ('day_book_stamp', 'save_day_book')"; }
LIVE="fa7ecbf87561cce6f89b1acd49fcbe99 803e1fe6307dbdc7efa02379c40d56b4"
is "the bodies of 20270269" "$(bodies)" "$LIVE"

# the shop of 4 and 5, kept
$PSQL <<'SQL'
SET session_replication_role = replica;
INSERT INTO tenants (id, name, plan, status) VALUES ('00000000-0000-4000-8000-0000000000b9', 'Test shop', 'PRO', 'ACTIVE');
INSERT INTO users (id, tenant_id, roles, email, name) VALUES ('00000000-0000-4000-8000-0000000000a9', '00000000-0000-4000-8000-0000000000b9', '{OWNER}', 'u', 'u');
INSERT INTO accounts (id, tenant_id, name, type, is_default) VALUES ('C9', '00000000-0000-4000-8000-0000000000b9', 'Cash', 'CASH', true);
CREATE SCHEMA r;
CREATE FUNCTION r.x() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-4000-8000-0000000000b9'::uuid $$;
CREATE FUNCTION r.net(f date, t date) RETURNS numeric LANGUAGE sql STABLE AS $$
  SELECT COALESCE(sum(CASE direction WHEN 'IN' THEN amount ELSE -amount END), 0) FROM account_transactions WHERE tenant_id = r.x() AND date BETWEEN f AND t AND ref_type <> 'DAY_CLOSE_VARIANCE' $$;
CREATE TABLE r.seen (what text);
SQL
ME="SELECT set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-0000000000a9', false), set_config('request.jwt.claims', '{\"sub\": \"00000000-0000-4000-8000-0000000000a9\"}', false)"

# ── 1. before
r=$($PSQL <<SQL | tail -1
BEGIN;
$ME;
INSERT INTO expenses (id, tenant_id, date, category, amount, payment_method) VALUES ('A1', r.x(), (CURRENT_DATE - 9)::text, 'Tea', 10, 'CASH');
SELECT save_day_book(r.x(), 'CLOSE', CURRENT_DATE - 9, 'a', p_opening => 100, p_closing => 90, p_seen => day_book_stamp(r.x(), CURRENT_DATE - 9));
INSERT INTO expenses (id, tenant_id, date, category, amount, payment_method) VALUES ('A2', r.x(), (CURRENT_DATE - 9)::text, 'Tea', 30, 'CASH');
SELECT 'next day starts with ' || (SELECT closing_balance::float8 FROM day_book WHERE tenant_id = r.x()) || ', the cash account says ' || (100 + r.net('2000-01-01', CURRENT_DATE))::float8;
ROLLBACK;
SQL
)
is "1. before" "$r" "next day starts with 90, the cash account says 60"
echo "ok 1  before: an expense of 30 saved after the close is in the cash account and in no day's cash"

# ── 2. the guard and the lock
for f in "day_book_stamp" "save_day_book"; do
  out=$( { echo "BEGIN;"; q "SELECT replace(pg_get_functiondef(oid), E'\nBEGIN\n', E'\nBEGIN\n  -- another\n') || ';' FROM pg_proc WHERE proname = '$f'"; cat "$M"; echo "ROLLBACK;"; } | $PSQL 2>&1 || true)
  case "$out" in *"$f"*"is not the body this was written against"*) ;; *) die "2. $f: $out";; esac
done
$PSQL -c "BEGIN; SELECT count(*) FROM day_book; SELECT pg_sleep(8); COMMIT" > /dev/null &
READER=$!;  sleep 1;  t0=$(date +%s)
out=$($PSQL -1 -f "$M" 2>&1 || true);  t1=$(date +%s);  wait $READER
case "$out" in *"lock timeout"*) ;; *) die "2. the lock: $out";; esac
[ $((t1 - t0)) -le 5 ] || die "2. waited $((t1 - t0)) s"
is "2. nothing changed" "$(bodies) $(q "SELECT count(*) FROM information_schema.columns WHERE table_name = 'day_book' AND (column_name LIKE 'cash_book%' OR column_name = 'late_cash')")" "$LIVE 0"
echo "ok 2  another body is refused, and behind a long reader it gives up after 3 s, nothing changed"

# ── 3. the cases
is "3. the check before" "$($PSQL -f "$HERE/day_book_late_cash_check.sql" | grep -c '20270269\|missing')" 7
$PSQL -1 -f "$M" 2>/dev/null;  $PSQL -1 -f "$M" 2>/dev/null;  NOW=$(bodies)
is "3. the check after" "$($PSQL -f "$HERE/day_book_late_cash_check.sql" | grep -cE '[|](20270316|there)$')" 7
$PSQL -f "$HERE/day_book_late_cash_test.sql" > "$DIR/out" 2>&1 || die "3. $(grep -m3 'ERROR\|CONTEXT' "$DIR/out")"
is "3. all eleven" "$(grep -c 'NOTICE:  ok ' "$DIR/out")" 11
sed -n 's/^.*NOTICE:  ok /   ok 3./p' "$DIR/out"

# ── 4. while days are closed
$PSQL <<'SQL'
CREATE FUNCTION r.step(n int, who int) RETURNS void LANGUAGE plpgsql AS $$
DECLARE d date := CURRENT_DATE - 60 + n; a day_book; s text; o numeric; v_late numeric; c numeric;
BEGIN
  IF who > 2 THEN      -- a till: money of the day, or of one of the two before it
    INSERT INTO expenses (id, tenant_id, date, category, amount, payment_method)
      VALUES (gen_random_uuid()::text, r.x(), (d - floor(random() * 3)::int)::text, 'Tea', 1 + floor(random() * 90), 'CASH');
    PERFORM pg_sleep(random() * 0.004);  RETURN;       -- open for a while, so closes meet it half-way
  END IF;
  s := day_book_stamp(r.x(), d);      -- the page: stamp first, then the figures, each read on its own
  SELECT * INTO a FROM day_book WHERE tenant_id = r.x() AND is_closed AND date < d::text ORDER BY date DESC LIMIT 1;
  o := COALESCE(a.closing_balance, 0) + r.net(COALESCE(a.date::date + 1, '2000-01-01'), d - 1);
  IF random() < 0.3 THEN     -- the day is opened with that cash first, by a page that may be old by now
    PERFORM save_day_book(r.x(), 'OPENING', d, gen_random_uuid()::text, p_opening => o, p_seen => s);
    INSERT INTO r.seen VALUES ('opened');  RETURN;
  END IF;
  o := COALESCE((SELECT opening_balance FROM day_book WHERE tenant_id = r.x() AND date = d::text), o);
  v_late := COALESCE(day_book_late_cash(r.x(), d), 0);
  c := o + v_late + r.net(d, d);
  PERFORM save_day_book(r.x(), 'CLOSE', d, gen_random_uuid()::text, p_opening => o, p_closing => c, p_seen => s);
  INSERT INTO r.seen VALUES ('closed');
EXCEPTION WHEN raise_exception THEN
  INSERT INTO r.seen VALUES (CASE WHEN SQLERRM LIKE 'This day is already closed%' THEN 'already closed' WHEN SQLERRM LIKE 'A bill, a payment%' OR SQLERRM LIKE 'The opening balance changed%' OR SQLERRM LIKE 'The day changed%' THEN 'read again' ELSE SQLERRM END);
END $$;
SQL
# a shop that never closed a day starts at 0, whatever its cash book holds: one close first
{ echo "$ME;"; echo "SELECT save_day_book(r.x(), 'CLOSE', CURRENT_DATE - 70, 'first', p_opening => 0, p_closing => 0, p_seen => day_book_stamp(r.x(), CURRENT_DATE - 70));"; } | $PSQL > /dev/null
printf '%s\n' '\set n :i / 22' '\set i :i + 1' "$ME;" 'SELECT r.step(:n, :client_id % 8);' > "$DIR/step.sql"
"$BIN/pgbench" $CONN -n -c 8 -j 4 -t 1200 -D i=0 -f "$DIR/step.sql" rules > "$DIR/bench" 2>&1 || die "4. $(tail -3 "$DIR/bench")"
is "4. only these answers" "$(q "SELECT string_agg(DISTINCT what, ', ' ORDER BY what) FROM r.seen")" "already closed, closed, opened, read again"
# a day no close got through on is carried; the last closed day and what is late after it are the account
is "4. closed + late = the cash account" "$( { echo "$ME;"; echo "SELECT (d.closing_balance + day_book_late_cash(r.x(), d.date::date + 1) - r.net('2000-01-01', d.date::date))::float8 FROM day_book d WHERE tenant_id = r.x() AND is_closed ORDER BY date DESC LIMIT 1;"; } | $PSQL | tail -1)" 0
L=$( { echo "$ME;"; cat <<'SQL'
SELECT count(*) || ' days closed, ' || (SELECT count(*) FROM r.seen WHERE what = 'opened') || ' openings saved first, ' || (SELECT count(*) FROM r.seen WHERE what = 'read again') || ' closes told to read again, ' || (SELECT count(*) FROM expenses WHERE tenant_id = r.x()) || ' entries'
  FROM day_book WHERE tenant_id = r.x() AND is_closed AND cash_book_total IS NOT NULL;
SQL
} | $PSQL | tail -1)
# each closed day's figure is the account as the close saw it: its own total, nothing between
is "4. every close is its total" "$(q "SELECT count(*) FROM day_book WHERE tenant_id = r.x() AND is_closed AND closing_balance <> cash_book_total")" 0
echo "ok 4  entries saved while days are closed, 8 at once ($L): each is in a close or late after it, never both"

# ── 5. a big shop
q "SET session_replication_role = replica; INSERT INTO account_transactions (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id)
   SELECT 'big' || g, r.x(), 'C9', CURRENT_DATE - 1000 + g % 990, 'IN', 1, 'CASH', 'SALE', 'b' || g FROM generate_series(1, 200000) g"
q "ANALYZE account_transactions"
MS=$( { echo "$ME;"; echo "EXPLAIN (ANALYZE, TIMING OFF) SELECT day_book_stamp(r.x(), CURRENT_DATE - 1);"; echo "EXPLAIN (ANALYZE, TIMING OFF) SELECT save_day_book(r.x(), 'CLOSE', CURRENT_DATE - 1, 'big', p_opening => 1, p_closing => 1, p_seen => day_book_stamp(r.x(), CURRENT_DATE - 1));"; } | $PSQL | sed -n 's/^Execution Time: //p' | tr '\n' ' ')
echo "ok 5  200,000 cash-book rows: the stamp, and the stamp with a close, take $MS"

# ── 6. undo
q "CREATE TABLE r.days AS SELECT * FROM day_book"
$PSQL -1 -f "$HERE/day_book_late_cash_undo.sql"
is "6. undone" "$(bodies) $(q "SELECT count(*) FROM pg_proc WHERE proname IN ('day_book_late_cash', 'day_book_cash_total', 'day_book_drawer')")" "$LIVE 0"
is "6. no day changed" "$(q "SELECT count(*) FROM (SELECT * FROM day_book EXCEPT SELECT * FROM r.days) z")" 0
is "6. a close still works" "$( { echo "$ME;"; echo "SELECT save_day_book(r.x(), 'CLOSE', CURRENT_DATE, 'u', p_opening => 1, p_closing => 1, p_seen => day_book_stamp(r.x(), CURRENT_DATE)) -> 'day' ->> 'cash_book_total' IS NULL;"; } | $PSQL | tail -1)" t
$PSQL -1 -f "$M" 2>/dev/null
is "6. put on again" "$(bodies) $( { echo "$ME;"; echo "SELECT day_book_late_cash(r.x(), CURRENT_DATE + 1) IS NULL;"; } | $PSQL | tail -1)" "$NOW t"
q "ALTER TABLE day_book DROP COLUMN cash_book_total, DROP COLUMN cash_book_before, DROP COLUMN cash_book_opening, DROP COLUMN cash_book_account_id, DROP COLUMN late_cash"
$PSQL -1 -f "$HERE/day_book_late_cash_undo.sql"
is "6. undone with the columns dropped" "$(bodies)" "$LIVE"
echo "ok 6  undone: the recorded bodies, no day changed, a close works; put on again; the columns can be dropped"
echo "ALL OK"
