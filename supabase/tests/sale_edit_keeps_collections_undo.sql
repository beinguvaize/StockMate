-- ==============================================================
-- UNDO 20270227 sale_edit_keeps_collections (exact reverse; one statement)
-- ==============================================================
-- Removes the check block from edit_sale. No rows were written by the
-- migration, so none are touched here. Independent of the undo of 20270225.

DO $undo$
DECLARE
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  -- 20270230 builds on this one (its anchors include these lines): undo
  -- 20270230 first (reverse_sale_collection_undo.sql).
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND (proname = 'reverse_sale_collection' OR prosrc LIKE '%20270230%')) THEN
    RAISE EXCEPTION 'undo 20270227: 20270230 is applied; undo it first';
  END IF;

  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.kc_unswap(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION 'undo 20270227: anchor "%" found % times', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_get_functiondef('public.edit_sale'::regproc);
  v_def := pg_temp.kc_unswap(v_def,
    E'  -- sale_edit_keeps_collections (20270227): money collected later on this\n'
    '  -- bill is real; the edit may not take paid below it or make it CREDIT.\n'
    '  DECLARE\n'
    '    v_kc_coll  NUMERIC;\n'
    '    v_kc_floor NUMERIC;\n'
    '  BEGIN\n'
    '    SELECT COALESCE(SUM(amount), 0) INTO v_kc_coll\n'
    '      FROM public.account_transactions\n'
    '     WHERE ref_type = ''SALE'' AND ref_id = p_id AND tenant_id = v_tenant_id\n'
    '       AND note = ''Collection on sale'';\n'
    '    IF v_kc_coll > 0 THEN\n'
    '      v_kc_floor := v_kc_coll + COALESCE(v_sale.receipt_paid, 0);\n'
    '      -- The edited total is below the money collected: paid is capped at\n'
    '      -- the total, so no paid figure can meet it. Refund first.\n'
    '      IF v_total_rounded < v_kc_floor THEN\n'
    '        RAISE EXCEPTION USING\n'
    '          MESSAGE = ''PAID_BELOW_COLLECTED: '' || chr(8377) || to_char(v_kc_floor, ''FM999999999990.00'')\n'
    '                    || '' was collected on this bill later, more than the new total ''\n'
    '                    || chr(8377) || to_char(v_total_rounded, ''FM999999999990.00'')\n'
    '                    || ''. Refund the extra '' || chr(8377)\n'
    '                    || to_char(v_kc_floor - v_total_rounded, ''FM999999999990.00'')\n'
    '                    || '' first (cash refund), then edit.'',\n'
    '          HINT = ''PAID_BELOW_COLLECTED'';\n'
    '      END IF;\n'
    '      IF UPPER(COALESCE(p_payment_method, ''CASH'')) = ''CREDIT'' OR v_paid < v_kc_floor THEN\n'
    '        RAISE EXCEPTION USING\n'
    '          MESSAGE = ''PAID_BELOW_COLLECTED: This bill has '' || chr(8377)\n'
    '                    || to_char(v_kc_floor, ''FM999999999990.00'')\n'
    '                    || '' collected later; paid cannot go below that''\n'
    '                    || CASE WHEN UPPER(COALESCE(p_payment_method, ''CASH'')) = ''CREDIT''\n'
    '                            THEN '' and it cannot be made a credit bill.'' ELSE ''.'' END,\n'
    '          HINT = ''PAID_BELOW_COLLECTED'';\n'
    '      END IF;\n'
    '    END IF;\n'
    '  END;\n'
    '\n',
    '', 'edit_sale 20270227 block');
  EXECUTE v_def;

  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname = 'edit_sale'
              AND (prosrc LIKE '%20270227%' OR prosrc LIKE '%PAID_BELOW_COLLECTED%')) THEN
    RAISE EXCEPTION 'undo 20270227: edit_sale still carries 20270227';
  END IF;

  DROP FUNCTION pg_temp.kc_unswap(text, text, text, text);
END
$undo$;
