#!/bin/sh
# Holds the till's pretend server (desktop-rs/sync/src/mock) against the server's own functions, on a
# throwaway local Postgres 17 built by replaying main's migrations; then runs the comparison in
# desktop-rs/sync/src/realserver_tests.rs. Never Supabase, and NOT production: the replay has the
# captured tables only and stand-ins for tenants and auth.users.
#
#   supabase/tests/till_mock_local.sh [--seed N] <replay folder> [cargo test options, e.g. --offline --locked]
#
# <replay folder>: holds build.sh ("sh build.sh PORT" makes the database "rules", "sh build.sh stop"
# removes it). It is copied, not used in place. Also some 1200 requests with 450 bills by chance, the
# same ones for the same --seed N (a number above 0). Without it 1234, which once found a difference:
# the bill discount takes all of the goods, and the goods do not end in whole paise. Env: PG_BIN (default Postgres.app 17), TILL_PG_PORT.
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${TILL_PG_PORT:-54417}
REPO=$(cd "$(dirname "$0")/../.." && pwd)
SEED=1234
[ "${1:-}" != --seed ] || { SEED=${2:?a number}; shift 2; }
FROM=$(cd "${1:?the replay folder}" && pwd); shift
[ "$PORT" != 5432 ] || { echo "refusing the default port 5432" >&2; exit 2; }
[ -f "$FROM/build.sh" ] || { echo "no build.sh in $FROM" >&2; exit 2; }
DIR=$(mktemp -d "${TMPDIR:-/tmp}/tillmock.XXXXXX")
cleanup() { sh "$DIR/build.sh" stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM
rsync -a --exclude /pg --exclude /pg.log "$FROM/" "$DIR/"
# the same rules as in this tree, or the comparison is about something else
for part in migrations reference; do diff -rq "$REPO/supabase/$part" "$DIR/supabase/$part" >&2 || { echo "the replay has other $part than this tree" >&2; exit 1; }; done
# compiled first: the cluster runs only while it is asked
(cd "$REPO/desktop-rs" && cargo test "$@" -p bookledger-sync --lib --no-run)
sh "$DIR/build.sh" "$PORT" >/dev/null
PSQL="$BIN/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p $PORT -U postgres -d rules"
# till_status -> get_my_effective_plan -> plan_rank, from before the migrations that are replayed
sed -n '/FUNCTION public.plan_rank/,/^\$\$;/p' "$REPO/supabase/migrations/20260904_plan_gate_knows_current_plans.sql" | $PSQL
$PSQL -c "ALTER DATABASE rules SET timezone = 'UTC'" -c "SELECT count(*) || ' till functions' FROM pg_proc WHERE proname LIKE 'till\_%'"
cd "$REPO/desktop-rs"
TILL_SEED=$SEED TILL_PG_PORT=$PORT TILL_PG_DB=rules TILL_PSQL="$BIN/psql" cargo test "$@" -p bookledger-sync --lib -- --ignored --nocapture the_mock_answers_as_the_server_does
