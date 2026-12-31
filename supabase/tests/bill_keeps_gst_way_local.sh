#!/bin/sh
# 20270295 on a throwaway local Postgres 17 with every migration of the repo (scripts/rules-db/replay.sh).
# Never on Supabase. usage: sh bill_keeps_gst_way_local.sh [port]
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); PORT=${1:-54371}
RULES_DB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/gstway.XXXXXX"); export RULES_DB_DIR
trap 'sh "$HERE/../../scripts/rules-db/replay.sh" stop; rm -rf "$RULES_DB_DIR"' EXIT INT TERM
sh "$HERE/../../scripts/rules-db/replay.sh" "$PORT" > /dev/null
q() { /Applications/Postgres.app/Contents/Versions/17/bin/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d rules "$@"; }
die() { echo "FAILED: $*"; exit 1; }
# every function's body, owner, grants, settings, volatility and signature; the columns, rules and triggers of sales
defs() { q -c "SELECT oid::regprocedure || ' ' || md5(prosrc) || ' ' || proowner::regrole || ' ' || COALESCE(proacl::text, '') || ' ' || COALESCE(proconfig::text, '') || ' ' || provolatile::text || prosecdef::text FROM pg_proc WHERE pronamespace = 'public'::regnamespace ORDER BY 1"
  q -c "SELECT attname || ' ' || format_type(atttypid, atttypmod) || attnotnull::text FROM pg_attribute WHERE attrelid = 'public.sales'::regclass AND attnum > 0 AND NOT attisdropped ORDER BY 1"
  q -c "SELECT conname FROM pg_constraint WHERE conrelid = 'public.sales'::regclass UNION ALL SELECT tgname FROM pg_trigger WHERE tgrelid = 'public.sales'::regclass AND NOT tgisinternal ORDER BY 1"; }
M="$HERE/../migrations/20270295_bill_keeps_gst_way.sql"; U="$HERE/bill_keeps_gst_way_undo.sql"; T="$HERE/bill_keeps_gst_way_test.sql"
out="$RULES_DB_DIR/out"

defs > "$RULES_DB_DIR/with"
q -f "$M" > "$out" 2>&1 && die "it ran twice"
grep -q 'is not the body 20270294 leaves' "$out" || die "$(cat "$out")"
q -c "CREATE FUNCTION public.zz_later() RETURNS text LANGUAGE plpgsql AS 'BEGIN RETURN (SELECT gst_mode FROM public.sales LIMIT 1); END'"
q -f "$U" > "$out" 2>&1 && die "undone under a function that uses it"
grep -q 'still used by zz_later' "$out" || die "$(cat "$out")"
q -c "DROP FUNCTION public.zz_later()"; defs | cmp -s - "$RULES_DB_DIR/with" || die "the refused undo changed something"
q -f "$U"; defs > "$RULES_DB_DIR/without"
[ "$(q -c "SELECT md5(prosrc) FROM pg_proc WHERE proname = 'sales_return_refund_total'")" = 5ac5a7ff71c1c0bc08745cdc5f1d6132 ] || die "the undo does not give back the body of 20270294"
[ "$(diff "$RULES_DB_DIR/with" "$RULES_DB_DIR/without" | sed -E 's/ [0-9a-f]{32} / /; s/^[<>] //' | grep '^sales\|(' | grep '(' | sort -u | wc -l | tr -d ' ')" = 5 ] || die "not the five functions of it differ: $(diff "$RULES_DB_DIR/with" "$RULES_DB_DIR/without")"
q -f "$T" > "$out" 2>&1 || true
grep -q 'FAIL 1 new sold EXCLUSIVE, now INCLUSIVE' "$out" || die "without the migration the first part should fail: $(grep -m2 ERROR "$out")"
echo "ok 1  without it: $(grep -m1 -o 'FAIL.*' "$out"); two bodies changed, three functions new, nothing else about any function"
q -f "$M"; defs | cmp -s - "$RULES_DB_DIR/with" || die "applied after the undo it is not the same"
q -f "$T" > "$out" 2>&1 || true
grep -q 'ALL OK 9 parts' "$out" || die "$(grep -m2 'ERROR' "$out")"
echo "ok 2  $(grep -m1 -o 'ALL OK.*' "$out")"
q -f "$U"; defs | cmp -s - "$RULES_DB_DIR/without" || die "the second undo differs"
echo "ok 3  undone exactly"
echo "ALL OK"
