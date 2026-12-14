-- ============================================================================
-- UNDO of 20270186-20270190 (cash return and refund, server part)
-- ============================================================================
-- Run as ONE transaction (BEGIN ... COMMIT) only if the refund feature must be
-- taken out. Puts back, byte for byte (md5-checked), the bodies that 20270186-89
-- changed: process_sales_return (10 parameters again, same grants),
-- reverse_sales_return, void_sale, _client_balance, _restore_from,
-- backup_status; drops everything the five added (20270190 added only the
-- trigger trg_sales_refund_guard on sales and its function).
--
-- REFUSES if any refund row exists, deleted or not: those rows are money
-- records (cash book OUT rows and journals hang off them). Export them first
-- and decide with the owner; then delete them on purpose and re-run.
-- The stored balances are re-summed for every client that had a refund.
-- ============================================================================

DO $guard$
BEGIN
  IF to_regclass('public.client_refunds') IS NULL THEN
    RAISE EXCEPTION 'client_refunds does not exist: nothing to undo';
  END IF;
  IF EXISTS (SELECT 1 FROM public.client_refunds) THEN
    RAISE EXCEPTION 'client_refunds holds % row(s): export them and decide with the owner first', (SELECT count(*) FROM public.client_refunds);
  END IF;
END $guard$;

-- process_sales_return: 12 -> 10 parameters, same owner and grants
DO $undo$
DECLARE
  v_old_sig text := 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date)';
  v_new_sig text := 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)';
  v_def  text;
  v_owner oid;
  v_acl  aclitem[];
  r record;
  a text[][] := ARRAY[
    -- 1. the parameter list
    [E'p_reason text, p_date date)\n RETURNS void',
     E'p_reason text, p_date date, p_refund_amount numeric DEFAULT NULL::numeric, p_refund_method text DEFAULT NULL::text)\n RETURNS void'],
    -- 2. declarations
    [E'  v_restores    JSONB := ''[]''::jsonb;\nBEGIN',
     E'  v_restores    JSONB := ''[]''::jsonb;\n'
     || E'  v_rf_client   TEXT := NULLIF(btrim(COALESCE(p_client_id, '''')), '''');\n'
     || E'  v_rf_value    NUMERIC;\n'
     || E'BEGIN'],
    -- 3. refuse early (after the replay guard and the voided-bill check) a
    --    "pay back now" the caller may not make, or one with no method
    [E'      HINT    = ''BILL_IS_VOIDED'';\n  END IF;\n',
     E'      HINT    = ''BILL_IS_VOIDED'';\n  END IF;\n\n'
     || E'  -- return_with_refund (20270189): "Pay back now" to a named customer\n'
     || E'  -- needs the right to pay money back and a method. Checked before any\n'
     || E'  -- stock moves; the amount itself is checked once the return is written.\n'
     || E'  IF v_rf_client IS NOT NULL AND COALESCE(p_refund_amount, 0) <> 0 THEN\n'
     || E'    IF NOT public.can_refund() THEN\n'
     || E'      RAISE EXCEPTION USING\n'
     || E'        MESSAGE = ''Only the owner, or a login allowed to edit Sales, can pay money back.'',\n'
     || E'        HINT    = ''REFUND_NOT_ALLOWED'', ERRCODE = ''42501'';\n'
     || E'    END IF;\n'
     || E'    IF UPPER(btrim(COALESCE(p_refund_method, ''''))) NOT IN (''CASH'', ''UPI'', ''BANK'') THEN\n'
     || E'      RAISE EXCEPTION USING\n'
     || E'        MESSAGE = ''Choose how the money is paid back: Cash, UPI or Bank.'',\n'
     || E'        HINT    = ''REFUND_METHOD'', ERRCODE = ''22023'';\n'
     || E'    END IF;\n'
     || E'  END IF;\n'],
    -- 4. the refund, after the return and its stock are written
    [E'  -- sales_returns trigger; it is no longer adjusted by hand here.\nEND;',
     E'  -- sales_returns trigger; it is no longer adjusted by hand here.\n\n'
     || E'  -- return_with_refund (20270189): money paid back with the return.\n'
     || E'  -- Walk-in: the full value, at once (Cash unless told otherwise) -- the\n'
     || E'  -- cash-book row a walk-in return never had; its journal already credits\n'
     || E'  -- Cash, so the refund posts no GL line. Named customer: only when asked,\n'
     || E'  -- within the credit they hold after this return (_client_refund_insert).\n'
     || E'  SELECT total_amount INTO v_rf_value FROM public.sales_returns\n'
     || E'   WHERE id = p_id AND tenant_id = p_tenant_id;\n'
     || E'  IF v_rf_client IS NULL THEN\n'
     || E'    IF COALESCE(v_rf_value, 0) > 0 THEN\n'
     || E'      PERFORM public._client_refund_insert(''RFD-'' || p_id, p_tenant_id, NULL, p_id,\n'
     || E'        COALESCE(NULLIF(p_refund_amount, 0), v_rf_value), COALESCE(NULLIF(btrim(p_refund_method), ''''), ''CASH''),\n'
     || E'        p_date, NULL, NULL, ''RETURN'');\n'
     || E'    END IF;\n'
     || E'  ELSIF COALESCE(p_refund_amount, 0) <> 0 THEN\n'
     || E'    PERFORM public._client_refund_insert(''RFD-'' || p_id, p_tenant_id, v_rf_client, p_id,\n'
     || E'      p_refund_amount, p_refund_method, p_date, NULL, NULL, ''RETURN'');\n'
     || E'  END IF;\n'
     || E'END;']];
  i int;
