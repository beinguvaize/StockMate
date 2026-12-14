-- ============================================================================
-- No return on a delivery bill that has not been dispatched
-- ============================================================================
--
-- The fault: process_sales_return accepted a return on a bill whose
-- fulfillment_status is 'PENDING_DISPATCH'. Such a bill has taken no stock and
-- no batch yet (the goods leave at dispatch, dispatch_sale), so the return
-- found no batch to put back, added the units to the shelf through
-- adjust_inventory_atomic (units that never left, plus a minted ADJUSTMENT
-- batch), and took off COGS that was never booked.
--
-- The rule: a return that names a bill still PENDING_DISPATCH is refused
-- before anything is written:
--     MESSAGE  'This bill has not been dispatched yet. Dispatch it or edit the bill instead.'
--     HINT     RETURN_BEFORE_DISPATCH
--     ERRCODE  23514 (check_violation; PostgREST answers 400, not a retry)
--
-- Order inside process_sales_return: replay guard -> voided-bill check ->
-- THIS -> refund permission/method -> return limit (20270191) -> lines,
-- return, stock, refund. After the replay guard, so a resend of a return
-- already recorded stays a quiet no-op success.
--
-- A return with no bill, or a bill FULFILLED / DISPATCHED, is unchanged.
--
-- Same 12-argument signature, CREATE OR REPLACE: no new overload; owner,
-- grants, SECURITY DEFINER, volatility and settings kept (checked below).
-- Patched by anchor with an md5 guard on production's body (20270191). No
-- table, column or trigger is added. Stock, batches and the cost rule are
-- untouched.
-- ============================================================================

DO $patch$
DECLARE
  v_sig   text := 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)';
  v_def   text;
  v_acl   aclitem[];
  v_owner oid;
  v_vol   "char";
  v_conf  text[];
  a text[][] := ARRAY[
    [E'\n  -- return_with_refund (20270189): "Pay back now" to a named customer',
     E'\n  -- return_before_dispatch (20270193): a delivery bill not dispatched yet\n'
     || E'  -- has taken no stock and no batch, so there is nothing to bring back:\n'
     || E'  -- the return would add units that never left and take off cost never\n'
     || E'  -- booked. Dispatch it first, or edit the bill. After the replay guard,\n'
     || E'  -- so a resend of a recorded return stays a quiet no-op.\n'
     || E'  IF p_sale_id IS NOT NULL AND EXISTS (\n'
     || E'       SELECT 1 FROM public.sales\n'
     || E'        WHERE id = p_sale_id AND tenant_id = p_tenant_id\n'
     || E'          AND fulfillment_status = ''PENDING_DISPATCH'') THEN\n'
     || E'    RAISE EXCEPTION USING\n'
     || E'      MESSAGE = ''This bill has not been dispatched yet. Dispatch it or edit the bill instead.'',\n'
     || E'      HINT    = ''RETURN_BEFORE_DISPATCH'', ERRCODE = ''23514'';\n'
     || E'  END IF;\n'
     || E'\n  -- return_with_refund (20270189): "Pay back now" to a named customer']];
  i int;
BEGIN
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace) <> 1
     OR to_regprocedure(v_sig) IS NULL THEN
    RAISE EXCEPTION 'process_sales_return is not the one 12-parameter function: resolve that first';
  END IF;
  IF (SELECT prosrc FROM pg_proc WHERE oid = v_sig::regprocedure) LIKE '%RETURN_BEFORE_DISPATCH%' THEN
    RAISE EXCEPTION 'process_sales_return already has the dispatch check (20270193)';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) <> 'e1f1dd4f9eb4f75fee4971c10fb6a1c2' THEN
    RAISE EXCEPTION 'process_sales_return is not production''s body (20270191); re-anchor 20270193';
  END IF;
  SELECT proowner, proacl, provolatile, proconfig INTO v_owner, v_acl, v_vol, v_conf
    FROM pg_proc WHERE oid = v_sig::regprocedure;
  v_def := pg_get_functiondef(v_sig::regprocedure);
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_def) - length(replace(v_def, a[i][1], ''))) / length(a[i][1]) <> 1 THEN
      RAISE EXCEPTION 'process_sales_return anchor % not found exactly once', i;
    END IF;
    v_def := replace(v_def, a[i][1], a[i][2]);
  END LOOP;

  EXECUTE v_def;

  IF (SELECT count(*) FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'process_sales_return: a second signature appeared';
  END IF;
  IF (SELECT ROW(proowner, provolatile, prosecdef, proconfig) FROM pg_proc WHERE oid = v_sig::regprocedure)
     IS DISTINCT FROM ROW(v_owner, v_vol, true, v_conf) THEN
    RAISE EXCEPTION 'process_sales_return: owner, volatility, SECURITY DEFINER or settings changed';
  END IF;
  IF (SELECT array_agg(x::text ORDER BY x::text) FROM pg_proc p, unnest(p.proacl) x WHERE p.oid = v_sig::regprocedure)
     IS DISTINCT FROM (SELECT array_agg(x::text ORDER BY x::text) FROM unnest(v_acl) x) THEN
    RAISE EXCEPTION 'process_sales_return grants changed';
  END IF;
  IF has_function_privilege('anon', v_sig::regprocedure, 'EXECUTE')
     OR NOT has_function_privilege('authenticated', v_sig::regprocedure, 'EXECUTE') THEN
    RAISE EXCEPTION 'process_sales_return: EXECUTE grants wrong';
  END IF;
  IF (SELECT prosrc FROM pg_proc WHERE oid = v_sig::regprocedure) NOT LIKE '%RETURN_BEFORE_DISPATCH%' THEN
    RAISE EXCEPTION 'process_sales_return: the check did not land';
  END IF;
END $patch$;

NOTIFY pgrst, 'reload schema';
