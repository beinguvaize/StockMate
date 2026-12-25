#!/bin/sh
# Run void_takes_its_cash_rows_test.sql on a throwaway local Postgres 17,
# never on Supabase. The tables and bodies of supabase/reference, with the cash
# book and GL bodies of 20270109, 20270122, 20270132 and 20270167: post_sale_to_ledger then
# has production's md5 (2acd0a87..., 20270148).
# Shows: the test fails without 20270255, passes with it, a second apply is
# refused, and the undo gives back the exact function text.
#
#   supabase/tests/void_takes_its_cash_rows_local.sh
#
# Env: PG_BIN (default Postgres.app 17), VOID_CASH_PORT (default 54332).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${VOID_CASH_PORT:-54332}
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
RIG="$ROOT/scripts/rules-db"; MIG="$ROOT/supabase/migrations"; T="$ROOT/supabase/tests"
case "$PORT" in 5432) echo "refusing the default port 5432" >&2; exit 2;; esac
"$BIN/postgres" --version | grep -q ' 17\.' || { echo "need Postgres 17 at $BIN" >&2; exit 2; }
DIR=$(mktemp -d "${TMPDIR:-/tmp}/voidcash.XXXXXX")
cleanup() { "$BIN/pg_ctl" -D "$DIR/data" -m fast stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM
"$BIN/initdb" -D "$DIR/data" -U postgres -A trust -E UTF8 --locale-provider=icu --icu-locale=en-US --locale=en_US.UTF-8 >/dev/null
"$BIN/pg_ctl" -D "$DIR/data" -l "$DIR/pg.log" -w \
  -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off -c TimeZone=Asia/Kolkata" start >/dev/null
PSQL="$BIN/psql -X -q -v ON_ERROR_STOP=1 -h 127.0.0.1 -p $PORT -U postgres -d postgres"

# The tables and bodies of supabase/reference as they are (not rules-db's older bodies).
python3 -B -c 'import sys; sys.path.insert(0, sys.argv[1]); import build_schema as b; b.CAPTURED = "/none"; b.main()' "$RIG" > "$DIR/schema.sql"
$PSQL -f "$DIR/schema.sql" >/dev/null
$PSQL -f "$RIG/harness.sql" >/dev/null
# Bodies main's migrations gave the cash book and the books, taken from there:
# not every one is in supabase/reference.
def() { # migration, function names
  m=$1; shift
  for f in "$@"; do
    awk -v n="$f" '$0 ~ "^CREATE.* FUNCTION public\\." n "\\(" { sub(/^CREATE FUNCTION/, "CREATE OR REPLACE FUNCTION"); on = 1 } on { print } on && /^(END *)?\$(function|fn)?\$;/ { exit }' "$MIG"/$m
  done
}
$PSQL -c 'CREATE ROLE anon' -c 'CREATE ROLE authenticated' -c 'CREATE ROLE service_role' >/dev/null
{ echo 'SET check_function_bodies = off;'
  def '20270109_*' ledger_account_provision
  def '20270122_*' tg_account_transactions_updated_at_filled
  def '20270132_*' post_sale_to_ledger audit_sale_ledger
  def '20270167_*' sale_void_for_books gl_post_sales_return_row gl_post_sales_returns gl_post_sales get_pl_ranged
  echo 'CREATE OR REPLACE TRIGGER trg_account_transactions_updated_at_filled BEFORE INSERT ON public.account_transactions
          FOR EACH ROW EXECUTE FUNCTION public.tg_account_transactions_updated_at_filled();'
} > "$DIR/bodies.sql"
$PSQL -f "$DIR/bodies.sql" >/dev/null
md5() { $PSQL -At -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.post_sale_to_ledger()'::regprocedure"; }
run() { $PSQL -f "$T/void_takes_its_cash_rows_test.sql" 2>&1 | sed -n 's/.*ERROR: *//p' | head -1; }
BEFORE=$(md5)
[ "$BEFORE" = 2acd0a87be6f2736d30238f4ff0708ca ] || { echo "post_sale_to_ledger is not production's text: $BEFORE" >&2; exit 1; }
R=$(run); echo "without 20270255: $R"
case "$R" in "FAIL a1"*) ;; *) echo "expected FAIL a1" >&2; exit 1;; esac
$PSQL -1 -f "$MIG/20270255_void_takes_its_cash_rows.sql"
R=$(run); echo "with 20270255: $R"
case "$R" in "ALL OK"*) ;; *) exit 1;; esac
if $PSQL -1 -f "$MIG/20270255_void_takes_its_cash_rows.sql" >/dev/null 2>&1; then echo "a second apply went through" >&2; exit 1; fi
echo "second apply refused"
$PSQL -1 -f "$T/void_takes_its_cash_rows_undo.sql"
[ "$(md5)" = "$BEFORE" ] || { echo "the undo is not exact" >&2; exit 1; }
echo "undo exact"
