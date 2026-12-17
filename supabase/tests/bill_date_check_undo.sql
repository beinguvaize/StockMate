-- ==============================================================
-- UNDO 20270223 bill_date_check (exact reverse; one statement)
-- ==============================================================
-- Reverse anchor swaps on process_sale, edit_sale and post_sale_to_ledger,
-- then the helper is dropped. Nothing else to decide: no rows were written.

DO $undo$
DECLARE
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);

  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.bd_unswap(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION 'undo 20270223: anchor "%" found % times', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_get_functiondef('public.process_sale'::regproc);
  v_def := pg_temp.bd_unswap(v_def,
    E'  -- bill_date_check (20270223): a real date (no range: a wrong till clock must not strand a paid bill); NULL = today.\n'
    '  PERFORM public._bill_date_checked(p_date, false);\n',
    '', 'process_sale check');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.edit_sale'::regproc);
  v_def := pg_temp.bd_unswap(v_def,
    E'  -- bill_date_check (20270223): a real date; 2000-01-01 .. today + 1 year only when the date changes; NULL = keep.\n'
    '  PERFORM public._bill_date_checked(p_date, left(p_date, 10) IS DISTINCT FROM left(v_sale.date, 10));\n',
    '', 'edit_sale check');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.post_sale_to_ledger()'::regprocedure);
  v_def := pg_temp.bd_unswap(v_def,
    E'      -- bill_date_check (20270223): a bad date is refused, never replaced with today.\n'
    '      v_when    := COALESCE(public._bill_date_checked(NULLIF(NEW."lastPaymentDate",''''), false),\n'
    '                            public._bill_date_checked(NEW.date, false), CURRENT_DATE);\n',
    E'      v_when    := COALESCE(NULLIF(NEW."lastPaymentDate",'''')::date, NEW.date::date, CURRENT_DATE);\n',
    'post_sale_to_ledger v_when');
  v_def := pg_temp.bd_unswap(v_def,
    E'          COALESCE(public._bill_date_checked(NEW.date, false), CURRENT_DATE), ''IN'', v_amount,',
    E'          COALESCE(NEW.date::date, CURRENT_DATE), ''IN'', v_amount,',
    'post_sale_to_ledger insert date');
  EXECUTE v_def;

  DROP FUNCTION public._bill_date_checked(text, boolean);

  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname IN ('process_sale', 'edit_sale', 'post_sale_to_ledger') AND prosrc LIKE '%20270223%') THEN
    RAISE EXCEPTION 'undo 20270223: a body still carries 20270223';
  END IF;

  DROP FUNCTION pg_temp.bd_unswap(text, text, text, text);
END
$undo$;
