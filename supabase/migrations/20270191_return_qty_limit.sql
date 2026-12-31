-- ============================================================================
-- A bill line can be returned only as many times as it was sold
-- ============================================================================
--
-- The fault: process_sales_return never compared what is being returned with
-- what the bill sold. A bill that sold 1 unit could be returned twice, by two
-- separate returns, and each one restocked the unit and (walk-in, or "Pay back
-- now") paid the money back again.
--
-- The rule, for a return that names a bill (p_sale_id), per product id:
--     units already returned on the bill by returns still standing
--   + units this return asks for (all its lines of that product)
--   must not exceed
--     units the bill sold (all its lines of that product)
-- Otherwise the whole return is refused before anything is written:
--     MESSAGE  'Only 0 of Britannia Bread left to return on this bill.'
--     DETAIL   'Sold 1, already returned 1, this return asks for 1.'
--     HINT     RETURN_QTY_EXCEEDS_SOLD
--     ERRCODE  23514 (check_violation; PostgREST answers 400, not a retry)
-- The first product over the limit (in the return's own line order) is named.
--
-- Where the figures come from:
--   * sold: sales.items of the bill as it stands now (edit_sale rewrites it,
--     so an edited bill counts its edited quantities), keyed by "id",
--     "quantity" in base units -- the same keys and units the return's
--     p_items carries and the stock code moves. A bill row with no items
--     array falls back to its sale_items lines.
--   * already returned: sales_returns.items of every return of the bill with
--     deleted_at IS NULL. Undo (reverse_sales_return) deletes the return, so
--     an undone return no longer counts and its units can be returned again.
--     The blob, not sales_return_items: write_sales_return_lines swallows its
--     own errors, so a return may have no line rows; the blob always exists.
--   * a line with no product id, or a quantity of 0 or less, is not limited
--     (the stock loop skips those lines too).
--   * loose quantities: numeric, with 0.0005 of slack so a client's binary
--     float (0.30000000000000004) is not refused against a sold 0.3.
--
-- Not limited:
--   * a return with no bill (Create Document "Sales Return" / credit note);
--   * a bill the server does not have (the return is refused anyway, by
--     sales_returns_sale_id_fkey; the web waits for the bill, PR 359).
--
-- Order inside process_sales_return: replay guard -> voided-bill check ->
-- refund permission/method -> THIS -> lines, return, stock, refund. After the
-- replay guard, so a resend of a return already recorded stays a quiet no-op
-- success, and no stock or money moves before the check.
--
-- Two returns of one bill at once: the bill row is locked (FOR UPDATE) before
-- counting, so the second waits for the first to commit and then counts it.
-- (process_sales_return already writes that row when a cost goes back; the
-- lock only takes it earlier.) The till's own check (till_process_return,
-- TILL_RETURN_TOO_MANY) runs first for the till and is unchanged.
--
-- Same 12-argument signature, CREATE OR REPLACE: no new overload, owner,
-- grants, SECURITY DEFINER, volatility and settings all kept (checked below).
-- Patched by anchor with an md5 guard on production's body (20270189), as
-- 20270189 did. No table, column or trigger is added. Stock, batches, cost
-- lines and the profit rule are untouched.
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
    -- 1. declarations
    [E'  v_rf_value    NUMERIC;\nBEGIN',
     E'  v_rf_value    NUMERIC;\n'
     || E'  v_ql_found    BOOLEAN;\n'
     || E'  v_ql_bill     JSONB;\n'
     || E'  v_ql          RECORD;\n'
     || E'BEGIN'],
    -- 2. the limit, before the lines and the return are written
    [E'\n  -- Inserted first, and sales_returns.id is the primary key',
     E'\n  -- return_qty_limit (20270191): a bill line can be returned only as many\n'
     || E'  -- times as it was sold. Per product: units returned by the bill''s\n'
     || E'  -- standing returns (an undone return is deleted and no longer counts)\n'
     || E'  -- plus this return''s units must not exceed the units the bill sold.\n'
     || E'  -- After the replay guard, so a resend stays a quiet no-op. The bill row\n'
     || E'  -- is locked first, so two returns at once take turns and the second\n'
     || E'  -- counts the first. A return with no bill is not limited.\n'
     || E'  IF p_sale_id IS NOT NULL AND jsonb_typeof(p_items) = ''array'' THEN\n'
     || E'    SELECT CASE WHEN jsonb_typeof(s.items) = ''array'' THEN s.items END\n'
     || E'      INTO v_ql_bill\n'
     || E'      FROM public.sales s\n'
     || E'     WHERE s.id = p_sale_id AND s.tenant_id = p_tenant_id\n'
     || E'     FOR UPDATE;\n'
     || E'    v_ql_found := FOUND;\n'
     || E'    IF v_ql_found THEN\n'
     || E'      SELECT a.pid, a.name, a.asked,\n'
     || E'             COALESCE(sd.sold, 0) AS sold, COALESCE(bk.back, 0) AS back\n'
     || E'        INTO v_ql\n'
     || E'        FROM (SELECT e.it->>''id'' AS pid,\n'
     || E'                     (array_agg(e.it->>''name'' ORDER BY e.ord))[1] AS name,\n'
     || E'                     min(e.ord) AS first_ord,\n'
     || E'                     sum((e.it->>''quantity'')::numeric) AS asked\n'
     || E'                FROM jsonb_array_elements(p_items) WITH ORDINALITY AS e(it, ord)\n'
     || E'               WHERE NULLIF(btrim(e.it->>''id''), '''') IS NOT NULL\n'
     || E'                 AND COALESCE((e.it->>''quantity'')::numeric, 0) > 0\n'
     || E'               GROUP BY 1) a\n'
     || E'        LEFT JOIN (\n'
     || E'          SELECT x.it->>''id'' AS pid, sum(x.q) AS sold FROM (\n'
     || E'            SELECT b.it, CASE WHEN (b.it->>''quantity'') ~ ''^[0-9]+(\\.[0-9]+)?$''\n'
     || E'                              THEN (b.it->>''quantity'')::numeric ELSE 0 END AS q\n'
     || E'              FROM jsonb_array_elements(COALESCE(v_ql_bill, ''[]''::jsonb)) AS b(it)\n'
     || E'            UNION ALL\n'
     || E'            SELECT jsonb_build_object(''id'', si.product_id), COALESCE(si.quantity, 0)\n'
     || E'              FROM public.sale_items si\n'
     || E'             WHERE v_ql_bill IS NULL AND si.sale_id = p_sale_id\n'
     || E'               AND si.tenant_id = p_tenant_id AND si.deleted_at IS NULL\n'
     || E'          ) x GROUP BY 1\n'
     || E'        ) sd ON sd.pid = a.pid\n'
     || E'        LEFT JOIN (\n'
     || E'          SELECT ri.it->>''id'' AS pid,\n'
     || E'                 sum(CASE WHEN (ri.it->>''quantity'') ~ ''^[0-9]+(\\.[0-9]+)?$''\n'
     || E'                          THEN (ri.it->>''quantity'')::numeric ELSE 0 END) AS back\n'
     || E'            FROM public.sales_returns r,\n'
     || E'                 jsonb_array_elements(CASE WHEN jsonb_typeof(r.items) = ''array''\n'
     || E'                                           THEN r.items ELSE ''[]''::jsonb END) AS ri(it)\n'
     || E'           WHERE r.sale_id = p_sale_id AND r.tenant_id = p_tenant_id\n'
     || E'             AND r.deleted_at IS NULL AND r.id <> p_id\n'
     || E'           GROUP BY 1\n'
     || E'        ) bk ON bk.pid = a.pid\n'
     || E'       WHERE COALESCE(bk.back, 0) + a.asked > COALESCE(sd.sold, 0) + 0.0005\n'
     || E'       ORDER BY a.first_ord\n'
     || E'       LIMIT 1;\n'
     || E'      IF FOUND THEN\n'
     || E'        RAISE EXCEPTION USING\n'
     || E'          MESSAGE = format(''Only %s of %s left to return on this bill.'',\n'
     || E'                      trim_scale(GREATEST(v_ql.sold - v_ql.back, 0)),\n'
     || E'                      COALESCE(NULLIF(btrim(v_ql.name), ''''), v_ql.pid)),\n'
     || E'          DETAIL  = format(''Sold %s, already returned %s, this return asks for %s.'',\n'
     || E'                      trim_scale(v_ql.sold), trim_scale(v_ql.back), trim_scale(v_ql.asked)),\n'
     || E'          HINT    = ''RETURN_QTY_EXCEEDS_SOLD'', ERRCODE = ''23514'';\n'
     || E'      END IF;\n'
     || E'    END IF;\n'
     || E'  END IF;\n'
     || E'\n  -- Inserted first, and sales_returns.id is the primary key']];
  i int;
