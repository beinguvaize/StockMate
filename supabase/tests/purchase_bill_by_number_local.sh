#!/bin/sh
# 20270303 on a throwaway local Postgres 17 with every migration of the repo (scripts/rules-db/replay.sh).
# Never on Supabase. usage: sh purchase_bill_by_number_local.sh [port]
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); PORT=${1:-54371}
RULES_DB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/billno.XXXXXX"); export RULES_DB_DIR
trap 'sh "$HERE/../../scripts/rules-db/replay.sh" stop; rm -rf "$RULES_DB_DIR"' EXIT INT TERM
out="$RULES_DB_DIR/out"
die() { echo "FAILED: $*"; exit 1; }
# Until the reference copy is taken again after 20270303 is live, replay.sh says that this one body differs from it.
sh "$HERE/../../scripts/rules-db/replay.sh" "$PORT" > "$out" 2>&1 ||
  [ "$(cat "$out")" = 'not the body in supabase/reference: purchases_assign_bill_id' ] || die "$(cat "$out")"
q() { /Applications/Postgres.app/Contents/Versions/17/bin/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d rules "$@"; }
# every function's body, owner, grants, settings, volatility and signature, and every trigger
defs() { q -c "SELECT oid::regprocedure || ' ' || md5(prosrc) || ' ' || proowner::regrole || ' ' || COALESCE(proacl::text, '') || ' ' || COALESCE(proconfig::text, '') || ' ' || provolatile::text || prosecdef::text FROM pg_proc WHERE pronamespace = 'public'::regnamespace ORDER BY 1" \
  -c "SELECT pg_get_triggerdef(oid) || tgenabled::text FROM pg_trigger WHERE NOT tgisinternal ORDER BY 1"; }
M="$HERE/../migrations/20270303_purchase_bill_by_number.sql"; U="$HERE/purchase_bill_by_number_undo.sql"; T="$HERE/purchase_bill_by_number_test.sql"

defs > "$RULES_DB_DIR/with"
q -f "$M" > "$out" 2>&1 && die "it ran twice"
grep -q 'is not the body this was written against' "$out" || die "$(cat "$out")"
q -f "$U"; defs > "$RULES_DB_DIR/without"
[ "$(q -c "SELECT md5(prosrc) FROM pg_proc WHERE proname = 'purchases_assign_bill_id'")" = 6010e3939d567e2959c1b59d456f10c4 ] || die "the undo does not give back the body from before"
[ "$(diff "$RULES_DB_DIR/with" "$RULES_DB_DIR/without" | sed -nE 's/ [0-9a-f]{32} / /; s/^[<>] //p' | sort -u | wc -l | tr -d ' ')" = 1 ] || die "more than one body differs: $(diff "$RULES_DB_DIR/with" "$RULES_DB_DIR/without")"
echo "ok 1  one body differs, nothing else about any function or trigger"
q -v with=0 -f "$T" > "$out" 2>&1 || true
grep -q 'RESULT' "$out" || die "$(grep -m2 ERROR "$out")"
echo "-- before 20270303"; sed -n 's/^.*NOTICE:  //p' "$out"; grep -o 'RESULT.*' "$out"
grep -q 'RESULT 7 of 21 wrong' "$out" || die "before the migration 7 checks should be wrong"
q -f "$M"; defs | cmp -s - "$RULES_DB_DIR/with" || die "applied after the undo it is not the same"
q -v with=1 -f "$T" > "$out" 2>&1 || true
echo "-- after 20270303"; sed -n 's/^.*NOTICE:  //p' "$out"; grep -o 'RESULT.*' "$out" || die "$(grep -m2 ERROR "$out")"
grep -q 'RESULT 0 of 21 wrong' "$out" || die "after the migration nothing should be wrong"
q -f "$U"; defs | cmp -s - "$RULES_DB_DIR/without" || die "the second undo differs"
echo "ok 2  undone exactly"
echo "ALL OK"
