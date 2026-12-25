#!/bin/sh
# Build a throwaway Postgres 17 from supabase/reference/, run the rule
# fixtures, and tear it down. Local only: a private cluster in a temporary
# directory, listening on 127.0.0.1 only (no unix socket).
# It never contains shop data and never talks to Supabase.
#
#   scripts/rules-db/run.sh [--captured | --migrated] [--mark] [fixture.json ...]
#
# With no mode: production as the repo describes it today (replay.sh: the definitions
# captured on 5 Dec 2026 and every migration after them). Every fixture that does not
# run is printed with its reason.
#
# --captured: production of 6 Dec 2026: the captured definitions (a body the reference
# has replaced since comes from as_captured/), prod_like_grants.sql (the grants the
# repo's migrations gave the functions), then every file in applied-migrations.txt,
# then prod_today.sql (production's text, that day, of bodies rewritten in place).
# --migrated: the same, then every file in pending-migrations.txt in order, then
# migration_checks.sql.
#
# Env: RULES_DB_DIR (default: a new mktemp dir), RULES_DB_PORT (default 54329).
set -eu
BIN=/Applications/Postgres.app/Contents/Versions/17/bin
HERE=$(cd "$(dirname "$0")" && pwd)
PORT=${RULES_DB_PORT:-54329}
DIR=${RULES_DB_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/rules-db.XXXXXX")}
case "$PORT" in 5432) echo "refusing the default port 5432" >&2; exit 2;; esac
[ -x "$BIN/postgres" ] || { echo "Postgres 17 not found at $BIN" >&2; exit 2; }
"$BIN/postgres" --version | grep -q ' 17\.' || { echo "need Postgres 17" >&2; exit 2; }

DATA="$DIR/data"; HOST=127.0.0.1
case " $* " in *" --captured "*|*" --migrated "*) MODE=december;; *) MODE=today;; esac
cleanup() { "$BIN/pg_ctl" -D "$DATA" -m fast stop >/dev/null 2>&1 || true; [ -n "${RULES_DB_KEEP_LOG:-}" ] && cp "$DIR/pg.log" "$RULES_DB_KEEP_LOG" 2>/dev/null; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM

if [ "$MODE" = today ]; then
  RULES_DB_DIR="$DIR" sh "$HERE/replay.sh" "$PORT"
  python3 "$HERE/run_fixtures.py" "$PORT" "$HOST" --today "$@"
  exit
fi

# Same collation as production: ICU, en-US (datcollate en_US.UTF-8, provider i).
"$BIN/initdb" -D "$DATA" -U postgres -A trust -E UTF8 --locale-provider=icu --icu-locale=en-US --locale=en_US.UTF-8 >/dev/null
"$BIN/pg_ctl" -D "$DATA" -l "$DIR/pg.log" -w \
  -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off -c TimeZone=Asia/Kolkata" start >/dev/null
"$BIN/createdb" -h "$HOST" -p "$PORT" -U postgres rules

T0=$(date +%s)
python3 "$HERE/build_schema.py" > "$DIR/schema.sql"
"$BIN/psql" -X -q -v ON_ERROR_STOP=1 -h "$HOST" -p "$PORT" -U postgres -d rules -f "$DIR/schema.sql" >/dev/null
"$BIN/psql" -X -q -v ON_ERROR_STOP=1 -h "$HOST" -p "$PORT" -U postgres -d rules -f "$HERE/harness.sql" >/dev/null
echo "schema loaded in $(( $(date +%s) - T0 ))s; collation: $("$BIN/psql" -X -At -h "$HOST" -p "$PORT" -U postgres -d rules -c "select datcollate||' / '||datlocprovider::text||' / '||coalesce(datlocale,'')||' / '||version() from pg_database where datname='rules'")"
"$BIN/psql" -X -q -v ON_ERROR_STOP=1 -h "$HOST" -p "$PORT" -U postgres -d rules -f "$HERE/prod_like_grants.sql" >/dev/null
grep -v '^[[:space:]]*\(#\|$\)' "$HERE/applied-migrations.txt" | while read -r m; do
  "$BIN/psql" -X -q -v ON_ERROR_STOP=1 -h "$HOST" -p "$PORT" -U postgres -d rules -1 -f "$HERE/../../$m" >/dev/null
  echo "applied (on production): $m"
done
# production's text of the functions 20270141/20270146 rewrote in place
"$BIN/psql" -X -q -v ON_ERROR_STOP=1 -h "$HOST" -p "$PORT" -U postgres -d rules -1 -f "$HERE/prod_today.sql" >/dev/null
echo "loaded production's text (2026-12-06): prod_today.sql"
case " $* " in *" --migrated "*)
  "$BIN/psql" -X -q -v ON_ERROR_STOP=1 -h "$HOST" -p "$PORT" -U postgres -d rules -f "$HERE/snapshot_before.sql" >/dev/null
  "$BIN/psql" -X -q -v ON_ERROR_STOP=1 -h "$HOST" -p "$PORT" -U postgres -d rules -f "$HERE/applied_md5.sql" >/dev/null
  # what the reference says production hashes to, for migration_checks.sql
  python3 -c "import glob,hashlib,json,sys; m=json.load(open(sys.argv[1])); m['functions'] += [{'md5': hashlib.md5(open(f,'rb').read()).hexdigest()} for f in glob.glob(sys.argv[2] + '/*.sql')]; print('CREATE TABLE harness.manifest_md5 AS SELECT unnest(ARRAY[' + ','.join(repr(f['md5']) for f in m['functions']) + ']) AS md5;')" \
    "$HERE/../../supabase/reference/prod-functions/MANIFEST.json" "$HERE/as_captured" | "$BIN/psql" -X -q -v ON_ERROR_STOP=1 -h "$HOST" -p "$PORT" -U postgres -d rules >/dev/null
  grep -v '^[[:space:]]*\(#\|$\)' "$HERE/pending-migrations.txt" | while read -r m; do
    "$BIN/psql" -X -q -v ON_ERROR_STOP=1 -h "$HOST" -p "$PORT" -U postgres -d rules -1 -f "$HERE/../../$m" >/dev/null
    echo "migration applied (pending): $m"
  done
  "$BIN/psql" -X -q -v ON_ERROR_STOP=1 -h "$HOST" -p "$PORT" -U postgres -d rules -f "$HERE/migration_checks.sql"
  ;;
esac
python3 "$HERE/run_fixtures.py" "$PORT" "$HOST" "$@"
