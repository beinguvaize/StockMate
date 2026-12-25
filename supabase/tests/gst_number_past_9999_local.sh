#!/bin/sh
# 20270287 on a throwaway local Postgres 17, never on Supabase. The database is that of
# new_customer_with_invoice_local.sh, cut out of it: everything up to 20270282, then 20270284.
#
#   1. before: 9999 is made, 10000 is refused, and so is every later try, the counter stays;
#      issue_invoice_number gives 1000 twice
#   2. the migration: wants 20270284, one place, runs twice, before or after 20270210's line, with and
#      without 20270248 (and 20270249, see below), another body of either function refused, grants kept
#   3. after: 9999, 10000, 10001, 100000; a low number has four digits as before; the two functions
#      count on from each other
#   4. 300 bills by two callers from 9850 on: every number once, none missing, no error
#   5. undone exactly; 20270284 cannot be undone under it
#
#   supabase/tests/gst_number_past_9999_local.sh     (about 20 seconds)
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54363),
#      FILE_249 = 20270249_gst_invoice_replaces_automatic.sql of its own branch: runs with it in as well.
eval "$(awk '/^# ---- 3. at once/ { exit } { print }' "$(dirname "$0")/new_customer_with_invoice_local.sh")"
N="$MIG/20270287_gst_number_past_9999.sql";  NU="$HERE/gst_number_past_9999_undo.sql"
FN="convert_sale_to_invoice"
{ def issue_invoice_number 20260722_guard_client_facing_definer_rpcs.sql;  same_shop issue_invoice_number
  echo "REVOKE ALL ON FUNCTION issue_invoice_number(uuid, text) FROM PUBLIC;"; } > "$DIR/issue.sql"
$PSQL -f "$DIR/issue.sql" 2> "$DIR/err" || die "0. $(cat "$DIR/err")"
body() { $PSQL -c "SELECT string_agg(md5(prosrc) || proowner || proacl::text || prosecdef || proconfig::text, ' ' ORDER BY proname) FROM pg_proc WHERE proname IN ('$FN', 'issue_invoice_number')"; }
run() { $PSQL -1 -f "$1" 2> "$DIR/err" || die "$2 $(cat "$DIR/err")"; }
refused() { $PSQL -1 -f "$1" > "$DIR/err" 2>&1 && die "$3"; grep -q "$2" "$DIR/err" || die "$3 $(cat "$DIR/err")"; }
sw() { $PSQL -c "DO \$x\$ BEGIN EXECUTE replace(pg_get_functiondef('$FN'::regproc), \$a\$$1\$a\$, \$b\$$2\$b\$); END \$x\$"; }
q() { $PSQL -v VERBOSITY=verbose -c "$1" 2>&1 || true; }
issue() { q "SELECT issue_invoice_number(t(), 'INV')"; }
make() { q "SELECT $FN('$1', u(), NULL, 'Name', '32ABCDE1234F1Z5') ->> 'invoice_number'"; }
at() { $PSQL -c "INSERT INTO invoice_counters (tenant_id, series, fy, last_number) VALUES (t(), 'INV', current_indian_fy(), $1) ON CONFLICT (tenant_id, series, fy) DO UPDATE SET last_number = EXCLUDED.last_number"; }
is() { case "$2" in $3) ;; *) die "$1: $2, wanted $3";; esac; }
fresh() { $PSQL -c "CALL clients_on(false)" -c "TRUNCATE answers, clients, invoices, invoice_counters, failed, till_bill_exceptions" -c "CALL set_pair('void', 'void')" > /dev/null; }

refused "$N" 'apply 20270284 first' "2. it ran without 20270284"
run "$V" "0."

# ---- 1. before
fresh;  at 999;  is "1. 1000" "$(make X2)" 'INV/*/1000'
at 9998;  is "1. 9999" "$(make X4)" 'INV/*/9999'
for i in 1 2; do is "1. 10000" "$(make X6)" '*23505*invoices_pkey*'; done
is "1. counter" "$($PSQL -c "SELECT last_number FROM invoice_counters")" 9999
for i in 1 2; do is "1. issued" "$(issue)" 'INV/*/1000'; done
echo "ok 1  before: 10000 is written as 1000, refused, and refused again; issue_invoice_number gives 1000 twice"