BEGIN
  SELECT proowner, proacl INTO v_owner, v_acl FROM pg_proc WHERE oid = v_new_sig::regprocedure;
  v_def := pg_get_functiondef(v_new_sig::regprocedure);
  FOR i IN REVERSE array_length(a, 1) .. 1 LOOP
    IF (length(v_def) - length(replace(v_def, a[i][2], ''))) / length(a[i][2]) <> 1 THEN
      RAISE EXCEPTION 'process_sales_return: 20270189 text % not there exactly once', i;
    END IF;
    v_def := replace(v_def, a[i][2], a[i][1]);
  END LOOP;
  EXECUTE format('DROP FUNCTION %s', v_new_sig);
  EXECUTE v_def;
  EXECUTE format('ALTER FUNCTION %s OWNER TO %I', v_old_sig, (SELECT rolname FROM pg_roles WHERE oid = v_owner));
  EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated, service_role', v_old_sig);
  FOR r IN SELECT DISTINCT a2.grantee FROM aclexplode(COALESCE(v_acl, acldefault('f', v_owner))) a2
            WHERE a2.privilege_type = 'EXECUTE' AND a2.grantee <> v_owner LOOP
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO %s', v_old_sig,
                   CASE WHEN r.grantee = 0 THEN 'PUBLIC' ELSE quote_ident((SELECT rolname FROM pg_roles WHERE oid = r.grantee)) END);
  END LOOP;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_old_sig::regprocedure) <> '713c6f45be6867896bcf082017a62f1f' THEN
    RAISE EXCEPTION 'process_sales_return: not back to production''s body';
  END IF;
END $undo$;

-- reverse_sales_return: take the 20270186-89 lines back out
DO $undo$
DECLARE
  v_sig text := 'public.reverse_sales_return(text,uuid)';
  v_def text;
  v_old text := E'      HINT    = ''BILL_IS_VOIDED'';\n  END IF;\n';
  v_new text := E'      HINT    = ''BILL_IS_VOIDED'';\n  END IF;\n\n'
             || E'  -- return_with_refund (20270189): money was handed back on this return.\n'
             || E'  -- Undoing it would leave the cash book saying it went out for nothing.\n'
             || E'  IF EXISTS (SELECT 1 FROM public.client_refunds f\n'
             || E'              WHERE f.tenant_id = p_tenant_id AND f.return_id = p_return_id\n'
             || E'                AND f.deleted_at IS NULL) THEN\n'
             || E'    RAISE EXCEPTION USING\n'
             || E'      MESSAGE = ''Money was paid back on this return. Delete that refund first, then undo the return.'',\n'
             || E'      HINT    = ''RETURN_HAS_REFUND'';\n'
             || E'  END IF;\n';
BEGIN
  v_def := pg_get_functiondef(v_sig::regprocedure);
  IF (length(v_def) - length(replace(v_def, v_new, ''))) / length(v_new) <> 1 THEN
    RAISE EXCEPTION 'reverse_sales_return: the 20270186-89 text is not there exactly once';
  END IF;
  EXECUTE replace(v_def, v_new, v_old);
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) NOT IN ('3bd1ef254ee7d76daa55736fd06626e0') THEN
    RAISE EXCEPTION 'reverse_sales_return: not back to the body before 20270186-89';
  END IF;
