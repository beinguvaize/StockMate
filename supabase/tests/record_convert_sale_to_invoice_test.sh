#!/usr/bin/env bash
# ==============================================================
# 20270197_record_convert_sale_to_invoice: a no-op on the recorded body,
# a refusal on any other
# ==============================================================
# Run on DEV only, from a folder linked to DEV (supabase/.temp/project-ref =
# the DEV ref). Both runs are wrapped in BEGIN ... ROLLBACK, so nothing stays.
#   1  re-applying the migration over the recorded body succeeds and leaves
#      the body md5 2ce9b06d08628a2b8bb068f97f4d61d8, grants and settings
#      as they were (the migration's own after-checks)
#   2  with the live body drifted (one comment line added), the migration
#      refuses before writing: "differs from the body recorded ..."
# Usage: bash supabase/tests/record_convert_sale_to_invoice_test.sh <repo root>
set -euo pipefail
ROOT="${1:-.}"
MIG="$ROOT/supabase/migrations/20270197_record_convert_sale_to_invoice.sql"
TMP="$(mktemp -d)"
ref="$(cat supabase/.temp/project-ref 2>/dev/null || true)"
[ "$ref" = "tiywdsbaymrnqmlkxupj" ] || { echo "FAIL: not linked to DEV (ref '$ref')"; exit 1; }

{ echo "BEGIN;"; cat "$MIG"; echo "SELECT md5(prosrc) AS md5 FROM pg_proc WHERE proname = 'convert_sale_to_invoice';"; echo "ROLLBACK;"; } > "$TMP/1.sql"
out1="$(supabase db query --linked -f "$TMP/1.sql" 2>&1 || true)"
echo "$out1" | grep -q '2ce9b06d08628a2b8bb068f97f4d61d8' && ! echo "$out1" | grep -q 'ERROR' \
  && echo "1 OK: recorded body re-applied as a no-op" || { echo "FAIL 1: $out1"; exit 1; }

{ echo "BEGIN;"
  echo "DO \$x\$ BEGIN EXECUTE replace(pg_get_functiondef('public.convert_sale_to_invoice(text,uuid,text,text,text,text,text,text,integer,text,text)'::regprocedure), 'END; \$function\$', E'-- drift\nEND; \$function\$'); END \$x\$;"
  cat "$MIG"; echo "ROLLBACK;"; } > "$TMP/2.sql"
out2="$(supabase db query --linked -f "$TMP/2.sql" 2>&1 || true)"
echo "$out2" | grep -q 'differs from the body recorded' \
  && echo "2 OK: drifted body refused" || { echo "FAIL 2: $out2"; exit 1; }
echo "ALL OK"