# ---- 2. the migration, on each body it can meet
try() { B0=$(body);  run "$N" "2. $1";  B1=$(body);  [ "$B0" != "$B1" ] || die "2. $1: nothing changed"
  run "$N" "2. $1";  grep -q 'already has it' "$DIR/err" || die "2. $1";  [ "$(body)" = "$B1" ] || die "2. $1: the second run changed something"
  sw 'BEGIN
' "BEGIN
  IF COALESCE(current_setting('app.plan_lock_open', true), '') = '' THEN PERFORM set_config('app.plan_lock_open', 'convert_sale_to_invoice', true); END IF;  -- plan lock: open RPC (20270210)
"
  L1=$(body);  run "$NU" "2. $1";  L0=$(body);  run "$N" "2. $1 with 20270210";  [ "$(body)" = "$L1" ] || die "2. $1: not the same with 20270210's line"
  run "$NU" "2. $1";  [ "$(body)" = "$L0" ] || die "2. $1: undo with 20270210's line"
  sw "  IF COALESCE(current_setting('app.plan_lock_open', true), '') = '' THEN PERFORM set_config('app.plan_lock_open', 'convert_sale_to_invoice', true); END IF;  -- plan lock: open RPC (20270210)
" '';  [ "$(body)" = "$B0" ] || die "2. $1: not as before"; }
sw 'not found for tenant' 'is not of tenant'
B0=$(body);  refused "$N" 'is not the body this was written for' "2. it changed another body";  [ "$(body)" = "$B0" ] || die "2. a refused run changed something"
sw 'is not of tenant' 'not found for tenant'
FN=issue_invoice_number;  sw 'Access denied' 'No access'
B0=$(body);  refused "$N" 'issue_invoice_number is not the body this was written for' "2. it changed another body";  [ "$(body)" = "$B0" ] || die "2. a refused run changed the other function"
sw 'No access' 'Access denied';  FN=convert_sale_to_invoice
try "as recorded"
for f in "$V:$U" "$P:$PU" "$O:$HERE/one_invoice_per_bill_undo.sql"; do run "${f#*:}" "2."; done
sw "  SELECT tenant_id INTO v_tenant_id FROM public.users WHERE id = p_user_id::text LIMIT 1;
" "  -- Own shop through the helper: NULL when the login is off or removed. /* off login (20270248) */
  IF p_user_id IS NOT DISTINCT FROM auth.uid() THEN v_tenant_id := public.current_tenant_id();
  ELSE SELECT tenant_id INTO v_tenant_id FROM public.users WHERE id = p_user_id::text LIMIT 1; END IF;
";  is "2. 20270248" "$($PSQL -c "SELECT md5(prosrc) FROM pg_proc WHERE proname = '$FN'")" 249e77dcbdfc375c436b5b8cc1dea774
if [ -n "${FILE_249:-}" ]; then
  for f in "$O" "$P" "$V"; do run "$f" "2."; done;  try "with 20270248"
  for f in "$U" "$PU" "$HERE/one_invoice_per_bill_undo.sql"; do run "$f" "2."; done;  run "$FILE_249" "2. 249"
  $PSQL -c "CREATE FUNCTION gst_shop_settings(uuid) RETURNS TABLE (tax_mode text) LANGUAGE sql AS 'SELECT ''INCLUSIVE''::text'" -c "CREATE FUNCTION sale_gst_amount(text, text, numeric) RETURNS numeric LANGUAGE sql AS 'SELECT 0::numeric'"
fi
for f in "$O" "$P" "$V"; do run "$f" "2."; done;  try "with 20270248${FILE_249:+ and 20270249}"
B0=$(body);  run "$N" "2.";  B1=$(body)
refused "$U" 'is not the body this was written for' "5. 20270284 was undone under it";  [ "$(body)" = "$B1" ] || die "5."
echo "ok 2  wants 20270284; one place; run twice; before or after 20270210; with 20270248${FILE_249:+, 20270249}; another body of either refused"

# ---- 3. after
fresh;  is "3. first" "$(make X2)" 'INV/*/0001';  at 9998
is "3. 9999" "$(make X4)" 'INV/*/9999';  is "3. 10000" "$(make X6)" 'INV/*/10000';  is "3. 10001" "$(make X8)" 'INV/*/10001'
is "3. again" "$(make X6)" 'INV/*/10000';  at 99999;  is "3. 100000" "$(make X10)" 'INV/*/100000'
fresh;  is "3. issued" "$(issue)" 'INV/*/0001';  at 9998
is "3. issued" "$(issue)" 'INV/*/9999';  is "3. issued" "$(issue)" 'INV/*/10000';  is "3. then made" "$(make X12)" 'INV/*/10001';  is "3. then issued" "$(issue)" 'INV/*/10002'
echo "ok 3  after: 0001, 9999, 10000, 10001, 100000; the two functions count on from each other"

# ---- 4. two callers over the edge
fresh;  at 9849;  $PSQL -c "DROP SEQUENCE IF EXISTS edge" -c "CREATE SEQUENCE edge"
echo "SELECT $FN('X' || 2 * nextval('edge'), u(), NULL, 'Name', '32ABCDE1234F1Z5');" > "$DIR/edge.sql"
"$BIN/pgbench" -n -c 2 -j 2 -t 150 -f "$DIR/edge.sql" -h 127.0.0.1 -p "$PORT" -U postgres postgres > "$DIR/bench" 2>&1 || die "4. $(grep -m3 -i error "$DIR/bench")"
is "4. race" "$($PSQL -c "SELECT count(*), count(DISTINCT x), min(x), max(x) FROM (SELECT split_part(invoice_number, '/', 3)::int x FROM invoices WHERE id <> 'INV-' || sale_id) y")" '300|300|9850|10149'
echo "ok 4  300 at once from 9850 to 10149: each number once, none missing"

# ---- 5.
for i in 1 2; do run "$NU" "5."; [ "$(body)" = "$B0" ] || die "5. undo is not exact"; done
echo "ok 5  undone exactly, run twice; 20270284 cannot be undone before it"
echo "ALL OK"
