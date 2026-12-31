#!/bin/sh
# 20270270 on a throwaway local Postgres 17: before, 20,000 lines of one second clash;
# after, none do; undone, the default is production's text again. A few seconds.
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54365).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${PG_TEST_PORT:-54365}
HERE=$(cd "$(dirname "$0")" && pwd)
case "$PORT" in 5432) echo "refusing the default port 5432" >&2; exit 2;; esac
DIR=$(mktemp -d "${TMPDIR:-/tmp}/vanlog.XXXXXX")
cleanup() { "$BIN/pg_ctl" -D "$DIR/data" -m fast stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM
"$BIN/initdb" -D "$DIR/data" -U postgres -A trust -E UTF8 --locale=C >/dev/null
"$BIN/pg_ctl" -D "$DIR/data" -l "$DIR/pg.log" -w -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off -c TimeZone=UTC" start >/dev/null
PSQL="$BIN/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p $PORT -U postgres -d postgres"
die() { echo "FAIL $*" >&2; exit 1; }
WANT=$(python3 -c "import json,sys; print(next(c['default'] for c in json.load(open(sys.argv[1]))['tables']['vehicle_stock_movements']['columns'] if c['name'] == 'id'))" "$HERE/../reference/prod-tables.json")
$PSQL -c "CREATE TABLE vehicle_stock_movements (id text PRIMARY KEY DEFAULT $WANT, n int)"
now() { $PSQL -c "SELECT pg_get_expr(adbin, adrelid) FROM pg_attrdef WHERE adrelid = 'vehicle_stock_movements'::regclass"; }
FIRST=$(now)
clash() { $PSQL -c "TRUNCATE vehicle_stock_movements; INSERT INTO vehicle_stock_movements (n) SELECT generate_series(1, 20000)" 2>&1 | grep -c 'duplicate key' || true; }
[ "$(clash)" = 1 ] || die "1. 20,000 lines did not clash"
echo "ok 1  before: 20,000 lines in one second are refused, two drew one id"
$PSQL -1 -f "$HERE/../migrations/20270270_van_log_full_ids.sql"; $PSQL -1 -f "$HERE/../migrations/20270270_van_log_full_ids.sql"
for i in 1 2 3 4 5; do [ "$(clash)" = 0 ] || die "2. clash"; done
[ "$($PSQL -c "SELECT count(*) FROM vehicle_stock_movements WHERE id ~ '^VSM-[0-9]{10}-[0-9a-f-]{36}$'")" = 20000 ] || die "2. the id's form"
echo "ok 2  after: 5 x 20,000 lines, none clash; run twice"
$PSQL -1 -f "$HERE/van_log_full_ids_undo.sql"
[ "$(now)" = "$FIRST" ] || die "3. undo"
echo "ok 3  undone: production's default again"
echo "ALL OK"
