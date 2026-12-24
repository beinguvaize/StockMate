-- UNDO 20270255 (exact: post_sale_to_ledger's text goes back to what it was)
-- Refuses while a voided bill still has kept cash rows: dropping the column
-- would lose the days and accounts its money came in on. Un-void or delete
-- those bills first, or save the column.
DO $undo$
DECLARE v_def text; v_a int; v_b int; v_n int;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  SELECT count(*) INTO v_n FROM public.sales WHERE void_cash_rows IS NOT NULL AND deleted_at IS NULL;
  IF v_n > 0 THEN
    RAISE EXCEPTION '20270255 undo: % voided bill(s) hold kept cash rows; nothing changed', v_n;
  END IF;
  v_def := pg_get_functiondef('public.post_sale_to_ledger()'::regprocedure);
  v_def := replace(v_def, E'  v_posted   numeric;  -- 20270255\n  v_rows     int;\n', '');
  v_a := position(E'\n    -- void_takes_its_cash_rows (20270255)\n' IN v_def);
  v_b := position(E'        v_edited := v_edited OR v_method = ''CREDIT'';\n      END IF;\n    END IF;\n' IN v_def);
  IF v_a = 0 OR v_b < v_a THEN
    RAISE EXCEPTION '20270255 undo: the block is not in post_sale_to_ledger as written';
  END IF;
  v_def := left(v_def, v_a - 1)
        || substr(v_def, v_b + length(E'        v_edited := v_edited OR v_method = ''CREDIT'';\n      END IF;\n    END IF;\n'));
  EXECUTE v_def;
  DROP TRIGGER trg_sales_void_cash_rows ON public.sales;
  DROP FUNCTION public.tg_sales_void_cash_rows();
  ALTER TABLE public.sales DROP COLUMN void_cash_rows;
END $undo$;
NOTIFY pgrst, 'reload schema';
