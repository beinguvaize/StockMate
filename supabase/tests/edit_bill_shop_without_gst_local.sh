#!/bin/sh
# edit_bill_shop_without_gst_test.sql on a throwaway local Postgres 17 with every migration of the
# repo (scripts/rules-db/replay.sh). Never on Supabase. usage: sh edit_bill_shop_without_gst_local.sh [port]
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); PORT=${1:-54371}
RULES_DB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/ebgst.XXXXXX"); export RULES_DB_DIR
trap 'sh "$HERE/../../scripts/rules-db/replay.sh" stop; rm -rf "$RULES_DB_DIR"' EXIT INT TERM
out="$RULES_DB_DIR/out"
die() { echo "FAILED: $*"; exit 1; }
sh "$HERE/../../scripts/rules-db/replay.sh" "$PORT" > "$out" 2>&1 || die "$(cat "$out")"
q() { /Applications/Postgres.app/Contents/Versions/17/bin/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d rules "$@"; }
# Three functions the replayed copy lacks (made on production before the repo kept them)
PSQL="/Applications/Postgres.app/Contents/Versions/17/bin/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p $PORT -U postgres -d rules"; BODIES="$HERE/prod_bodies_20261206"
eval "$(sed -n '/^install()/,/^}/p' "$HERE/purchase_gst_local.sh")"
grep -E '^install (recost_purchase_batches|purchase_line_tax_verdict) ' "$HERE/purchase_gst_local.sh" > "$RULES_DB_DIR/install.sh"
. "$RULES_DB_DIR/install.sh"
awk '/CREATE OR REPLACE FUNCTION/,/^\$[a-z]*\$;|^\$\$;/' "$HERE/../migrations/20260722_resync_purchase_batch.sql" | q
q -f "$HERE/edit_bill_shop_without_gst_test.sql" > "$out" 2>&1 || true
sed -n 's/^.*NOTICE:  //p' "$out"; grep -o 'RESULT.*' "$out" || die "$(grep -m2 ERROR "$out")"
grep -q 'RESULT 0 of 53 wrong' "$out" || die "nothing should be wrong"
echo "ALL OK"
