#!/bin/sh
# 20270304 on a throwaway local Postgres 17 with every migration of the repo (scripts/rules-db/replay.sh).
# Never on Supabase. usage: sh edit_bill_keeps_numbers_local.sh [port]
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); PORT=${1:-54371}
RULES_DB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/ebno.XXXXXX"); export RULES_DB_DIR
trap 'sh "$HERE/../../scripts/rules-db/replay.sh" stop; rm -rf "$RULES_DB_DIR"' EXIT INT TERM
out="$RULES_DB_DIR/out"
die() { echo "FAILED: $*"; exit 1; }
# Until the reference copies are taken again after 20270303 and 20270304 are live, replay.sh says that these bodies differ.
sh "$HERE/../../scripts/rules-db/replay.sh" "$PORT" > "$out" 2>&1 ||
  ! grep -vE '^not the body in supabase/reference: ((edit_purchase_bill|purchases_assign_bill_id)[, ]*)+$' "$out" || die "$(cat "$out")"
q() { /Applications/Postgres.app/Contents/Versions/17/bin/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d rules "$@"; }
# Three functions the replayed copy lacks (made on production before the repo kept them)
B="$HERE/prod_bodies_20261206"; PSQL="/Applications/Postgres.app/Contents/Versions/17/bin/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p $PORT -U postgres -d rules"; BODIES=$B
eval "$(sed -n '/^install()/,/^}/p' "$HERE/purchase_gst_local.sh")"
grep -E '^install (recost_purchase_batches|purchase_line_tax_verdict) ' "$HERE/purchase_gst_local.sh" > "$RULES_DB_DIR/install.sh"
. "$RULES_DB_DIR/install.sh"
awk '/CREATE OR REPLACE FUNCTION/,/^\$[a-z]*\$;|^\$\$;/' "$HERE/../migrations/20260722_resync_purchase_batch.sql" | q
# every function's body, owner, grants, settings, volatility and signature, and every trigger
defs() { q -c "SELECT oid::regprocedure || ' ' || md5(prosrc) || ' ' || proowner::regrole || ' ' || COALESCE(proacl::text, '') || ' ' || COALESCE(proconfig::text, '') || ' ' || provolatile::text || prosecdef::text FROM pg_proc WHERE pronamespace = 'public'::regnamespace ORDER BY 1" \
  -c "SELECT pg_get_triggerdef(oid) || tgenabled::text FROM pg_trigger WHERE NOT tgisinternal ORDER BY 1"; }
M="$HERE/../migrations/20270304_edit_bill_keeps_numbers.sql"; U="$HERE/edit_bill_keeps_numbers_undo.sql"; T="$HERE/edit_bill_keeps_numbers_test.sql"

defs > "$RULES_DB_DIR/with"
q -f "$M" > "$out" 2>&1 && die "it ran twice"
grep -q 'is not a body this was written against' "$out" || die "$(cat "$out")"
q -f "$U"; defs > "$RULES_DB_DIR/without"
q -c "SELECT md5(prosrc) FROM pg_proc WHERE proname = 'edit_purchase_bill'" | grep -qE '^(556345d17ff2d7b999bd3ee2df70a947|697b7e5a08488d6782c842da74165d64)$' || die "the undo does not give back the body from before"
[ "$(diff "$RULES_DB_DIR/with" "$RULES_DB_DIR/without" | sed -nE 's/ [0-9a-f]{32} / /; s/^[<>] //p' | sort -u | wc -l | tr -d ' ')" = 1 ] || die "more than one body differs: $(diff "$RULES_DB_DIR/with" "$RULES_DB_DIR/without")"
echo "ok 1  one body differs, nothing else about any function or trigger"
q -f "$T" > "$out" 2>&1 || true
echo "-- before 20270304"; sed -n 's/^.*NOTICE:  //p' "$out"; grep -o 'RESULT.*' "$out" || die "$(grep -m2 ERROR "$out")"
grep -q 'RESULT 11 of 28 wrong' "$out" || die "before the migration 11 checks should be wrong"
q -f "$M"; defs | cmp -s - "$RULES_DB_DIR/with" || die "applied after the undo it is not the same"
q -f "$T" > "$out" 2>&1 || true
echo "-- after 20270304"; sed -n 's/^.*NOTICE:  //p' "$out"; grep -o 'RESULT.*' "$out" || die "$(grep -m2 ERROR "$out")"
grep -q 'RESULT 0 of 28 wrong' "$out" || die "after the migration nothing should be wrong"
q -f "$U"; defs | cmp -s - "$RULES_DB_DIR/without" || die "the second undo differs"
echo "ok 2  undone exactly"
echo "ALL OK"
