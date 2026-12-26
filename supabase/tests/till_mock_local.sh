#!/bin/sh
# Holds the till's pretend server (desktop-rs/sync/src/mock) against the server's own functions, on the
# throwaway local Postgres 17 of scripts/rules-db/replay.sh (main's migrations, one after the other); then
# runs the comparison in desktop-rs/sync/src/realserver_tests.rs. Never Supabase, and NOT production: the
# replay has the captured tables only and stand-ins for tenants and auth.users.
#
#   supabase/tests/till_mock_local.sh [--seed N] [--also FILE]... [--closing FILE] [cargo test options, e.g. --offline --locked]
#
# --also: a copy of a step that is not on main, applied after main's migrations; more than once, in the order
# given, and before --closing. For 20270253: 20270262, 20270265, 20270272, 20270274 and then itself, and
# before them a file with what they look for and the replay leaves out: transfer_inventory_atomic,
# complete_production_order, write_off_batch, the table production_orders and tenants.slug. The
# pretend server sees whether that step is there: it then holds a return to what the bill has left and
# goes by the bill's own lines, as the server does.
#
# --closing: a copy of 20270295 while it is not on main. It is applied after main's migrations, and the
# pretend server and the till then settle the roundings with a bill's last return, as they do once the
# server has that step.
#
# Also some 1200 requests with 450 bills by chance, the same ones for the same --seed N (a number above
# 0). Without it 1234, which once found a difference: the bill discount takes all of the goods, and the
# goods do not end in whole paise. Env: PG_BIN (default Postgres.app 17), TILL_PG_PORT.
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${TILL_PG_PORT:-54417}
REPO=$(cd "$(dirname "$0")/../.." && pwd)
SEED=1234
[ "${1:-}" != --seed ] || { SEED=${2:?a number}; shift 2; }
ALSO=
while [ "${1:-}" = --also ]; do
  ALSO="$ALSO$(cd "$(dirname "${2:?a file}")" && pwd)/$(basename "$2")
"; shift 2
done
CLOSING=
[ "${1:-}" != --closing ] || { CLOSING=$(cd "$(dirname "${2:?a file}")" && pwd)/$(basename "$2"); shift 2; }
[ "$PORT" != 5432 ] || { echo "refusing the default port 5432" >&2; exit 2; }
DIR=$(mktemp -d "${TMPDIR:-/tmp}/tillmock.XXXXXX")
replay() { RULES_DB_DIR=$DIR sh "$REPO/scripts/rules-db/replay.sh" "$1"; }
cleanup() { replay stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM
# compiled first: the cluster runs only while it is asked
(cd "$REPO/desktop-rs" && cargo test "$@" -p bookledger-sync --lib --no-run)
replay "$PORT" >/dev/null
PSQL="$BIN/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p $PORT -U postgres -d rules"
# till_status -> get_my_effective_plan -> plan_rank, from before the migrations that are replayed
sed -n '/FUNCTION public.plan_rank/,/^\$\$;/p' "$REPO/supabase/migrations/20260904_plan_gate_knows_current_plans.sql" | $PSQL
$PSQL -c "ALTER DATABASE rules SET timezone = 'UTC'" -c "SELECT count(*) || ' till functions' FROM pg_proc WHERE proname LIKE 'till\_%'"
printf %s "$ALSO" | while IFS= read -r f; do $PSQL -1 -f "$f" </dev/null; echo "with $(basename "$f")"; done
[ -z "$CLOSING" ] || { $PSQL -1 -f "$CLOSING"; echo "with $(basename "$CLOSING")"; }
cd "$REPO/desktop-rs"
TILL_CLOSING=$CLOSING TILL_SEED=$SEED TILL_PG_PORT=$PORT TILL_PG_DB=rules TILL_PSQL="$BIN/psql" cargo test "$@" -p bookledger-sync --lib -- --ignored --nocapture the_mock_answers_as_the_server_does
