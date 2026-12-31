#!/bin/sh
# Builds a rolled-back DEV test of the 20270226 guard: with the app.sale_edit
# mark taken out of post_sale_to_ledger (inside the test only), the guard
# block from the migration must refuse. Prints the SQL; run it with
#   sh confirm_upi_sale_guard_test.sh > /tmp/g.sql
#   supabase db query --linked -f /tmp/g.sql
# Expect: "ALL OK (rolled back): guard refused ..."
here=$(dirname "$0")
guard=$(sed -n '/^-- guard:begin/,/^-- guard:end/p' "$here/../migrations/20270226_confirm_upi_sale.sql" | sed '/^--/d')
cat <<SQL
DO \$t\$
DECLARE
  v_def text; v_err text := 'none';
BEGIN
  SET LOCAL lock_timeout = '10s';
  -- with 20270225 in place the guard passes
  EXECUTE \$g1\$ $guard \$g1\$;
  -- take the mark out of the trigger function (rolled back with the test)
  v_def := replace(pg_get_functiondef('public.post_sale_to_ledger()'::regprocedure), 'app.sale_edit', 'app.no_such_mark');
  EXECUTE v_def;
  BEGIN
    EXECUTE \$g2\$ $guard \$g2\$;
  EXCEPTION WHEN OTHERS THEN v_err := SQLERRM;
  END;
  IF v_err NOT LIKE 'confirm_upi_sale needs 20270225%' THEN
    RAISE EXCEPTION 'FAIL guard did not refuse: %', v_err;
  END IF;
  RAISE EXCEPTION 'ALL OK (rolled back): guard passes with 20270225; refuses without it: %', v_err;
END \$t\$;
SQL
