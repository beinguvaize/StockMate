-- ============================================================================
-- Cash return and refund, part 4 of 4: a return can pay money back; void and
-- undo-return refuse while a refund lives
-- ============================================================================
--
-- process_sales_return gains two optional parameters, at the end:
--     p_refund_amount numeric DEFAULT NULL, p_refund_method text DEFAULT NULL
-- A changed parameter list is a NEW function in Postgres, and two of them make
-- every PostgREST caller fail with "function is not unique" (PGRST203). So the
-- 10-parameter function is DROPPED here and the 12-parameter one created in
-- the same transaction, with the same owner, SECURITY DEFINER, settings and
-- EXECUTE grants. Every caller today still resolves to it unchanged:
--   web   restRpc('process_sales_return', {p_id .. p_date})   (10 names)
--   phone rpc('process_sales_return', params: {p_id .. p_date}) (10 names)
--   till  till_process_return: PERFORM process_sales_return(10 positional)
-- because the two new parameters have defaults.
--
-- What the return then does with money (after the return, its stock and its
-- lines are written exactly as before -- stock, batches and cost lines are
-- untouched, the profit rule is frozen):
--   * Walk-in (no customer): there is no account to hold credit, so the full
--     return value is paid back at once: a client_refunds row 'RFD-' || p_id,
--     method p_refund_method or CASH by default. That is the cash-book row a
--     walk-in return never had. No extra GL line: the return's own journal
--     already credits Cash (1000). An amount other than the full value is
--     refused (WALKIN_REFUND_IS_FULL). No permission check: the refund is the
--     record of what the return itself already did, and anyone who may make a
--     return still may (old phones and the till included).
--   * Named customer, p_refund_amount > 0: "Pay back now". Needs can_refund()
--     (REFUND_NOT_ALLOWED) and a method (REFUND_METHOD); then the one rule
--     _client_refund_insert (20270188): at most the credit the customer holds
--     after this return, at most this return's value. Refused -> the whole
--     return is refused, nothing is written; the screen says why.
--   * Named customer, no amount (or 0): no refund; the return is credit, as
--     before.
-- The return's replay guard (sales_returns.id) runs first, so a resend of a
-- return already recorded writes no second refund.
--
-- reverse_sales_return and void_sale REFUSE while a live refund points at the
-- return / at one of the bill's returns (decision 6), HINT RETURN_HAS_REFUND.
-- Delete the refund first (delete_client_refund, owner), then undo or void.
-- Patched by anchor with md5 guards on production's bodies (20270161 +
-- 20270171), as 20270161 / 20270171 did.
--
-- Not changed here: till_process_return (it calls the 10 positional
-- parameters, so a till walk-in return is refunded in full in CASH; the
-- till's own refund method and supervisor PIN are a later till change).
-- ============================================================================

-- ── process_sales_return: 10 -> 12 parameters ──────────────────────────────
DO $patch$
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
  IF to_regprocedure(v_new_sig) IS NOT NULL THEN
    RAISE EXCEPTION 'process_sales_return already has 12 parameters here';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_old_sig::regprocedure) <> '713c6f45be6867896bcf082017a62f1f' THEN
    RAISE EXCEPTION 'process_sales_return is not production''s body (20270161 + 20270171); re-anchor 20270189';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'process_sales_return has more than one signature: resolve that first';
  END IF;
  SELECT proowner, proacl INTO v_owner, v_acl FROM pg_proc WHERE oid = v_old_sig::regprocedure;
  v_def := pg_get_functiondef(v_old_sig::regprocedure);
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_def) - length(replace(v_def, a[i][1], ''))) / length(a[i][1]) <> 1 THEN
      RAISE EXCEPTION 'process_sales_return anchor % not found exactly once', i;
    END IF;
    v_def := replace(v_def, a[i][1], a[i][2]);
  END LOOP;

  EXECUTE format('DROP FUNCTION %s', v_old_sig);
  EXECUTE v_def;

  -- same owner and the same EXECUTE grants, nothing more
  EXECUTE format('ALTER FUNCTION %s OWNER TO %I', v_new_sig, (SELECT rolname FROM pg_roles WHERE oid = v_owner));
  -- (the schema's default privileges may have granted more on create)
  EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated, service_role', v_new_sig);
  FOR r IN SELECT DISTINCT a2.grantee FROM aclexplode(COALESCE(v_acl, acldefault('f', v_owner))) a2
            WHERE a2.privilege_type = 'EXECUTE' AND a2.grantee <> v_owner LOOP
    IF r.grantee = 0 THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO PUBLIC', v_new_sig);
    ELSE
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO %I', v_new_sig, (SELECT rolname FROM pg_roles WHERE oid = r.grantee));
    END IF;
  END LOOP;
  IF (SELECT array_agg(x::text ORDER BY x::text) FROM pg_proc p, unnest(p.proacl) x WHERE p.oid = v_new_sig::regprocedure)
     IS DISTINCT FROM (SELECT array_agg(x::text ORDER BY x::text) FROM unnest(v_acl) x) THEN
    RAISE EXCEPTION 'process_sales_return grants differ: was %, now %',
      v_acl, (SELECT proacl FROM pg_proc WHERE oid = v_new_sig::regprocedure);
  END IF;
END $patch$;

-- ── reverse_sales_return: refuse while a refund lives on the return ────────
DO $patch$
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
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) <> '3bd1ef254ee7d76daa55736fd06626e0' THEN
    RAISE EXCEPTION 'reverse_sales_return is not production''s body (20270161); re-anchor 20270189';
  END IF;
  v_def := pg_get_functiondef(v_sig::regprocedure);
  IF (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION 'reverse_sales_return anchor not found exactly once';
  END IF;
  EXECUTE replace(v_def, v_old, v_new);
END $patch$;

-- ── void_sale: refuse while a refund lives on one of the bill's returns ────
DO $patch$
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
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) <> 'e1e116d7300aeba85c5ced2026e70af0' THEN
    RAISE EXCEPTION 'void_sale is not production''s body (20270161); re-anchor 20270189';
  END IF;
  v_def := pg_get_functiondef(v_sig::regprocedure);
  IF (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION 'void_sale anchor not found exactly once';
  END IF;
  EXECUTE replace(v_def, v_old, v_new);
END $patch$;

-- ── closing check ───────────────────────────────────────────────────────────
DO $chk$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY['process_sales_return', 'reverse_sales_return', 'void_sale'] LOOP
    IF (SELECT count(*) FROM pg_proc WHERE proname = f AND pronamespace = 'public'::regnamespace) <> 1 THEN
      RAISE EXCEPTION '%: not exactly one signature', f;
    END IF;
    IF NOT (SELECT prosecdef FROM pg_proc WHERE proname = f AND pronamespace = 'public'::regnamespace) THEN
      RAISE EXCEPTION '%: no longer SECURITY DEFINER', f;
    END IF;
    IF has_function_privilege('anon', (SELECT oid FROM pg_proc WHERE proname = f AND pronamespace = 'public'::regnamespace), 'EXECUTE') THEN
      RAISE EXCEPTION '%: anon may execute it', f;
    END IF;
    IF NOT has_function_privilege('authenticated', (SELECT oid FROM pg_proc WHERE proname = f AND pronamespace = 'public'::regnamespace), 'EXECUTE') THEN
      RAISE EXCEPTION '%: signed-in users lost EXECUTE', f;
    END IF;
  END LOOP;
  IF to_regprocedure('public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)') IS NULL THEN
    RAISE EXCEPTION 'process_sales_return: 12-parameter signature missing';
  END IF;
  IF (SELECT proconfig FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace) IS NOT NULL
     OR (SELECT proconfig FROM pg_proc WHERE proname = 'void_sale' AND pronamespace = 'public'::regnamespace) IS DISTINCT FROM ARRAY['search_path=public'] THEN
    RAISE EXCEPTION 'settings changed on process_sales_return or void_sale';
  END IF;
END $chk$;

NOTIFY pgrst, 'reload schema';
