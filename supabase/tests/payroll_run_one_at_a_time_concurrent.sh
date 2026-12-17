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
#              for 10-20 Nov with seen_run_ids = [] (a screen costed before A
#              saved). It must WAIT for A (>= 4 s), then be refused PT409
#              with the exact sentence; the same call costed again (CA in
#              its seen list) then goes through. B rolls back (RAISE).
#   cleanup:   always (trap), in one transaction with app.restoring on so the
#              soft-delete triggers stand aside, and with no sign-in so the
#              last-owner guard does not apply: the shop's GL lines and journals,
#              cash-book rows, expenses, runs, GL accounts, accounts, owner and the shop itself are hard-deleted. The
#              script checks nothing named "payroll lock test <tag>" is left.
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
  PERFORM public.process_payroll_run('$t'::uuid, 'CA-$tag', '2026-11', 'CASH', $(line 9000), NULL, '{"seen_run_ids": []}'::jsonb);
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
    PERFORM public.process_payroll_run('$t'::uuid, 'CB-$tag', '2026-11-10/2026-11-20', 'CASH', $(line 3000), NULL, '{"seen_run_ids": []}'::jsonb);
    c := 'OK'; m := 'saved';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS m = MESSAGE_TEXT, c = RETURNED_SQLSTATE;
  END;
  waited := round(extract(epoch FROM clock_timestamp() - t0)::numeric, 1);
  BEGIN
    PERFORM public.process_payroll_run('$t'::uuid, 'CB-$tag', '2026-11-10/2026-11-20', 'CASH', $(line 3000), NULL, '{"seen_run_ids": ["CA-$tag"]}'::jsonb);
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS second = MESSAGE_TEXT;
  END;
  RAISE EXCEPTION 'RESULT waited=% code=% msg=% recosted=%', waited, c, m, second;
END \$b\$;
SQL

cat > "$dir/cleanup.sql" <<SQL
BEGIN;
SET LOCAL lock_timeout = '10s';
SELECT set_config('app.restoring', 'on', true);
DELETE FROM public.gl_lines             WHERE tenant_id = '$t';
DELETE FROM public.gl_journals          WHERE tenant_id = '$t';
DELETE FROM public.account_transactions WHERE tenant_id = '$t';
DELETE FROM public.expenses             WHERE tenant_id = '$t';
DELETE FROM public.payroll              WHERE tenant_id = '$t';
DELETE FROM public.gl_accounts          WHERE tenant_id = '$t';
DELETE FROM public.accounts             WHERE tenant_id = '$t';
DELETE FROM public.users                WHERE tenant_id = '$t';
DELETE FROM public.tenants              WHERE id = '$t';
COMMIT;
SELECT 'LEFT=' || count(*) FROM public.tenants WHERE id = '$t';
SQL

q() { timeout 300 supabase db query --linked -f "$1" 2>&1; }
cleanup_done=0
cleanup() {
  [ "$cleanup_done" = 1 ] && return
  cleanup_done=1
  out=$(q "$dir/cleanup.sql" || true)
  if echo "$out" | grep -q 'LEFT=0'; then echo "PASS: test shop removed"; else echo "FAIL: test shop not removed: $(echo "$out" | grep -o 'ERROR[^"]*' | head -1)"; fail=1; fi
  rm -rf "$dir"
}
fail=0
trap cleanup EXIT

q "$dir/fixture.sql" >/dev/null
q "$dir/a.sql" > "$dir/a.out" &
apid=$!
sleep 2
q "$dir/b.sql" > "$dir/b.out" || true
wait $apid || { echo "FAIL: session A did not commit"; cat "$dir/a.out"; exit 1; }

res=$(grep -o 'RESULT[^"\\]*' "$dir/b.out" | head -1)
echo "$res"
waited=$(echo "$res" | sed -n 's/.*waited=\([0-9.]*\).*/\1/p')
if awk "BEGIN{exit !($waited >= 4)}"; then echo "PASS: B waited ${waited}s for A to commit"; else echo "FAIL: B did not wait (${waited}s)"; fail=1; fi
if echo "$res" | grep -q "code=PT409 msg=Akbar already has pay saved for some of these dates, in a run saved after these figures were worked out. Nothing was paid."; then
  echo "PASS: B refused with PT409 and the exact sentence"; else echo "FAIL: B was not refused as expected"; fail=1; fi
if echo "$res" | grep -q "recosted=OK"; then echo "PASS: costed again (A seen), B goes through"; else echo "FAIL: the re-costed call failed"; fail=1; fi
cleanup
exit $fail