END $undo$;


-- void_sale: take the 20270186-89 lines back out
DO $undo$
DECLARE
  v_sig text := 'public.void_sale(text,text,uuid)';
  v_def text;
  v_old text := E'  IF v_sale.voided_at IS NOT NULL THEN RETURN; END IF;\n';
  v_new text := E'  IF v_sale.voided_at IS NOT NULL THEN RETURN; END IF;\n\n'
             || E'  -- return_with_refund (20270189): money was handed back on a return of\n'
             || E'  -- this bill. Voiding would drop the return from the books while the\n'
             || E'  -- cash book still says the money went out.\n'
             || E'  IF EXISTS (SELECT 1 FROM public.client_refunds f\n'
             || E'              JOIN public.sales_returns r ON r.id = f.return_id AND r.tenant_id = f.tenant_id\n'
             || E'             WHERE r.sale_id = p_id AND r.tenant_id = v_sale.tenant_id\n'
             || E'               AND r.deleted_at IS NULL AND f.deleted_at IS NULL) THEN\n'
             || E'    RAISE EXCEPTION USING\n'
             || E'      MESSAGE = ''Money was paid back on a return of this bill. Delete that refund first, then void the bill.'',\n'
             || E'      HINT    = ''RETURN_HAS_REFUND'';\n'
             || E'  END IF;\n';
BEGIN
  v_def := pg_get_functiondef(v_sig::regprocedure);
  IF (length(v_def) - length(replace(v_def, v_new, ''))) / length(v_new) <> 1 THEN
    RAISE EXCEPTION 'void_sale: the 20270186-89 text is not there exactly once';
  END IF;
  EXECUTE replace(v_def, v_new, v_old);
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) NOT IN ('e1e116d7300aeba85c5ced2026e70af0') THEN
    RAISE EXCEPTION 'void_sale: not back to the body before 20270186-89';
  END IF;
END $undo$;


-- _restore_from: take the 20270186-89 lines back out
DO $undo$
DECLARE
  v_sig text := 'public._restore_from(uuid,uuid,text)';
  v_def text;
  v_old text := E'     AND NOT EXISTS (SELECT 1 FROM _chunks c WHERE c.table_name = t.table_name);';
  v_new text := E'     AND NOT EXISTS (SELECT 1 FROM _chunks c WHERE c.table_name = t.table_name)\n'
             || E'     -- client_refunds (20270186): a table older files may lack is only\n'
             || E'     -- missing if this shop holds rows in it that the restore would erase.\n'
             || E'     AND NOT CASE WHEN t.table_name = ANY (public._restore_optional_tables())\n'
             || E'                  THEN NOT public._restore_table_has_rows(t.table_name, p_tenant_id)\n'
             || E'                  ELSE false END;';
BEGIN
  v_def := pg_get_functiondef(v_sig::regprocedure);
  IF (length(v_def) - length(replace(v_def, v_new, ''))) / length(v_new) <> 1 THEN
    RAISE EXCEPTION '_restore_from: the 20270186-89 text is not there exactly once';
  END IF;
  EXECUTE replace(v_def, v_new, v_old);
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) NOT IN ('d320e532575b9158b4161062ad688031', '6f478ea68328c2efa4361fe0d1a591c5') THEN
    RAISE EXCEPTION '_restore_from: not back to the body before 20270186-89';
  END IF;
END $undo$;


-- backup_status: take the 20270186-89 lines back out
DO $undo$
DECLARE
  v_sig text := 'public.backup_status(uuid,text[],integer)';
  v_def text;
  v_old text := E'  v_need := public._restore_needs_tables();';
  v_new text := E'  v_need := public._restore_needs_tables();\n'
             || E'  -- client_refunds (20270186): as _restore_from, a table older files may\n'
             || E'  -- lack is needed only when this shop holds rows in it.\n'
             || E'  v_need := ARRAY(SELECT x FROM unnest(v_need) x\n'
             || E'                   WHERE CASE WHEN x = ANY (public._restore_optional_tables())\n'
             || E'                              THEN public._restore_table_has_rows(x, p_tenant_id)\n'
             || E'                              ELSE true END\n'
             || E'                   ORDER BY x);';
