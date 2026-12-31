#!/bin/sh
# 20270305 on a throwaway local Postgres 17 with every migration of the repo (scripts/rules-db/replay.sh).
# Never on Supabase. usage: sh catalog_lookup_local.sh [port]
#   1. catalog_lookup_test.sql   2. two connections, one new barcode: one claim, at once and
#   while the first still holds the lock   3. the undo gives back what was there, and it applies again
set -eu
unset PGHOSTADDR PGSERVICE PGSERVICEFILE PGOPTIONS
HERE=$(cd "$(dirname "$0")" && pwd); PORT=${1:-54372}
RULES_DB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/catalog.XXXXXX"); export RULES_DB_DIR
trap 'sh "$HERE/../../scripts/rules-db/replay.sh" stop; rm -rf "$RULES_DB_DIR"' EXIT INT TERM
sh "$HERE/../../scripts/rules-db/replay.sh" "$PORT" > /dev/null
q() { /Applications/Postgres.app/Contents/Versions/17/bin/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d rules "$@"; }
die() { echo "FAILED: $*"; exit 1; }
M="$HERE/../migrations/20270305_catalog_lookup.sql"; U="$HERE/catalog_lookup_undo.sql"; out="$RULES_DB_DIR/out"

q -f "$HERE/catalog_lookup_test.sql" > "$out" 2>&1 || true
grep -q 'ALL OK 9 parts' "$out" || die "$(grep -m2 'ERROR' "$out")"
echo "ok 1  $(grep -m1 -o 'ALL OK.*' "$out")"

A=00000000-0000-4000-8000-0000000000a1; B=00000000-0000-4000-8000-0000000000b1
q -c "INSERT INTO public.tenants (id, name) VALUES ('$A', 'A'), ('$B', 'B')"
q -c "BEGIN; SELECT public.catalog_lookup_begin('8900000000012', '$A')->>'status'; SELECT pg_sleep(2); COMMIT" > "$RULES_DB_DIR/a" & one=$!
sleep 1
q -c "SELECT public.catalog_lookup_begin('8900000000012', '$B')->>'status'" > "$RULES_DB_DIR/b"; wait $one
[ "$(head -1 "$RULES_DB_DIR/a") $(cat "$RULES_DB_DIR/b")" = "fetch busy" ] || die "held claim: $(cat "$RULES_DB_DIR/a" "$RULES_DB_DIR/b")"
pids=''; for i in 1 2 3 4 5 6 7 8; do q -c "SELECT public.catalog_lookup_begin('8900000000029', '$A')->>'status'" > "$RULES_DB_DIR/c$i" & pids="$pids $!"; done
for p in $pids; do wait "$p"; done
[ "$(cat "$RULES_DB_DIR"/c[1-8] | sort | uniq -c | tr -s ' ' | tr '\n' ',')" = " 7 busy, 1 fetch," ] || die "eight at once: $(cat "$RULES_DB_DIR"/c[1-8] | sort | uniq -c)"
echo "ok 2  the second waits for the first and is told busy; eight at once: one claim"

defs() { q -c "SELECT oid::regprocedure || ' ' || md5(prosrc) || COALESCE(proacl::text, '') FROM pg_proc WHERE pronamespace = 'public'::regnamespace ORDER BY 1" \
            -c "SELECT relname, relacl FROM pg_class WHERE relnamespace = 'public'::regnamespace ORDER BY 1"; }
defs > "$RULES_DB_DIR/with"; q -f "$U"; defs > "$RULES_DB_DIR/without"
grep -q catalog_ "$RULES_DB_DIR/without" && die "the undo left something"
q -c "SELECT public.shop_backup_excluded()" | grep -q 'catalog' && die "the undo left the backup list"
q -c "BEGIN" -f "$M" -c "COMMIT"; defs | cmp -s - "$RULES_DB_DIR/with" || die "applied after the undo it is not the same"
echo "ok 3  undone, and applied again the same"
echo "ALL OK"
