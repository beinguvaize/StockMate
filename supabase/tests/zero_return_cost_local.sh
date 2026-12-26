#!/bin/sh
# 20270301 on a throwaway local Postgres 17 with every migration of the repo (scripts/rules-db/replay.sh).
# Never on Supabase. usage: sh zero_return_cost_local.sh [port]
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); PORT=${1:-54371}
RULES_DB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/zeroret.XXXXXX"); export RULES_DB_DIR
trap 'sh "$HERE/../../scripts/rules-db/replay.sh" stop; rm -rf "$RULES_DB_DIR"' EXIT INT TERM
# supabase/reference gets the new body after the apply; until then the replay ends on that one line, with the database up
sh "$HERE/../../scripts/rules-db/replay.sh" "$PORT" > "$RULES_DB_DIR/replay.log" 2>&1 \
  || [ "$(cat "$RULES_DB_DIR/replay.log")" = 'not the body in supabase/reference: gl_post_sales_return_row' ] || { cat "$RULES_DB_DIR/replay.log"; exit 1; }
q() { /Applications/Postgres.app/Contents/Versions/17/bin/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d rules "$@"; }
die() { echo "FAILED: $*"; exit 1; }
defs() { q -c "SELECT oid::regprocedure || ' ' || md5(prosrc) || ' ' || proowner::regrole || ' ' || COALESCE(proacl::text, '') || ' ' || COALESCE(proconfig::text, '') || ' ' || provolatile::text || prosecdef::text FROM pg_proc WHERE pronamespace = 'public'::regnamespace ORDER BY 1"; }
M="$HERE/../migrations/20270301_zero_return_cost.sql"; U="$HERE/zero_return_cost_undo.sql"; T="$HERE/zero_return_cost_test.sql"
out="$RULES_DB_DIR/out"

defs > "$RULES_DB_DIR/with"
q -f "$M" > "$out" 2>&1 && die "it ran twice"
grep -q 'is not the body this was written against' "$out" || die "$(cat "$out")"
q -f "$U"; defs > "$RULES_DB_DIR/without"
[ "$(diff "$RULES_DB_DIR/with" "$RULES_DB_DIR/without" | grep -c '^<')" = 1 ] || die "more than one function differs"
q -f "$T" > "$out" 2>&1 || true
grep -q 'FAIL 1: -' "$out" || die "without the migration the test should fail: $(grep -m1 ERROR "$out")"
q -f "$M"; defs | cmp -s - "$RULES_DB_DIR/with" || die "applied after the undo it is not the same"
q -f "$T" > "$out" 2>&1 || true
grep -q 'ALL OK zero_return_cost' "$out" || die "$(grep -m1 ERROR "$out")"
echo "ALL OK: fails without it, passes with it, undone exactly, one function changed"
