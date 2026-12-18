-- ==============================================================
-- UNDO 20270233 (exact reverse of every anchor swap; edit_sale returns void again)
-- ==============================================================
DO $undo$
DECLARE
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.sw_20270233(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION '%: anchor "%" found % times', '20270233', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_get_functiondef('public.edit_sale(text, jsonb, numeric, text, text, numeric, text, text, uuid, uuid, boolean, numeric)'::regprocedure);

  v_def := pg_temp.sw_20270233(v_def,
    E'      WHERE public.invoices.tenant_id = v_tenant_id;\n  END IF;\n\n  -- receipt_money_respreads (20270233): the answer says what receipt money\n  -- this bill holds now and where any difference went (other bills by id,\n  -- or the client''s advance). The re-spread itself is the replay''s\n  -- (_fifo_replay_client_payments, run by the sales trigger above).\n  DECLARE\n    v_rs_after JSONB := ''{}''::jsonb; v_rs_adv_after NUMERIC := 0; v_rs_moved JSONB;\n    v_rs_was NUMERIC := ROUND(COALESCE(v_sale.receipt_paid, 0)::numeric, 2); v_rs_now NUMERIC;\n  BEGIN\n    SELECT ROUND(COALESCE(receipt_paid, 0)::numeric, 2) INTO v_rs_now\n      FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id;\n    IF v_rs_client IS NOT NULL THEN\n      SELECT COALESCE(jsonb_object_agg(s.id, ROUND(s.receipt_paid::numeric, 2)), ''{}''::jsonb) INTO v_rs_after\n        FROM public.sales s\n       WHERE s.tenant_id = v_tenant_id AND s."shopId" = v_rs_client\n         AND s.deleted_at IS NULL AND s.voided_at IS NULL AND COALESCE(s.receipt_paid, 0) <> 0;\n      SELECT COALESCE(SUM(GREATEST(0, cp.amount - COALESCE((SELECT SUM((e->>''amount'')::numeric)\n                                                         FROM jsonb_array_elements(cp.allocated_to) e), 0))), 0)\n        INTO v_rs_adv_after\n        FROM public.client_payments cp\n       WHERE cp.tenant_id = v_tenant_id AND cp.client_id = v_rs_client\n         AND cp.deleted_at IS NULL AND cp.allocated_to IS NOT NULL;\n    END IF;\n    SELECT COALESCE(jsonb_agg(jsonb_build_object(''sale_id'', k, ''amount'', d) ORDER BY k), ''[]''::jsonb)\n      INTO v_rs_moved\n      FROM (SELECT k, ROUND(COALESCE((v_rs_after->>k)::numeric, 0) - COALESCE((v_rs_before->>k)::numeric, 0), 2) d\n              FROM (SELECT jsonb_object_keys(v_rs_before) k UNION SELECT jsonb_object_keys(v_rs_after)) ks) x\n     WHERE k <> p_id AND d <> 0;\n    IF v_rs_was <> COALESCE(v_rs_now, 0) THEN\n      INSERT INTO public.audit_log (tenant_id, actor_id, actor_email, action, entity_type, entity_id, summary, metadata)\n      SELECT v_tenant_id, au.id, au.email, ''RECEIPT_MONEY_MOVED'', ''sale'', p_id,\n             ''Bill edit moved '' || chr(8377) || to_char(v_rs_was - COALESCE(v_rs_now, 0), ''FM999999999990.00'')\n               || '' of client receipt money'',\n             jsonb_build_object(''client_id'', v_rs_client, ''receipt_before'', v_rs_was, ''receipt_after'', v_rs_now,\n                                ''moved_to'', v_rs_moved, ''advance_change'', ROUND(v_rs_adv_after - v_rs_adv_before, 2),\n                                ''actor'', auth.uid())\n        FROM (SELECT 1) one LEFT JOIN auth.users au ON au.id = auth.uid();\n    END IF;\n    RETURN jsonb_build_object(\n      ''sale_id'', p_id, ''client_id'', v_rs_client,\n      ''receipt_before'', v_rs_was, ''receipt_after'', COALESCE(v_rs_now, 0),\n      ''receipt_moved'', ROUND(v_rs_was - COALESCE(v_rs_now, 0), 2),\n      ''moved_to'', v_rs_moved,\n      ''advance_change'', ROUND(v_rs_adv_after - v_rs_adv_before, 2),\n      -- own money (till + later collections): before, after, cut (change\n      -- given back to the customer) or added (new till money). Null when\n      -- the bill held no receipt money (the plain edit rule applied).\n      ''own_before'', v_rs_own_before, ''own_after'', v_rs_own_after,\n      ''own_reduced'', CASE WHEN v_rs_keep THEN GREATEST(0, v_rs_own_before - v_rs_own_after) END,\n      ''own_added'', CASE WHEN v_rs_keep THEN GREATEST(0, v_rs_own_after - v_rs_own_before) END,\n      -- receipt money the replay put on the bill beyond what the typed paid\n      -- left room for (the total had room): ''Rs X of the client''s receipt\n      -- money was put on this bill''. Null when no paid was typed.\n      ''receipt_filled'', CASE WHEN v_rs_target IS NOT NULL\n                             THEN GREATEST(0, ROUND(COALESCE(v_rs_now, 0) - GREATEST(0, v_rs_target - v_rs_own_after), 2)) END);\n  END;\n',
    E'      WHERE public.invoices.tenant_id = v_tenant_id;\n  END IF;\n',
    'after');

  v_def := pg_temp.sw_20270233(v_def,
    E'  -- receipt_money_respreads (20270233): where the client''s receipt money sat\n  -- before the edit (bills, and what no bill held: the advance).\n  v_rs_client := v_sale."shopId";\n  IF v_rs_client IS NOT NULL THEN\n    SELECT COALESCE(jsonb_object_agg(s.id, ROUND(s.receipt_paid::numeric, 2)), ''{}''::jsonb) INTO v_rs_before\n      FROM public.sales s\n     WHERE s.tenant_id = v_tenant_id AND s."shopId" = v_rs_client\n       AND s.deleted_at IS NULL AND s.voided_at IS NULL AND COALESCE(s.receipt_paid, 0) <> 0;\n    SELECT COALESCE(SUM(GREATEST(0, cp.amount - COALESCE((SELECT SUM((e->>''amount'')::numeric)\n                                                       FROM jsonb_array_elements(cp.allocated_to) e), 0))), 0)\n      INTO v_rs_adv_before\n      FROM public.client_payments cp\n     WHERE cp.tenant_id = v_tenant_id AND cp.client_id = v_rs_client\n       AND cp.deleted_at IS NULL AND cp.allocated_to IS NOT NULL;\n  END IF;\n  PERFORM set_config(''app.sale_edit'', ''on'', true);\n',
    E'  PERFORM set_config(''app.sale_edit'', ''on'', true);\n',
    'before');

  v_def := pg_temp.sw_20270233(v_def,
    E'  -- 20270233: re-spread the client''s receipts here, always: the sales trigger\n  -- re-spreads only when the bill''s total, method, client, date, paid or\n  -- status changed, so an edit that wrote back the same paid left\n  -- receipt_paid 0 with the receipts still pointing at the bill. Then, when a\n  -- paid was typed and the receipts filled past it, till money gives way\n  -- (down to the later collections) until the bill is at the typed paid or\n  -- holds no till money. Running the replay twice is harmless.\n  IF v_rs_keep THEN\n    PERFORM public._fifo_replay_client_payments(v_tenant_id, v_rs_client);\n    IF v_rs_target IS NOT NULL THEN\n      DECLARE\n        v_rs_pn NUMERIC; v_rs_rn NUMERIC;\n      BEGIN\n        FOR v_rs_i IN 1..10 LOOP\n          SELECT ROUND(COALESCE("paidAmount", 0)::numeric, 2), ROUND(COALESCE(receipt_paid, 0)::numeric, 2)\n            INTO v_rs_pn, v_rs_rn\n            FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id;\n          EXIT WHEN v_rs_pn <= v_rs_target OR v_rs_pn - v_rs_rn <= v_rs_coll;\n          v_rs_own_after := GREATEST(v_rs_coll, v_rs_pn - v_rs_rn - (v_rs_pn - v_rs_target));\n          UPDATE public.sales\n             SET "paidAmount" = v_rs_own_after, receipt_paid = 0,\n                 "paymentStatus" = CASE WHEN v_rs_own_after >= v_total_rounded THEN ''PAID''\n                                        WHEN v_rs_own_after > 0 THEN ''PARTIAL'' ELSE ''UNPAID'' END\n           WHERE id = p_id AND tenant_id = v_tenant_id;\n          PERFORM public._fifo_replay_client_payments(v_tenant_id, v_rs_client);\n        END LOOP;\n      END;\n    END IF;\n    SELECT ROUND("paidAmount"::numeric, 2), "paymentStatus" INTO v_paid, v_status\n      FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id;\n    v_outstanding := GREATEST(0, v_total_rounded - v_paid);\n  END IF;\n\n  -- invoice_for_paid_named_bills (20270176): every bill of a named client\n',
    E'  -- invoice_for_paid_named_bills (20270176): every bill of a named client\n',
    'inv');

  v_def := pg_temp.sw_20270233(v_def,
    E'    "shopId" = p_shop_id, date = v_eff_date,\n    receipt_paid = CASE WHEN v_rs_keep THEN 0 ELSE receipt_paid END,  -- 20270233\n',
    E'    "shopId" = p_shop_id, date = v_eff_date,\n',
    'upd');

  v_def := pg_temp.sw_20270233(v_def,
    E'  END;\n\n  -- receipt_money_respreads (20270233): a bill holding client receipt money.\n  -- Money on the bill M = later collections C + receipt money R + till money;\n  -- own money = M - R (till + collections). The paid P the cashier sees is\n  -- the bill''s total paid, receipts included. With own money unchanged the\n  -- bill would show E = least(new total, M) (the replay refits R):\n  --   no P, P = M or P = E -> own money stays (capped at the new total);\n  --   P below C            -> refused (the later collections stay);\n  --   P above E            -> the difference is NEW till money (posts IN);\n  --   P below E            -> till money gives way first, down to C.\n  -- Receipt money is never cut by typing: the replay refits it to what is\n  -- left of the total. When it refits more than P left room for (the client\n  -- has more receipt money than the bill held), till money gives way again,\n  -- down to C, until the bill is at P or holds no till money; the bill then\n  -- shows more than P and receipt_filled says by how much. That makes a\n  -- repeat of the same edit change nothing.\n  -- Own money above the new total is cut to it, as on a bill without\n  -- receipts (the till row shrinks: change given back; own_reduced says it).\n  -- receipt_paid is cleared in the UPDATE below so the cash book posts the\n  -- own money; the replay then refits the receipts.\n  IF COALESCE(v_sale.receipt_paid, 0) > 0\n     AND UPPER(COALESCE(p_payment_method, ''CASH'')) <> ''CREDIT''\n     AND p_shop_id IS NOT DISTINCT FROM v_sale."shopId" THEN\n    v_rs_keep := true;\n    DECLARE\n      v_rs_m NUMERIC := ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2);\n      v_rs_r NUMERIC := ROUND(v_sale.receipt_paid::numeric, 2);\n      v_rs_e NUMERIC;\n      v_rs_p NUMERIC;\n    BEGIN\n      SELECT GREATEST(0, COALESCE(SUM(CASE WHEN note = ''Collection reversed'' THEN -amount ELSE amount END), 0))\n        INTO v_rs_coll\n        FROM public.account_transactions\n       WHERE ref_type = ''SALE'' AND ref_id = p_id AND tenant_id = v_tenant_id\n         AND note IN (''Collection on sale'', ''Collection reversed'');\n      v_rs_own_before := GREATEST(0, v_rs_m - v_rs_r);\n      v_rs_e := LEAST(v_total_rounded, v_rs_m);\n      v_rs_p := LEAST(v_total_rounded, GREATEST(0, ROUND(p_paid_amount, 2)));\n      IF p_paid_amount IS NULL OR ROUND(p_paid_amount, 2) = v_rs_m OR v_rs_p = v_rs_e THEN\n        v_paid := LEAST(v_total_rounded, v_rs_own_before);\n      ELSIF v_rs_p < v_rs_coll THEN\n        RAISE EXCEPTION USING\n          MESSAGE = ''PAID_BELOW_COLLECTED: This bill has '' || chr(8377)\n                    || to_char(v_rs_coll, ''FM999999999990.00'')\n                    || '' collected later; paid cannot go below that.'',\n          HINT = ''PAID_BELOW_COLLECTED'';\n      ELSE\n        v_rs_target := v_rs_p;\n        IF v_rs_p > v_rs_e THEN\n          v_paid := v_rs_own_before + (v_rs_p - v_rs_e);\n        ELSE\n          v_paid := GREATEST(v_rs_coll, LEAST(v_total_rounded, v_rs_own_before) - (v_rs_e - v_rs_p));\n        END IF;\n      END IF;\n    END;\n    v_paid := LEAST(v_total_rounded, ROUND(v_paid, 2));\n    v_rs_own_after := v_paid;\n    v_status := CASE WHEN v_paid >= v_total_rounded THEN ''PAID'' WHEN v_paid > 0 THEN ''PARTIAL'' ELSE ''UNPAID'' END;\n    v_outstanding := GREATEST(0, v_total_rounded - v_paid);\n  END IF;\n\n  PERFORM public.write_sale_lines(p_id, v_tenant_id, p_items);\n',
    E'  END;\n\n  PERFORM public.write_sale_lines(p_id, v_tenant_id, p_items);\n',
    'own');

  v_def := pg_temp.sw_20270233(v_def,
    E'                    || '' of that collection first (Reverse collection on this bill)''\n',
    E'                    || '' of that collection first (Reverse collection on this bill)''\n                    || CASE WHEN v_kc_floor - v_total_rounded > v_kc_coll\n                            THEN '' and take '' || chr(8377)\n                                 || to_char(v_kc_floor - v_total_rounded - v_kc_coll, ''FM999999999990.00'')\n                                 || '' of client receipt money off this bill (change the receipt)''\n                            ELSE '''' END\n',
    'clause');

  v_def := pg_temp.sw_20270233(v_def,
    E'      -- 20270233: receipt money is the client''s; a lower total re-spreads it\n      -- (_fifo_replay_client_payments) and the answer says where. No floor.\n      v_kc_floor := v_kc_coll;\n',
    E'      v_kc_floor := v_kc_coll + COALESCE(v_sale.receipt_paid, 0);\n',
    'floor');

  v_def := pg_temp.sw_20270233(v_def,
    E'  v_client_name TEXT; v_eff_date TEXT; v_total_cogs NUMERIC := 0;\n  -- receipt_money_respreads (20270233)\n  v_rs_client TEXT; v_rs_before JSONB := ''{}''::jsonb; v_rs_adv_before NUMERIC := 0; v_rs_keep BOOLEAN := false;\n  v_rs_own_before NUMERIC; v_rs_own_after NUMERIC;\n  v_rs_coll NUMERIC := 0; v_rs_target NUMERIC;\n',
    E'  v_client_name TEXT; v_eff_date TEXT; v_total_cogs NUMERIC := 0;\n',
    'declare');

  v_def := pg_temp.sw_20270233(v_def,
    E'RETURNS jsonb',
    E'RETURNS void',
    'ret');

  -- The return type changes (void <-> jsonb): CREATE OR REPLACE cannot, so
  -- drop and create with the same arguments (no second overload).
  DROP FUNCTION public.edit_sale(text, jsonb, numeric, text, text, numeric, text, text, uuid, uuid, boolean, numeric);
  EXECUTE v_def;

  -- A dropped function loses its grants; put back exactly the ones it had
  -- (postgres, authenticated, service_role; not PUBLIC, not anon).
  REVOKE ALL ON FUNCTION public.edit_sale(text, jsonb, numeric, text, text, numeric, text, text, uuid, uuid, boolean, numeric) FROM PUBLIC, anon;
  GRANT EXECUTE ON FUNCTION public.edit_sale(text, jsonb, numeric, text, text, numeric, text, text, uuid, uuid, boolean, numeric) TO authenticated, service_role;
  IF (SELECT array_to_string(proacl, ',') FROM pg_proc WHERE oid = 'public.edit_sale(text, jsonb, numeric, text, text, numeric, text, text, uuid, uuid, boolean, numeric)'::regprocedure)
     <> 'postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres' THEN
    RAISE EXCEPTION '%: grants are not as before: %', '20270233',
      (SELECT array_to_string(proacl, ',') FROM pg_proc WHERE oid = 'public.edit_sale(text, jsonb, numeric, text, text, numeric, text, text, uuid, uuid, boolean, numeric)'::regprocedure);
  END IF;

  DROP FUNCTION pg_temp.sw_20270233(text, text, text, text);
  NOTIFY pgrst, 'reload schema';

  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname = 'edit_sale' AND (prosrc LIKE '%20270233%' OR prorettype <> 'void'::regtype)) THEN
    RAISE EXCEPTION 'undo 20270233: edit_sale still carries 20270233';
  END IF;
END
$undo$;
