#!/bin/sh
# 20270291 on a throwaway local Postgres 17 with every migration of the repo (scripts/rules-db/replay.sh).
# Never on Supabase. usage: sh till_return_refund_method_local.sh [port]
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); PORT=${1:-54371}
RULES_DB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/tillret.XXXXXX"); export RULES_DB_DIR
trap 'sh "$HERE/../../scripts/rules-db/replay.sh" stop; rm -rf "$RULES_DB_DIR"' EXIT INT TERM
sh "$HERE/../../scripts/rules-db/replay.sh" "$PORT" > /dev/null
q() { /Applications/Postgres.app/Contents/Versions/17/bin/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d rules "$@"; }
die() { echo "FAILED: $*"; exit 1; }
defs() { q -c "SELECT string_agg(md5(prosrc) || proname || COALESCE(proacl::text, '') || COALESCE(proconfig::text, ''), ' ' ORDER BY oid::regprocedure::text) FROM pg_proc
  WHERE pronamespace = 'public'::regnamespace" -c "SELECT string_agg(conname || pg_get_constraintdef(oid), ' ' ORDER BY conname) FROM pg_constraint WHERE conrelid = 'till_bill_exceptions'::regclass"; }
M="$HERE/../migrations/20270291_till_return_refund_method.sql"; U="$HERE/till_return_refund_method_undo.sql"; T="$HERE/till_return_refund_method_test.sql"
out="$RULES_DB_DIR/out"

defs > "$RULES_DB_DIR/with"
q -1 -f "$M" > "$out" 2>&1 && die "it ran twice"
grep -q 'this migration has run' "$out" || die "$(cat "$out")"
q -1 -f "$U"; defs > "$RULES_DB_DIR/without"
case "$(q -c "SELECT md5(prosrc) FROM pg_proc WHERE proname IN ('till_process_return', '_till_shift_expected') ORDER BY proname" | tr '\n' ' ')" in
  "f15e24e2574ad7070a41b5e5ad0f86a0 e0fe3d4e4e89b6171981b7536204f63d ") parts=10 ;;
  "f15e24e2574ad7070a41b5e5ad0f86a0 a8f56c55cee45bcf06a6790f5a1a7f94 ") parts=11 ;;  # 20270253 is in the repo too
  *) die "the undo does not give back the bodies of 20270184 and 20270185 (or 20270253)" ;;
esac
q -f "$T" > "$out" 2>&1 || true
grep -q 'FAIL 2 accounts' "$out" || die "without the migration the test should fail in part 2: $(grep -m2 ERROR "$out")"
echo "ok 1  without it: $(grep -m1 -o 'FAIL.*' "$out")"
q -1 -f "$M"; defs | cmp -s - "$RULES_DB_DIR/with" || die "applied after the undo it is not the same"
q -f "$T" > "$out" 2>&1 || true
grep -q "ALL OK $parts parts" "$out" || die "$(grep -m2 'ERROR' "$out")"
echo "ok 2  $(grep -m1 -o 'ALL OK.*' "$out")"
# the undo checks what it changes
q -c "CREATE TABLE keep AS SELECT pg_get_functiondef('till_process_return(jsonb)'::regprocedure) AS d" -c "DO \$\$ BEGIN EXECUTE replace((SELECT d FROM keep), 'v_taken   boolean;', 'v_taken   boolean;  -- newer'); END \$\$"
q -1 -f "$U" > "$out" 2>&1 && die "the undo wrote over a newer body"
grep -q 'is not the body 20270291 left' "$out" || die "$(cat "$out")"
q -c "DO \$\$ BEGIN EXECUTE (SELECT d FROM keep); END \$\$" -c "DROP TABLE keep"
q -1 -f "$U"; defs | cmp -s - "$RULES_DB_DIR/without" || die "the second undo differs"
echo "ok 3  undone exactly, and not over a newer body"

# two tills return the same goods at the same moment: one books, the other is told why
q -1 -f "$M"
# the test's shop with its bills, kept: part 0 only
sed -n '1,/0 before any return/p' "$T" > "$RULES_DB_DIR/race.sql"
cat >> "$RULES_DB_DIR/race.sql" <<'SQL'
  CREATE TABLE race AS SELECT k AS k, u AS u;
END $t$;
SQL
q -f "$RULES_DB_DIR/race.sql"
one() { q -c "BEGIN" -c "SELECT set_config('request.jwt.claims', jsonb_build_object('sub', u, 'role', 'authenticated')::text, true) || set_config('request.jwt.claim.sub', u::text, true) FROM race" \
  -c "SELECT 'ANSWER ' || COALESCE(r ->> 'code', 'booked') FROM (SELECT till_process_return(jsonb_build_object('return_id', k || 'RACE-$1', 'sale_id', k || 'PLAIN', 'lines', jsonb_build_array(jsonb_build_object('product_id', k || 'P1', 'qty', 10)))) AS r FROM race) x" -c "SELECT pg_sleep($2)" -c "COMMIT" | grep ANSWER; }
one 1 2 > "$RULES_DB_DIR/r1" & sleep 0.7; one 2 0 > "$RULES_DB_DIR/r2"; wait
[ "$(cat "$RULES_DB_DIR/r1" "$RULES_DB_DIR/r2" | tr '\n' ' ')" = "ANSWER booked ANSWER TILL_RETURN_TOO_MANY " ] || die "two at once: $(cat "$RULES_DB_DIR/r1" "$RULES_DB_DIR/r2")"
[ "$(q -c "SELECT count(*) FROM sales_returns r, race WHERE r.sale_id = race.k || 'PLAIN'")" = 1 ] || die "two at once: booked twice"
echo "ok 4  two tills at once: one booked, the other TILL_RETURN_TOO_MANY"
echo "ALL OK"
