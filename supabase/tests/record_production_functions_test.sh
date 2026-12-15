#!/usr/bin/env bash
# ==============================================================
# 20270199-20270203 (record production's functions): a no-op on the
# recorded bodies, a refusal on any other
# ==============================================================
# Run on DEV only, from a folder linked to DEV (supabase/.temp/project-ref =
# the DEV ref). Every run is wrapped in BEGIN ... ROLLBACK, so nothing stays.
# For each of the five migrations:
#   1  re-applying it over the recorded bodies succeeds (its own after-checks:
#      body md5, volatility, SECURITY DEFINER, settings, owner, language,
#      grants, one signature) and prints DONE
#   2  with one live body drifted (a comment line added), it refuses before
#      writing: "differs from the body recorded ..."
# And once:
#   3  with record_platform_error dropped, 20270201 creates it again with
#      production's settings and grants (the "absent" path of 20270197)
# And for 20270203's stray trigger-form recompute_client_outstanding():
#   4  present and unused (as on DEV before 20270203): dropped, the recorded
#      (uuid,text) function kept, audit_function_overloads() = 0
#   5  present and fired by a trigger: refused, nothing changed
#   6  DEV as it stands: the stray is gone and audit_function_overloads() = 0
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
  "20270203_record_recompute_client_outstanding|public.recompute_client_outstanding(uuid,text)"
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

STRAY_FN="CREATE FUNCTION public.recompute_client_outstanding() RETURNS trigger LANGUAGE plpgsql AS \$f\$
DECLARE
  v_client_id TEXT;
  v_balance NUMERIC;
BEGIN
  v_client_id := COALESCE(NEW.client_id, OLD.client_id);
  IF v_client_id IS NULL THEN RETURN NEW; END IF;

  SELECT COALESCE(SUM(GREATEST(0, grand_total - COALESCE(paid_amount, 0))), 0)
  INTO v_balance
  FROM invoices
  WHERE client_id = v_client_id;

  UPDATE clients SET outstanding_balance = v_balance WHERE id = v_client_id;
  RETURN NEW;
END;
\$f\$;"
MIG203="$ROOT/supabase/migrations/20270203_record_recompute_client_outstanding.sql"

{ echo "BEGIN;"
  echo "DROP FUNCTION IF EXISTS public.recompute_client_outstanding();"
  echo "$STRAY_FN"
  cat "$MIG203"
  echo "SELECT 'GONE ' || (to_regprocedure('public.recompute_client_outstanding()') IS NULL)::text"
  echo "  || ' KEPT ' || (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.recompute_client_outstanding(uuid,text)'))"
  echo "  || ' OVERLOADS ' || (SELECT count(*) FROM public.audit_function_overloads())::text AS r;"
  echo "ROLLBACK;"; } > "$TMP/4.sql"
out4="$(supabase db query --linked -f "$TMP/4.sql" 2>&1 || true)"
echo "$out4" | grep -q 'GONE true KEPT c39d55a1fc2333e93cebe77c8648348a OVERLOADS 0' && ! echo "$out4" | grep -q 'ERROR' \
  && echo "4 OK: unused stray recompute_client_outstanding() dropped, recorded function kept" || { echo "FAIL 4: $out4"; exit 1; }

{ echo "BEGIN;"
  echo "DROP FUNCTION IF EXISTS public.recompute_client_outstanding();"
  echo "$STRAY_FN"
  echo "CREATE TEMP TABLE zz_stray_t (client_id text);"
  echo "CREATE TRIGGER zz_stray BEFORE INSERT ON zz_stray_t FOR EACH ROW EXECUTE FUNCTION public.recompute_client_outstanding();"
  cat "$MIG203"; echo "ROLLBACK;"; } > "$TMP/5.sql"
out5="$(supabase db query --linked -f "$TMP/5.sql" 2>&1 || true)"
echo "$out5" | grep -q 'is used by trigger' \
  && echo "5 OK: a stray still fired by a trigger is refused" || { echo "FAIL 5: $out5"; exit 1; }

out6="$(supabase db query --linked "SELECT 'STRAY ' || (to_regprocedure('public.recompute_client_outstanding()') IS NOT NULL)::text || ' OVERLOADS ' || (SELECT count(*) FROM public.audit_function_overloads())::text AS r" 2>&1 || true)"
echo "$out6" | grep -q 'STRAY false OVERLOADS 0' \
  && echo "6 OK: DEV has no stray overload, audit_function_overloads() = 0" || { echo "FAIL 6: $out6"; exit 1; }
echo "ALL OK"
