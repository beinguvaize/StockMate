-- ==============================================================
-- UNDO 20270228 unvoid_sale_money (exact reverse; one statement)
-- ==============================================================
-- Reverse anchor swaps on unvoid_sale, last first. No rows were written by
-- the migration, so none are touched here. Independent of the undos of
-- 20270225 / 20270227 (but undo this one BEFORE 20270225's: it needs the mark).

DO $undo$
DECLARE
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  -- 20270230 builds on this one (its anchors include these lines): undo
  -- 20270230 first (reverse_sale_collection_undo.sql).
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND (proname = 'reverse_sale_collection' OR prosrc LIKE '%20270230%')) THEN
    RAISE EXCEPTION 'undo 20270228: 20270230 is applied; undo it first';
  END IF;

  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.uv_unswap(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION 'undo 20270228: anchor "%" found % times', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_get_functiondef('public.unvoid_sale'::regproc);
  v_def := pg_temp.uv_unswap(v_def,
    E'   WHERE id = p_id;\n  PERFORM set_config(''app.sale_edit'', '''', true);\nEND;\n',
    E'   WHERE id = p_id;\nEND;\n',
    'voided bill update end');
  v_def := pg_temp.uv_unswap(v_def,
    E'         "paymentStatus" = v_uv_status,  -- 20270228\n'
    '         "paidAmount"    = v_uv_paid,\n',
    E'         "paymentStatus" = ''PAID'',\n'
    '         "paidAmount"    = COALESCE(p_paid_amount, "totalAmount"),\n',
    'voided bill paid');
  v_def := pg_temp.uv_unswap(v_def,
    E'  PERFORM set_config(''app.sale_edit'', ''on'', true);  -- 20270228: the bill''s own money\n'
    '  UPDATE public.sales\n     SET voided_at      = NULL,\n',
    E'  UPDATE public.sales\n     SET voided_at      = NULL,\n',
    'voided bill update');
  v_def := pg_temp.uv_unswap(v_def,
    E'    PERFORM set_config(''app.sale_edit'', ''on'', true);  -- 20270228: the bill''s own money\n'
    '    UPDATE public.sales\n'
    '       SET "paymentStatus" = v_uv_status,\n'
    '           "paidAmount"    = v_uv_paid\n'
    '     WHERE id = p_id;\n'
    '    PERFORM set_config(''app.sale_edit'', '''', true);\n'
    '    RETURN;\n',
    E'    UPDATE public.sales\n'
    '       SET "paymentStatus" = ''PAID'',\n'
    '           "paidAmount"    = COALESCE(p_paid_amount, v_sale."totalAmount")\n'
    '     WHERE id = p_id;\n'
    '    RETURN;\n',
    'live bill update');
  v_def := pg_temp.uv_unswap(v_def,
    E'    RAISE EXCEPTION ''Access denied'';\n  END IF;\n'
    '\n'
    '  -- unvoid_sale_money (20270228): paid within 0 .. total (NULL = the total),\n'
    '  -- the status follows it as edit_sale sets it, and money collected later\n'
    '  -- on this bill is never taken below.\n'
    '  v_uv_total := ROUND(COALESCE(v_sale."totalAmount", 0)::numeric, 2);\n'
    '  v_uv_paid  := LEAST(GREATEST(0, ROUND(COALESCE(p_paid_amount, v_sale."totalAmount", 0)::numeric, 2)), v_uv_total);\n'
    '  v_uv_status := CASE WHEN v_uv_paid >= v_uv_total THEN ''PAID''\n'
    '                      WHEN v_uv_paid > 0 THEN ''PARTIAL'' ELSE ''UNPAID'' END;\n'
    '  SELECT COALESCE(SUM(amount), 0) INTO v_uv_coll\n'
    '    FROM public.account_transactions\n'
    '   WHERE ref_type = ''SALE'' AND ref_id = p_id AND tenant_id = v_sale.tenant_id\n'
    '     AND note = ''Collection on sale'';\n'
    '  IF v_uv_coll > 0 THEN\n'
    '    v_uv_floor := v_uv_coll + COALESCE(v_sale.receipt_paid, 0);\n'
    '    IF UPPER(COALESCE(v_sale."paymentMethod", ''CASH'')) = ''CREDIT'' OR v_uv_paid < v_uv_floor THEN\n'
    '      RAISE EXCEPTION USING\n'
    '        MESSAGE = ''PAID_BELOW_COLLECTED: This bill has '' || chr(8377)\n'
    '                  || to_char(v_uv_floor, ''FM999999999990.00'')\n'
    '                  || '' collected later; paid cannot go below that.'',\n'
    '        HINT = ''PAID_BELOW_COLLECTED'';\n'
    '    END IF;\n'
    '  END IF;\n',
    E'    RAISE EXCEPTION ''Access denied'';\n  END IF;\n',
    'access check');
  v_def := pg_temp.uv_unswap(v_def,
    E'  SELECT * INTO v_sale FROM public.sales WHERE id = p_id FOR UPDATE;  -- 20270228\n',
    E'  SELECT * INTO v_sale FROM public.sales WHERE id = p_id;\n',
    'select bill');
  v_def := pg_temp.uv_unswap(v_def,
    E'  v_back       numeric;\n'
    '  -- unvoid_sale_money (20270228)\n'
    '  v_uv_total   numeric;\n'
    '  v_uv_paid    numeric;\n'
    '  v_uv_status  text;\n'
    '  v_uv_coll    numeric;\n'
    '  v_uv_floor   numeric;\n'
    'BEGIN\n',
    E'  v_back       numeric;\nBEGIN\n',
    'declare');
  EXECUTE v_def;

  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname = 'unvoid_sale' AND prosrc LIKE '%20270228%') THEN
    RAISE EXCEPTION 'undo 20270228: unvoid_sale still carries 20270228';
  END IF;

  DROP FUNCTION pg_temp.uv_unswap(text, text, text, text);
END
$undo$;