BEGIN
  v_def := pg_get_functiondef(v_sig::regprocedure);
  IF (length(v_def) - length(replace(v_def, v_new, ''))) / length(v_new) <> 1 THEN
    RAISE EXCEPTION 'backup_status: the 20270186-89 text is not there exactly once';
  END IF;
  EXECUTE replace(v_def, v_new, v_old);
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) NOT IN ('255d5f11531d1fbd288afc7aaa9be95f') THEN
    RAISE EXCEPTION 'backup_status: not back to the body before 20270186-89';
  END IF;
END $undo$;

-- _client_balance: without refunds
DO $undo$
DECLARE
  v_sig text := 'public._client_balance(uuid,text)';
  v_def text;
  a text[][] := ARRAY[
    [E'  v_returns numeric;\nBEGIN',
     E'  v_returns numeric;\n  v_refunds numeric;\nBEGIN'],
    [E'  RETURN ROUND(v_owed - GREATEST(0, v_pool - v_alloc - v_ralloc) - v_returns, 2);',
     E'  -- client_refund_postings (20270187): money paid back to the customer\n'
     || E'  -- (Cash / UPI / Bank) uses up their credit, so it moves the balance back\n'
     || E'  -- toward zero. Live refunds only; a deleted refund gives the credit back.\n'
     || E'  SELECT COALESCE(SUM(COALESCE(f.amount, 0)), 0)\n'
     || E'    INTO v_refunds\n'
     || E'  FROM public.client_refunds f\n'
     || E'  WHERE f.tenant_id = p_tenant_id\n'
     || E'    AND f.client_id = p_client_id\n'
     || E'    AND f.deleted_at IS NULL;\n\n'
     || E'  RETURN ROUND(v_owed - GREATEST(0, v_pool - v_alloc - v_ralloc) - v_returns + v_refunds, 2);']];
  i int;
BEGIN
  v_def := pg_get_functiondef(v_sig::regprocedure);
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_def) - length(replace(v_def, a[i][2], ''))) / length(a[i][2]) <> 1 THEN
      RAISE EXCEPTION '_client_balance: 20270187 text % not there exactly once', i;
    END IF;
    v_def := replace(v_def, a[i][2], a[i][1]);
  END LOOP;
  EXECUTE v_def;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) <> '42366ab84e7b03c599fbd7262da1c516' THEN
    RAISE EXCEPTION '_client_balance: not back to the 20270132 body';
  END IF;
END $undo$;

-- 20270190 (IF EXISTS: the undo also works where 190 was never applied)
DROP TRIGGER IF EXISTS trg_sales_refund_guard ON public.sales;
DROP FUNCTION IF EXISTS public._trg_sales_refund_guard();
DROP FUNCTION public.refund_client_credit(text, uuid, text, numeric, text, date, text, text);
DROP FUNCTION public.delete_client_refund(uuid, text);
DROP FUNCTION public.client_refund_limit(uuid, text, numeric);
DROP FUNCTION public._client_refund_insert(text, uuid, text, text, numeric, text, date, text, text, text);
DROP FUNCTION public.can_refund();
DROP FUNCTION public._refund_money(numeric);
DROP TRIGGER trg_client_refunds_post_ledger ON public.client_refunds;
DROP TRIGGER trg_gl_client_refunds ON public.client_refunds;
DROP TRIGGER trg_client_refunds_outstanding ON public.client_refunds;
DROP FUNCTION public.post_client_refund_to_ledger();
DROP FUNCTION public.gl_post_client_refunds();
DROP FUNCTION public._trg_client_refunds_recalc_outstanding();
DROP FUNCTION public.gl_post_client_refund_row(public.client_refunds);
DROP TABLE public.client_refunds;
DROP FUNCTION public._restore_table_has_rows(text, uuid);
DROP FUNCTION public._restore_optional_tables();
DELETE FROM public.processed_ops WHERE fn = 'refund_client_credit';

DO $chk$
BEGIN
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'process_sales_return: not exactly one signature';
  END IF;
  IF EXISTS (SELECT 1 FROM public.account_transactions WHERE ref_type = 'CLIENT_REFUND')
     OR EXISTS (SELECT 1 FROM public.gl_journals WHERE reference_type = 'CLIENT_REFUND') THEN
    RAISE EXCEPTION 'refund cash-book rows or journals remain';
  END IF;
END $chk$;

NOTIFY pgrst, 'reload schema';
