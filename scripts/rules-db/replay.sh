#!/bin/sh
# Production as the repo describes it today: the function bodies and tables captured on
# 5 Dec 2026, then every migration in supabase/migrations after 20270107, one after the other.
# A throwaway local Postgres 17 on 127.0.0.1. No shop data, no Supabase.
#
#   scripts/rules-db/replay.sh [port]     builds it and leaves it running (default 54370);
#                                         database "rules", user postgres
#   scripts/rules-db/replay.sh stop
#
# run.sh --today builds the same and runs the fixtures on it.
# The files of the database night go in the order of that night and not of their numbers: 20270272
# refuses void_sale once 20270232 is in it.
#
# Not production: only the captured tables are here (tenants and auth.users are stand-ins),
# so some migrations stop part-way. Each error must be listed in replay-errors.txt; a new
# one stops the build. The plan-limit triggers are off (the plans are not in the copy).
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/../.." && pwd)
BIN=/Applications/Postgres.app/Contents/Versions/17/bin; DIR=${RULES_DB_DIR:-${TMPDIR:-/tmp}/rules-db-replay}
if [ -d "$DIR/data" ]; then "$BIN/pg_ctl" -D "$DIR/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "${DIR:?}/data"; fi
[ "${1:-}" = stop ] && exit 0
PORT=${1:-54370}
[ "$PORT" != 5432 ] || { echo "refusing the default port 5432" >&2; exit 2; }
mkdir -p "$DIR"
"$BIN/initdb" -D "$DIR/data" -U postgres -A trust -E UTF8 --locale-provider=icu --icu-locale=en-US --locale=en_US.UTF-8 >/dev/null
"$BIN/pg_ctl" -D "$DIR/data" -l "$DIR/pg.log" -w \
  -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off -c TimeZone=Asia/Kolkata" start >/dev/null
"$BIN/createdb" -h 127.0.0.1 -p "$PORT" -U postgres rules
q() { "$BIN/psql" -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d rules "$@"; }

python3 -B "$HERE/build_schema.py" > "$DIR/schema.sql"
q -f "$DIR/schema.sql" >/dev/null
q -f "$HERE/replay_stand_ins.sql"
q -f "$HERE/harness.sql" >/dev/null
q -f "$HERE/client_roles.sql" >/dev/null
q -f "$HERE/prod_like_grants.sql" >/dev/null
# the shop restore as the repo defines it (20261022 from its section 3 on; what sections
# 1 and 2 rewrote is captured already rewritten)
sed -n '/^-- ── 3\. the bookkeeping for a restore/,$p' "$ROOT/supabase/migrations/20261022_restore_a_shop_exactly.sql" > "$DIR/restore.sql"
[ -s "$DIR/restore.sql" ] || { echo "restore functions not found in 20261022" >&2; exit 2; }
q -f "$DIR/restore.sql" >/dev/null

# two functions that were not captured, as their last migration before 20270108 has them
sed -n '/^CREATE OR REPLACE FUNCTION public\.delete_client_payment/,/^GRANT EXECUTE ON FUNCTION public\.edit_client_payment/p' \
  "$ROOT"/supabase/migrations/20270101_*.sql > "$DIR/client_payment.sql"
[ -s "$DIR/client_payment.sql" ] || { echo "delete_client_payment not found in 20270101" >&2; exit 2; }
q -f "$DIR/client_payment.sql" >/dev/null

: > "$DIR/errors.txt"
NIGHT="262 265 272 274 277 276 223 225 226 227 228 229 230 232 233 234 235 237 240 259"
in_order() {
  night=$NIGHT
  for f in "$ROOT"/supabase/migrations/*.sql; do
    k=$(expr "$(basename "$f")" : '20270\([0-9]*\)_' || true)
    case " $NIGHT " in *" $k "*) continue;; esac
    if [ "${k:-0}" -ge 306 ]; then the_night; fi
    echo "$f"
  done
  the_night
}
the_night() { for k in $night; do ls "$ROOT"/supabase/migrations/20270"${k}"_*.sql; done; night=; }
in_order > "$DIR/files"
while read -r f; do
  n=$(basename "$f" .sql); [ "$(expr "$n" : '\([0-9]*\)')" -gt 20270107 ] || continue
  case $n in
    20270131_*) q -f "$ROOT/tests/fixtures/rules/access/prod_access_state.sql" >/dev/null;;
    20270262_*) python3 -B "$HERE/night_bodies.py" > "$DIR/night_bodies.sql"; q -f "$DIR/night_bodies.sql" >/dev/null;;
    20270140_*) q -f "$ROOT/tests/fixtures/rules/access/prod_access_state_2.sql" >/dev/null;;
  esac
  q -c "SELECT DISTINCT proname FROM pg_proc WHERE pronamespace = 'public'::regnamespace" > "$DIR/names"
  { echo 'SET check_function_bodies = off; SET client_min_messages = warning;'; python3 -B "$HERE/replay_prep.py" "$f" "$DIR/names"; } > "$DIR/one.sql"
  "$BIN/psql" -X -q -At -h 127.0.0.1 -p "$PORT" -U postgres -d rules -f "$DIR/one.sql" 2>&1 >/dev/null \
    | sed -n "s/^.*ERROR:  /$n: /p" >> "$DIR/errors.txt"
done < "$DIR/files"
q -c "SELECT format('ALTER TABLE %s DISABLE TRIGGER %I;', tgrelid::regclass, tgname) FROM pg_trigger WHERE tgfoid::regproc::text ~ 'plan'" | q
# what stopped must be what is known to stop: anything else is a migration this copy got wrong
if ! diff "$HERE/replay-errors.txt" "$DIR/errors.txt" > "$DIR/errors.diff"; then
  echo "migrations stopped at other places than replay-errors.txt says (< listed, > now):" >&2
  cat "$DIR/errors.diff" >&2; exit 1
fi
# and every function the reference has must have come out with the reference's text
q -c "SELECT proname || ' ' || md5(prosrc) FROM pg_proc WHERE pronamespace = 'public'::regnamespace" > "$DIR/bodies"
python3 -B - "$ROOT/supabase/reference/prod-functions" "$DIR/bodies" <<'PY'
import glob, hashlib, os, re, sys
have = set(open(sys.argv[2]).read().split("\n"))
bad = []
for f in sorted(glob.glob(sys.argv[1] + "/*.sql")):
    name = os.path.basename(f)[:-4]
    body = re.search(r"AS (\$\w*\$)(.*)\1", open(f).read(), re.S).group(2)
    if f"{name} {hashlib.md5(body.encode()).hexdigest()}" not in have:
        bad.append(name)
if bad:
    sys.exit("not the body in supabase/reference: " + ", ".join(bad))
PY
echo "replay ready: $BIN/psql -h 127.0.0.1 -p $PORT -U postgres -d rules"
