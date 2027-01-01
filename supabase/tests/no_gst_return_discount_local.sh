#!/bin/sh
# 20270294 on a throwaway local Postgres 17 with every migration of the repo (scripts/rules-db/replay.sh).
# Never on Supabase. usage: sh no_gst_return_discount_local.sh [port]
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); PORT=${1:-54371}
RULES_DB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/nogst.XXXXXX"); export RULES_DB_DIR
trap 'sh "$HERE/../../scripts/rules-db/replay.sh" stop; rm -rf "$RULES_DB_DIR"' EXIT INT TERM
sh "$HERE/../../scripts/rules-db/replay.sh" "$PORT" > /dev/null
q() { /Applications/Postgres.app/Contents/Versions/17/bin/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d rules "$@"; }
die() { echo "FAILED: $*"; exit 1; }
# every function's body, owner, grants, settings, volatility and signature
defs() { q -c "SELECT oid::regprocedure || ' ' || md5(prosrc) || ' ' || proowner::regrole || ' ' || COALESCE(proacl::text, '') || ' ' || COALESCE(proconfig::text, '') || ' ' || provolatile::text || prosecdef::text FROM pg_proc WHERE pronamespace = 'public'::regnamespace ORDER BY 1"; }
M="$HERE/../migrations/20270294_no_gst_return_discount.sql"; U="$HERE/no_gst_return_discount_undo.sql"; T="$HERE/no_gst_return_discount_test.sql"
out="$RULES_DB_DIR/out"

# the test shop places its own warehouse: without the one sign-up makes since 20270309
q -c "ALTER TABLE public.tenants DISABLE TRIGGER trg_make_main_warehouse"
defs > "$RULES_DB_DIR/with"
q -f "$M" > "$out" 2>&1 && die "it ran twice"
grep -q 'is not the body this was written against' "$out" || die "$(cat "$out")"
q -f "$U"; defs > "$RULES_DB_DIR/without"
[ "$(q -c "SELECT md5(prosrc) FROM pg_proc WHERE proname = 'sales_return_refund_total'")" = af85ecfcc45c196fe2bfd77eb76af8c1 ] || die "the undo does not give back the body of 20270171"
[ "$(diff "$RULES_DB_DIR/with" "$RULES_DB_DIR/without" | sed -E 's/ [0-9a-f]{32} / /; s/^[<>] //' | grep '^sales\|(' | sort -u | wc -l | tr -d ' ')" = 1 ] || die "more than one body differs: $(diff "$RULES_DB_DIR/with" "$RULES_DB_DIR/without")"
q -v with=0 -f "$T" > "$out" 2>&1 || true
grep -q 'FAIL 1 whole return: got 1000' "$out" || die "without the migration the first part should fail: $(grep -m2 ERROR "$out")"
echo "ok 1  without it: $(grep -m1 -o 'FAIL.*' "$out"); one body differs, nothing else about any function"
q -f "$M"; defs | cmp -s - "$RULES_DB_DIR/with" || die "applied after the undo it is not the same"
q -v with=1 -f "$T" > "$out" 2>&1 || true
grep -q 'ALL OK 7 parts' "$out" || die "$(grep -m2 'ERROR' "$out")"
echo "ok 2  $(grep -m1 -o 'ALL OK.*' "$out")"
q -f "$U"; defs | cmp -s - "$RULES_DB_DIR/without" || die "the second undo differs"
echo "ok 3  undone exactly"
echo "ALL OK"
