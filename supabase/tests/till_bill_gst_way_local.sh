#!/bin/sh
# 20270296 on a throwaway local Postgres 17 with every migration of the repo (scripts/rules-db/replay.sh).
# Never on Supabase. usage: sh till_bill_gst_way_local.sh [port]
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); PORT=${1:-54371}
RULES_DB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/tillway.XXXXXX"); export RULES_DB_DIR
trap 'sh "$HERE/../../scripts/rules-db/replay.sh" stop; rm -rf "$RULES_DB_DIR"' EXIT INT TERM
sh "$HERE/../../scripts/rules-db/replay.sh" "$PORT" > /dev/null
q() { /Applications/Postgres.app/Contents/Versions/17/bin/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d rules "$@"; }
die() { echo "FAILED: $*"; exit 1; }
# every function's body, owner, grants, settings, volatility and signature; the columns, rules and triggers of sales
defs() { q -c "SELECT oid::regprocedure || ' ' || md5(prosrc) || ' ' || proowner::regrole || ' ' || COALESCE(proacl::text, '') || ' ' || COALESCE(proconfig::text, '') || ' ' || provolatile::text || prosecdef::text FROM pg_proc WHERE pronamespace = 'public'::regnamespace ORDER BY 1"
  q -c "SELECT attname || ' ' || format_type(atttypid, atttypmod) || attnotnull::text FROM pg_attribute WHERE attrelid = 'public.sales'::regclass AND attnum > 0 AND NOT attisdropped ORDER BY 1"
  q -c "SELECT conname FROM pg_constraint WHERE conrelid = 'public.sales'::regclass UNION ALL SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'public.till_bill_exceptions'::regclass UNION ALL SELECT tgname FROM pg_trigger WHERE tgrelid = 'public.sales'::regclass AND NOT tgisinternal ORDER BY 1"; }
M="$HERE/../migrations/20270296_till_bill_gst_way.sql"; U="$HERE/till_bill_gst_way_undo.sql"; T="$HERE/till_bill_gst_way_test.sql"
out="$RULES_DB_DIR/out"

defs > "$RULES_DB_DIR/with"
q -f "$M" > "$out" 2>&1 && die "it ran twice"
grep -q 'is not the body this was written against' "$out" || die "$(cat "$out")"
q -f "$U"; defs > "$RULES_DB_DIR/without"
q -f "$T" > "$out" 2>&1 || true
grep -q 'FAIL 2 ' "$out" || die "without the migration the test should fail in part 2: $(grep -m2 ERROR "$out")"
echo "ok 1  without it: $(grep -m1 -o 'FAIL.*' "$out" | cut -c1-200)"
q -f "$M"; defs | cmp -s - "$RULES_DB_DIR/with" || die "applied after the undo it is not the same"
q -f "$T" > "$out" 2>&1 || true
grep -q 'ALL OK 4 parts' "$out" || die "$(grep -m2 'ERROR' "$out")"
echo "ok 2  $(grep -m1 -o 'ALL OK.*' "$out")"
q -f "$U"; defs | cmp -s - "$RULES_DB_DIR/without" || die "the second undo differs"
echo "ok 3  undone exactly"

# once a bill was flagged: undone all the same, its row and the word stay; then 20270295's undo may run
U5="$HERE/bill_keeps_gst_way_undo.sql"
q -f "$M"
q -f "$U5" > "$out" 2>&1 && die "20270295 undone under this one"
grep -q 'still used by till_process_sale' "$out" || die "$(cat "$out")"
defs | cmp -s - "$RULES_DB_DIR/with" || die "the refused undo changed something"
q -c "SET session_replication_role = replica; INSERT INTO public.till_bill_exceptions (tenant_id, op, ref_id, kind, status) VALUES (gen_random_uuid(), 'SALE', 'zz', 'GST_SETTING_CHANGED', 'RESOLVED')"
q -f "$U" > "$out" 2>&1 || die "$(cat "$out")"
defs | sed "s/, 'GST_SETTING_CHANGED'::text//" | cmp -s - "$RULES_DB_DIR/without" || die "with a flagged bill more than the word stays"
[ "$(q -c "SELECT count(*) FROM public.till_bill_exceptions WHERE ref_id = 'zz'")" = 1 ] || die "the flagged row is gone"
q -f "$M"; q -f "$T" > "$out" 2>&1 || true
grep -q 'ALL OK 4 parts' "$out" || die "applied again: $(grep -m2 'ERROR' "$out")"
q -c "DELETE FROM public.till_bill_exceptions WHERE ref_id = 'zz'"
q -f "$U"; defs | cmp -s - "$RULES_DB_DIR/without" || die "undone after that, the word is still there"
q -f "$U5" || die "20270295 cannot be undone"
echo "ok 4  with a flagged bill: undone, the row and its word stay, applied again; 20270295's undo waits for this one"
echo "ALL OK"
