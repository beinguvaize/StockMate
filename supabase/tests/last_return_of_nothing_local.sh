#!/bin/sh
# 20270298 on a throwaway local Postgres 17 with every migration of the repo (scripts/rules-db/replay.sh).
# Never on Supabase. usage: sh last_return_of_nothing_local.sh [port]
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); PORT=${1:-54371}
RULES_DB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/lastret.XXXXXX"); export RULES_DB_DIR
trap 'sh "$HERE/../../scripts/rules-db/replay.sh" stop; rm -rf "$RULES_DB_DIR"' EXIT INT TERM
sh "$HERE/../../scripts/rules-db/replay.sh" "$PORT" > /dev/null
q() { /Applications/Postgres.app/Contents/Versions/17/bin/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d rules "$@"; }
die() { echo "FAILED: $*"; exit 1; }
defs() { q -c "SELECT oid::regprocedure || ' ' || md5(prosrc) || ' ' || proowner::regrole || ' ' || COALESCE(proacl::text, '') || ' ' || COALESCE(proconfig::text, '') || ' ' || provolatile::text || prosecdef::text FROM pg_proc WHERE pronamespace = 'public'::regnamespace ORDER BY 1"; }
M="$HERE/../migrations/20270298_last_return_of_nothing.sql"; U="$HERE/last_return_of_nothing_undo.sql"; T="$HERE/last_return_of_nothing_test.sql"
out="$RULES_DB_DIR/out"

defs > "$RULES_DB_DIR/with"
q -f "$M" > "$out" 2>&1 && die "it ran twice"
grep -q 'is not the body this was written against' "$out" || die "$(cat "$out")"
q -f "$U"; defs > "$RULES_DB_DIR/without"
[ "$(diff "$RULES_DB_DIR/with" "$RULES_DB_DIR/without" | grep -c '^<')" = 1 ] || die "more than one function differs"
q -f "$T" > "$out" 2>&1 || true
grep -q 'client_refunds_amount_check' "$out" || die "without the migration the test should fail: $(grep -m1 ERROR "$out")"
q -f "$M"; defs | cmp -s - "$RULES_DB_DIR/with" || die "applied after the undo it is not the same"
q -f "$T" > "$out" 2>&1 || true
grep -q 'ALL OK last_return_of_nothing' "$out" || die "$(grep -m1 ERROR "$out")"
echo "ALL OK: fails without it, passes with it, undone exactly, one function changed"
