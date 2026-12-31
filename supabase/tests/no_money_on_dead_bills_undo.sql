-- ==============================================================
-- UNDO 20270240 (exact reverse of the anchor swaps)
-- ==============================================================
DO $undo$
DECLARE
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.sw_20270240(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION '%: anchor "%" found % times', '20270240', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_get_functiondef('public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)'::regprocedure);
  v_def := pg_temp.sw_20270240(v_def,
    E'    v_ql_found := FOUND;\n    -- 20270240: again with the bill row held. A void or delete that was\n    -- running when the checks above read the bill has finished by now.\n    IF EXISTS (SELECT 1 FROM public.sales\n                WHERE id = p_sale_id AND tenant_id = p_tenant_id AND deleted_at IS NOT NULL) THEN\n      RAISE EXCEPTION USING\n        MESSAGE = ''This bill was deleted, so a return cannot be recorded on it.'',\n        HINT    = ''BILL_DELETED'';\n    ELSIF EXISTS (SELECT 1 FROM public.sales\n                   WHERE id = p_sale_id AND tenant_id = p_tenant_id AND voided_at IS NOT NULL) THEN\n      RAISE EXCEPTION USING\n        MESSAGE = ''This bill is voided. Unvoid it first, then record or undo its return.'',\n        HINT    = ''BILL_IS_VOIDED'';\n    END IF;\n',
    E'    v_ql_found := FOUND;\n',
    'return_locked');
  v_def := pg_temp.sw_20270240(v_def,
    E'  -- no_money_on_dead_bills (20270240): nor on a deleted bill. After the\n  -- replay guard, before the voided check (deleting a bill voids it too, and\n  -- a deleted bill cannot be unvoided first).\n  IF p_sale_id IS NOT NULL AND EXISTS (\n       SELECT 1 FROM public.sales\n        WHERE id = p_sale_id AND tenant_id = p_tenant_id AND deleted_at IS NOT NULL) THEN\n    RAISE EXCEPTION USING\n      MESSAGE = ''This bill was deleted, so a return cannot be recorded on it.'',\n      HINT    = ''BILL_DELETED'';\n  END IF;\n\n  -- A voided bill already brought back every unit not returned before it\n',
    E'  -- A voided bill already brought back every unit not returned before it\n',
    'return_deleted');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.settle_sale_payment(text,numeric,uuid,text,date,text)'::regprocedure);
  v_def := pg_temp.sw_20270240(v_def,
    E'    ''outstanding'', v_total - v_paid,\n    ''status'',      v_status,\n    ''method'',      v_method,\n    ''recorded'',    v_paid - ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2),  -- 20270240\n    ''payment_id'',  NULL\n  );\n',
    E'    ''outstanding'', v_total - v_paid,\n    ''status'',      v_status,\n    ''method'',      v_method\n  );\n',
    'settle_answer');
  v_def := pg_temp.sw_20270240(v_def,
    E'  -- A walk-in bill (no client record).\n',
    E'  -- A walk-in bill (no client record), or a voided / deleted one: as before.\n',
    'settle_walkin');
  v_def := pg_temp.sw_20270240(v_def,
    E'  -- A resend: the bill as it stands now, and what the first call recorded.\n  -- Answered before the voided / deleted check below: the first call landed,\n  -- whatever happened to the bill since.\n  IF v_dup THEN\n    v_paid := ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2);\n    v_pay_id := ''CP-'' || p_sale_id || ''-'' || substr(md5(p_tenant_id::text || '':'' || p_op_id), 1, 10);\n    SELECT cp.amount INTO v_take\n      FROM public.client_payments cp\n     WHERE cp.id = v_pay_id AND cp.tenant_id = p_tenant_id;\n    IF NOT FOUND THEN\n      v_pay_id := NULL;\n      IF v_credit OR v_pinned THEN\n        v_take := 0;\n      ELSE\n        -- no_money_on_dead_bills (20270240): a walk-in payment is the\n        -- collection row written in the transaction that claimed this op id\n        -- (both stamped now()). NULL when there is none to read: a credit\n        -- bill of no client, a bill that owed nothing, a deleted bill.\n        SELECT SUM(a.amount) INTO v_take\n          FROM public.processed_ops o\n          JOIN public.account_transactions a\n            ON a.tenant_id = p_tenant_id AND a.ref_type = ''SALE'' AND a.ref_id = p_sale_id\n           AND a.note = ''Collection on sale'' AND a.created_at = o.claimed_at\n         WHERE o.fn = ''settle_sale_payment'' AND o.op_id = p_tenant_id::text || '':'' || p_op_id;\n      END IF;\n    END IF;\n    RETURN jsonb_build_object(\n      ''sale_id'',     p_sale_id,\n      ''paid_amount'', v_paid,\n      ''outstanding'', v_total - v_paid,\n      ''status'',      v_sale."paymentStatus",\n      ''method'',      v_method,\n      ''recorded'',    v_take,\n      ''payment_id'',  v_pay_id,\n      ''duplicate'',   true\n    );\n  END IF;\n\n  -- no_money_on_dead_bills (20270240): nothing is recorded on a bill that is\n  -- not live. The refusal rolls the op id back too, so the same payment can\n  -- be sent again once the bill is restored.\n  IF v_sale.deleted_at IS NOT NULL THEN\n    RAISE EXCEPTION USING\n      MESSAGE = ''This bill was deleted, so a payment cannot be recorded on it.'',\n      HINT    = ''BILL_DELETED'';\n  END IF;\n  IF v_sale.voided_at IS NOT NULL THEN\n    RAISE EXCEPTION USING\n      MESSAGE = ''This bill is cancelled, so a payment cannot be recorded on it. Restore the bill first.'',\n      HINT    = ''BILL_VOIDED'';\n  END IF;\n',
    E'  -- A resend: the bill as it stands now, and what the first call recorded.\n  IF v_dup THEN\n    v_paid := ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2);\n    IF v_credit OR v_pinned THEN\n      v_pay_id := ''CP-'' || p_sale_id || ''-'' || substr(md5(p_tenant_id::text || '':'' || p_op_id), 1, 10);\n      SELECT cp.amount INTO v_take\n        FROM public.client_payments cp\n       WHERE cp.id = v_pay_id AND cp.tenant_id = p_tenant_id;\n      IF NOT FOUND THEN\n        v_take := 0;\n        v_pay_id := NULL;\n      END IF;\n      RETURN jsonb_build_object(\n        ''sale_id'',     p_sale_id,\n        ''paid_amount'', v_paid,\n        ''outstanding'', v_total - v_paid,\n        ''status'',      v_sale."paymentStatus",\n        ''method'',      v_method,\n        ''recorded'',    v_take,\n        ''payment_id'',  v_pay_id,\n        ''duplicate'',   true\n      );\n    END IF;\n    RETURN jsonb_build_object(\n      ''sale_id'',     p_sale_id,\n      ''paid_amount'', v_paid,\n      ''outstanding'', v_total - v_paid,\n      ''status'',      v_sale."paymentStatus",\n      ''method'',      v_method,\n      ''duplicate'',   true\n    );\n  END IF;\n',
    'settle_dup');
  EXECUTE v_def;

  DROP FUNCTION pg_temp.sw_20270240(text, text, text, text);

  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname IN ('settle_sale_payment', 'process_sales_return') AND prosrc LIKE '%20270240%') > 0 THEN
    RAISE EXCEPTION 'undo 20270240: a body still carries 20270240';
  END IF;
  NOTIFY pgrst, 'reload schema';
END
$undo$;
