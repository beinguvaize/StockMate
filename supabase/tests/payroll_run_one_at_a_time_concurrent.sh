#!/usr/bin/env bash
# ==============================================================
# Two sessions at once: the second pay run waits for the first (20270224)
# ==============================================================
# DEV ONLY. Run from a folder linked to the DEV project:
#   bash supabase/tests/payroll_run_one_at_a_time_concurrent.sh
#
# Unlike the DO-block tests this one has to COMMIT: a second session can only
# see a shop, and a first run, that is committed. It makes a throwaway shop
# ("payroll lock test <tag>", plan PRO) with an owner, then:
#
#   session A: pays Akbar for November (run CA-<tag>), holds its transaction
#              open 8 s, commits
#   session B: starts 2 s later with ANOTHER run id (CB-<tag>), paying Akbar
#              for 10-20 Nov, alreadyPaid 0, as a screen costed before A saved.
#              It must WAIT for A (>= 4 s), then be refused PT409 with the
#              exact sentence; the same call with acknowledged_repeat = true
#              then goes through. B rolls back (RAISE at the end).
#   cleanup:   A's run is deleted with delete_payroll_run (its expenses go
#              with it). The empty test shop and its owner stay (tenants
#              are hard-deleted and other rows point at them; a shop must
#              keep one owner): one named row each per run, no money.
#
# Prints PASS or FAIL lines. Exit code 1 on FAIL.
set -euo pipefail

ref=$(cat supabase/.temp/project-ref 2>/dev/null || true)
if [ "$ref" != "tiywdsbaymrnqmlkxupj" ]; then
  echo "FAIL: this folder is not linked to the DEV project (got '$ref')"; exit 1
fi

tag=$(uuidgen | tr -d '-' | tr 'A-Z' 'a-z' | cut -c1-8)
t=$(uuidgen | tr 'A-Z' 'a-z')
u=$(uuidgen | tr 'A-Z' 'a-z')
dir=$(mktemp -d)
claims="PERFORM set_config('request.jwt.claims', json_build_object('sub', '$u', 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', '$u', true);"
line() { echo "jsonb_build_array(jsonb_build_object('employeeId','emp-a-$tag','employeeName','Akbar','basePay',$1,'netPay',$1,'alreadyPaid',0))"; }

cat > "$dir/fixture.sql" <<SQL
INSERT INTO public.tenants (id, name, slug, plan, status) VALUES ('$t', 'payroll lock test $tag', 'payroll-lock-test-$tag', 'PRO', 'ACTIVE');
INSERT INTO public.users (id, name, tenant_id, roles) VALUES ('$u', 'pl owner', '$t', ARRAY['OWNER']);
SQL

cat > "$dir/a.sql" <<SQL
BEGIN;
DO \$a\$ BEGIN
  $claims
  PERFORM public.process_payroll_run('$t'::uuid, 'CA-$tag', '2026-11', 'CASH', $(line 9000), NULL, '{}'::jsonb);
  PERFORM pg_sleep(8);
END \$a\$;
COMMIT;
SQL

cat > "$dir/b.sql" <<SQL
DO \$b\$
DECLARE t0 timestamptz := clock_timestamp(); waited numeric; m text; c text; second text := 'OK';
BEGIN
  $claims
  BEGIN
    PERFORM public.process_payroll_run('$t'::uuid, 'CB-$tag', '2026-11-10/2026-11-20', 'CASH', $(line 3000), NULL, '{}'::jsonb);
    c := 'OK'; m := 'saved';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS m = MESSAGE_TEXT, c = RETURNED_SQLSTATE;
  END;
  waited := round(extract(epoch FROM clock_timestamp() - t0)::numeric, 1);
  BEGIN
    PERFORM public.process_payroll_run('$t'::uuid, 'CB-$tag', '2026-11-10/2026-11-20', 'CASH', $(line 3000), NULL, '{"acknowledged_repeat": true}'::jsonb);
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS second = MESSAGE_TEXT;
  END;
  RAISE EXCEPTION 'RESULT waited=% code=% msg=% acknowledged=%', waited, c, m, second;
END \$b\$;
SQL

cat > "$dir/cleanup.sql" <<SQL
DO \$c\$ BEGIN
  $claims
  PERFORM public.delete_payroll_run('$t'::uuid, 'CA-$tag');
END \$c\$;
SQL

q() { timeout 300 supabase db query --linked -f "$1" 2>&1; }

q "$dir/fixture.sql" >/dev/null
q "$dir/a.sql" > "$dir/a.out" &
apid=$!
sleep 2
q "$dir/b.sql" > "$dir/b.out" || true
wait $apid || { echo "FAIL: session A did not commit"; cat "$dir/a.out"; exit 1; }
cleanup=$(q "$dir/cleanup.sql" | grep -o 'ERROR[^"]*' || true)

res=$(grep -o 'RESULT[^"\\]*' "$dir/b.out" | head -1)
echo "$res"
fail=0
waited=$(echo "$res" | sed -n 's/.*waited=\([0-9.]*\).*/\1/p')
if awk "BEGIN{exit !($waited >= 4)}"; then echo "PASS: B waited ${waited}s for A to commit"; else echo "FAIL: B did not wait (${waited}s)"; fail=1; fi
if echo "$res" | grep -q "code=PT409 msg=Akbar already has pay saved for some of these dates, in a run saved after these figures were worked out. Nothing was paid."; then
  echo "PASS: B refused with PT409 and the exact sentence"; else echo "FAIL: B was not refused as expected"; fail=1; fi
if echo "$res" | grep -q "acknowledged=OK"; then echo "PASS: with acknowledged_repeat B goes through"; else echo "FAIL: acknowledged call failed"; fail=1; fi
if [ -n "$cleanup" ]; then echo "WARN: cleanup: $cleanup"; fi
rm -rf "$dir"
exit $fail
