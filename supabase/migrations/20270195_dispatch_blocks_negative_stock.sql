-- ============================================================================
-- Dispatch obeys "Stop sale on negative stock"
-- ============================================================================
--
-- The fault: a shop that turned on business_profile.block_negative_stock
-- (20261013) has every counter bill refused when a line needs more than the
-- selling location holds. process_sale skips that check for a delivery bill
-- (PENDING_DISPATCH) on purpose -- "a delivery has not been fulfilled at the
-- counter yet" -- because the goods leave at dispatch. But dispatch_sale never
-- made the check, so a delivery bill could take stock below zero (the
-- balance floors at 0 with GREATEST, so the shortfall simply vanished).
--
-- The rule: dispatch_sale makes process_sale's check, copied line for line,
-- against the location dispatch takes the goods from (sales.location_id,
-- else the oldest warehouse), before anything is written:
--     MESSAGE  'NEGATIVE_STOCK_BLOCKED: <name> has <have> in stock and this bill needs <want>'
--     ERRCODE  23514 (check_violation)
--   * Only when the shop has block_negative_stock on.
--   * SERVICE products are exempt; a product not found is skipped (the join).
--   * Each bill line is checked on its own, first failing line by name, as
--     process_sale does. Same text and code, so the web's existing parser
--     (src/lib/tillBills.js STOCK_MSG, errorCodes DB-03) reads it as is.
--   * process_sale's till exception (app.till_offline_accept = the bill id)
--     is not copied: it only lets an offline till sale through at the counter
--     and never applies to a dispatch.
--
-- Order inside dispatch_sale: lock the bill -> resend (DISPATCHED) quiet
-- no-op -> voided refused -> not PENDING_DISPATCH refused -> source location
-- -> THIS -> stock, batches, cost, status. A refused dispatch leaves the bill
-- PENDING_DISPATCH, untouched.
--
-- The cost loop is untouched (still line for line process_sale's).
-- process_sale is not touched. Same signature, CREATE OR REPLACE: no new
-- overload; owner, grants, SECURITY DEFINER, volatility and settings checked.
-- md5 guard on production's body (20270192). No table, column or row changes.
-- ============================================================================

DO $patch$
DECLARE
  v_sig   text := 'public.dispatch_sale(text,uuid)';
  v_def   text;
  v_acl   aclitem[];
  v_owner oid;
  v_vol   "char";
  v_conf  text[];
  v_want  text := 'dee204add80d7c86af068d26b76ba627';
  a text[][] := ARRAY[
    [E'\n  FOR item IN SELECT * FROM jsonb_to_recordset(v_sale.items) AS x(id TEXT, quantity NUMERIC, name TEXT) LOOP\n',
     E'\n  -- dispatch_blocks_negative_stock (20270195): "Stop sale on negative\n'
     || E'  -- stock" -- process_sale''s check, copied line for line, made here\n'
     || E'  -- because process_sale skips it for a delivery bill. Against the place\n'
     || E'  -- the goods leave from, before anything is written.\n'
     || E'  IF COALESCE((SELECT bp.block_negative_stock FROM public.business_profile bp\n'
     || E'                WHERE bp.tenant_id = v_sale.tenant_id LIMIT 1), FALSE) THEN\n'
     || E'    FOR item IN\n'
     || E'      SELECT x.name AS nm, x.quantity AS want, COALESCE(b.quantity, 0) AS have\n'
     || E'      FROM jsonb_to_recordset(v_sale.items) AS x(id TEXT, quantity NUMERIC, name TEXT)\n'
     || E'      JOIN public.products p ON p.id = x.id AND p.tenant_id = v_sale.tenant_id\n'
     || E'      LEFT JOIN public.inventory_balances b\n'
     || E'        ON b.product_id = x.id AND b.tenant_id = v_sale.tenant_id\n'
     || E'       AND b.location_id = v_source_location\n'
     || E'      WHERE COALESCE(p.product_type, ''GOODS'') <> ''SERVICE''\n'
     || E'        AND COALESCE(b.quantity, 0) < x.quantity\n'
     || E'      ORDER BY x.name LIMIT 1\n'
     || E'    LOOP\n'
     || E'      RAISE EXCEPTION ''NEGATIVE_STOCK_BLOCKED: % has % in stock and this bill needs %'',\n'
     || E'        item.nm, ROUND(item.have::numeric, 2), ROUND(item.want::numeric, 2)\n'
     || E'        USING ERRCODE = ''check_violation'';\n'
     || E'    END LOOP;\n'
     || E'  END IF;\n'
     || E'\n  FOR item IN SELECT * FROM jsonb_to_recordset(v_sale.items) AS x(id TEXT, quantity NUMERIC, name TEXT) LOOP\n']];
  i int;
BEGIN
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'dispatch_sale' AND pronamespace = 'public'::regnamespace) <> 1
     OR to_regprocedure(v_sig) IS NULL THEN
    RAISE EXCEPTION 'dispatch_sale is not the one 2-parameter function: resolve that first';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) = v_want THEN
    RAISE EXCEPTION 'dispatch_sale already has the stock check (20270195)';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) <> 'a86ed89a0c1fb85092aeb428738555e8' THEN
    RAISE EXCEPTION 'dispatch_sale is not production''s body (20270192); re-anchor 20270195';
  END IF;
  SELECT proowner, proacl, provolatile, proconfig INTO v_owner, v_acl, v_vol, v_conf
    FROM pg_proc WHERE oid = v_sig::regprocedure;
  v_def := pg_get_functiondef(v_sig::regprocedure);
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_def) - length(replace(v_def, a[i][1], ''))) / length(a[i][1]) <> 1 THEN
      RAISE EXCEPTION 'dispatch_sale anchor % not found exactly once', i;
    END IF;
    v_def := replace(v_def, a[i][1], a[i][2]);
  END LOOP;

  EXECUTE v_def;

  IF (SELECT count(*) FROM pg_proc WHERE proname = 'dispatch_sale' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'dispatch_sale: a second signature appeared';
  END IF;
  IF (SELECT ROW(proowner, provolatile, prosecdef, proconfig) FROM pg_proc WHERE oid = v_sig::regprocedure)
     IS DISTINCT FROM ROW(v_owner, v_vol, true, v_conf) THEN
    RAISE EXCEPTION 'dispatch_sale: owner, volatility, SECURITY DEFINER or settings changed';
  END IF;
  IF (SELECT array_agg(x::text ORDER BY x::text) FROM pg_proc p, unnest(p.proacl) x WHERE p.oid = v_sig::regprocedure)
     IS DISTINCT FROM (SELECT array_agg(x::text ORDER BY x::text) FROM unnest(v_acl) x) THEN
    RAISE EXCEPTION 'dispatch_sale grants changed';
  END IF;
  IF has_function_privilege('anon', v_sig::regprocedure, 'EXECUTE')
     OR NOT has_function_privilege('authenticated', v_sig::regprocedure, 'EXECUTE') THEN
    RAISE EXCEPTION 'dispatch_sale: EXECUTE grants wrong';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) IS DISTINCT FROM v_want THEN
    RAISE EXCEPTION 'dispatch_sale: patched body is not the reviewed one (md5 %)',
      (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure);
  END IF;
END $patch$;

NOTIFY pgrst, 'reload schema';
