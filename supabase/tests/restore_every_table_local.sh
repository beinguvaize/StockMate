#!/bin/sh
# restore_every_table_test.sql on a throwaway local Postgres 17 (scripts/rules-db/replay.sh),
# never on Supabase.
#
#   supabase/tests/restore_every_table_local.sh            the test
#   supabase/tests/restore_every_table_local.sh --guards   and once more for each trigger
#       function that stands aside for a restore, with its guard made blind: in that copy of
#       the database alone, the words that ask "is this a restore?" are answered "no". It prints
#       which ones the test then catches. One that is not caught did nothing to these rows. When
#       this was written: 29 of 33. The other four cannot act here: two refuse a client login only
#       (a restore runs as the database), one fills a column that is never blank, and one needs a
#       request from a registered device.
#
# The local copy holds the captured tables only, not all of the shop's: the test says how many.
# Env: RULES_DB_PORT (default 54370).
set -eu
unset PGHOSTADDR PGSERVICE PGSERVICEFILE PGOPTIONS   # PGHOSTADDR would win over -h
HERE=$(cd "$(dirname "$0")" && pwd)
BIN=/Applications/Postgres.app/Contents/Versions/17/bin
PORT=${RULES_DB_PORT:-54370}
RULES_DB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/restore-every.XXXXXX"); export RULES_DB_DIR
REPLAY="$HERE/../../scripts/rules-db/replay.sh"
cleanup() { sh "$REPLAY" stop; rm -rf "${RULES_DB_DIR:?}"; }
trap cleanup EXIT INT TERM
sh "$REPLAY" "$PORT" >/dev/null
q() { "$BIN/psql" -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d rules "$@"; }
q -f "$HERE/restore_every_table_test.sql"
[ "${1:-}" = --guards ] || exit 0

q -c "SELECT DISTINCT p.proname FROM pg_trigger t JOIN pg_proc p ON p.oid = t.tgfoid JOIN pg_class c ON c.oid = t.tgrelid
       WHERE NOT t.tgisinternal AND t.tgenabled <> 'D' AND (t.tgtype & 4 = 4 OR t.tgtype & 8 = 8)
         AND c.relname IN (SELECT table_name FROM public.shop_backup_tables())
         AND p.prosrc ~* 'is_restoring\(\)|app\.restoring' ORDER BY 1" > "$RULES_DB_DIR/guarded"
caught=0; missed=''
while read -r fn; do
  q -c "SELECT pg_get_functiondef('public.$fn'::regproc)" > "$RULES_DB_DIR/asis.sql"
  sed -E "s/(public\.)?is_restoring\(\)/false/g; s/current_setting\('app\.restoring', *true\)/'off'/g" "$RULES_DB_DIR/asis.sql" > "$RULES_DB_DIR/blind.sql"
  q -f "$RULES_DB_DIR/blind.sql"
  if said=$(q -f "$HERE/restore_every_table_test.sql" 2>&1 >/dev/null); then missed="$missed $fn"
  else caught=$((caught + 1)); echo "caught  $fn: $(printf '%s' "$said" | sed -n 's/^.*ERROR:  //p' | cut -c1-200)"; fi
  q -f "$RULES_DB_DIR/asis.sql"
done < "$RULES_DB_DIR/guarded"
echo "$caught of $(grep -c . "$RULES_DB_DIR/guarded") caught; not caught:${missed:- none}"