BEGIN
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace) <> 1
     OR to_regprocedure(v_sig) IS NULL THEN
    RAISE EXCEPTION 'process_sales_return is not the one 12-parameter function: resolve that first';
  END IF;
  IF (SELECT prosrc FROM pg_proc WHERE oid = v_sig::regprocedure) LIKE '%RETURN_QTY_EXCEEDS_SOLD%' THEN
    RAISE EXCEPTION 'process_sales_return already has the return limit (20270191)';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) <> '636b50ce3d1dc19d8987bc630b156f48' THEN
    RAISE EXCEPTION 'process_sales_return is not production''s body (20270189); re-anchor 20270191';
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

  -- CREATE OR REPLACE, same signature: owner and grants are kept as they are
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
    RAISE EXCEPTION 'process_sales_return grants changed: was %, now %',
      v_acl, (SELECT proacl FROM pg_proc WHERE oid = v_sig::regprocedure);
  END IF;
  IF has_function_privilege('anon', v_sig::regprocedure, 'EXECUTE')
     OR NOT has_function_privilege('authenticated', v_sig::regprocedure, 'EXECUTE') THEN
    RAISE EXCEPTION 'process_sales_return: EXECUTE grants wrong (anon may run it, or signed-in users may not)';
  END IF;
  IF (SELECT prosrc FROM pg_proc WHERE oid = v_sig::regprocedure) NOT LIKE '%RETURN_QTY_EXCEEDS_SOLD%' THEN
    RAISE EXCEPTION 'process_sales_return: the limit did not land';
  END IF;
END $patch$;

NOTIFY pgrst, 'reload schema';
