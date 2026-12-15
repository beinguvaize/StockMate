#!/usr/bin/env bash
# ==============================================================
# 20270199-20270202 (record production's functions): a no-op on the
# recorded bodies, a refusal on any other
# ==============================================================
# Run on DEV only, from a folder linked to DEV (supabase/.temp/project-ref =
# the DEV ref). Every run is wrapped in BEGIN ... ROLLBACK, so nothing stays.
# For each of the four migrations:
#   1  re-applying it over the recorded bodies succeeds (its own after-checks:
#      body md5, volatility, SECURITY DEFINER, settings, owner, language,
#      grants, one signature) and prints DONE
#   2  with one live body drifted (a comment line added), it refuses before
#      writing: "differs from the body recorded ..."
# And once:
#   3  with record_platform_error dropped, 20270201 creates it again with
#      production's settings and grants (the "absent" path of 20270197)
# Usage: bash supabase/tests/record_production_functions_test.sh <repo root>
set -euo pipefail
ROOT="${1:-.}"
TMP="$(mktemp -d)"
ref="$(cat supabase/.temp/project-ref 2>/dev/null || true)"
[ "$ref" = "tiywdsbaymrnqmlkxupj" ] || { echo "FAIL: not linked to DEV (ref '$ref')"; exit 1; }

# migration | a function in it to drift (signature)
CASES=(
  "20270199_record_payroll_staff_advance_functions|public.give_staff_advance(uuid,text,text,numeric,text,date,numeric,text)"
  "20270200_record_e_invoice_irn_functions|public.claim_next_irn_jobs(integer,integer)"
  "20270201_record_access_and_audit_functions|public.log_audit_event(text,text,text,text,jsonb)"
  "20270202_record_numbering_and_row_trigger_functions|public.next_invoice_number(uuid,text,text)"
)

for c in "${CASES[@]}"; do
  mig="${c%%|*}"; sig="${c#*|}"
  MIG="$ROOT/supabase/migrations/$mig.sql"

  { echo "BEGIN;"; cat "$MIG"; echo "SELECT 'DONE' AS r;"; echo "ROLLBACK;"; } > "$TMP/1.sql"
  out1="$(supabase db query --linked -f "$TMP/1.sql" 2>&1 || true)"
  echo "$out1" | grep -q 'DONE' && ! echo "$out1" | grep -q 'ERROR' \
    && echo "1 OK $mig: recorded bodies re-applied as a no-op" || { echo "FAIL 1 $mig: $out1"; exit 1; }

  { echo "BEGIN;"
    echo "DO \$x\$ BEGIN EXECUTE regexp_replace(pg_get_functiondef('$sig'::regprocedure), '\\\$function\\\$\\s*\$', E'\n-- drift\n\$function\$'); END \$x\$;"
    cat "$MIG"; echo "ROLLBACK;"; } > "$TMP/2.sql"
  out2="$(supabase db query --linked -f "$TMP/2.sql" 2>&1 || true)"
  echo "$out2" | grep -q 'differs from the body recorded' \
    && echo "2 OK $mig: drifted body refused" || { echo "FAIL 2 $mig: $out2"; exit 1; }
done

{ echo "BEGIN;"
  echo "DROP FUNCTION public.record_platform_error(uuid,uuid,text,text,text,text,text,text,text,text);"
  cat "$ROOT/supabase/migrations/20270201_record_access_and_audit_functions.sql"
  echo "SELECT 'CREATED ' || md5(prosrc) AS r FROM pg_proc WHERE proname = 'record_platform_error';"
  echo "ROLLBACK;"; } > "$TMP/3.sql"
out3="$(supabase db query --linked -f "$TMP/3.sql" 2>&1 || true)"
echo "$out3" | grep -q 'CREATED 808170fb97101d96121ba43f89a8b079' && ! echo "$out3" | grep -q 'ERROR' \
  && echo "3 OK: an absent function is created as production has it" || { echo "FAIL 3: $out3"; exit 1; }
echo "ALL OK"
