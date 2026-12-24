#!/bin/sh
# Run void_takes_its_cash_rows_test.sql on a throwaway local Postgres 17,
# never on Supabase. Production's captured definitions (supabase/reference,
# as scripts/rules-db/run.sh loads them) plus 20270132, 20270161 and 20270167:
# post_sale_to_ledger then has production's md5 (2acd0a87..., 20270148).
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

python3 "$RIG/build_schema.py" > "$DIR/schema.sql"
$PSQL -f "$DIR/schema.sql" >/dev/null
$PSQL -f "$RIG/harness.sql" >/dev/null
$PSQL -f "$RIG/prod_like_grants.sql" >/dev/null
grep -v '^[[:space:]]*\(#\|$\)' "$RIG/applied-migrations.txt" | while read -r m; do $PSQL -1 -f "$ROOT/$m" >/dev/null; done
# audit_sale_ledger's text before 20270132 is not in the repo, so that one
# line of its guard is left out here; the grants are the ones it asks for.
python3 - "$MIG/20270132_collections_are_receipts.sql" > "$DIR/132.sql" <<'PY'
import re, sys
s, n = re.subn(r",\n\s*\('public\.audit_sale_ledger\(uuid\)',\s*'[0-9a-f]{32}'\)", "", open(sys.argv[1]).read(), count=1)
assert n == 1
sys.stdout.write(s)
PY
$PSQL -c "REVOKE ALL ON FUNCTION public.settle_client_payment(text,uuid,text,numeric,date,text,text,text) FROM PUBLIC, anon;
          GRANT EXECUTE ON FUNCTION public.settle_client_payment(text,uuid,text,numeric,date,text,text,text) TO authenticated, service_role;"
$PSQL -1 -f "$DIR/132.sql" >/dev/null
$PSQL -1 -f "$RIG/prod_today.sql" >/dev/null
$PSQL -1 -f "$MIG/20270161_void_restores_only_unreturned.sql" >/dev/null
$PSQL -1 -f "$MIG/20270167_void_bill_drops_its_returns.sql" >/dev/null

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
