-- ==============================================================
-- Undo 20270198_return_goes_back_on_the_van
-- ==============================================================
-- Puts process_sales_return back to the body it had before 20270198, by
-- swapping its text back, and refuses unless the result is byte-for-byte
-- the expected body:
--   process_sales_return  1857d196... -> f04ca96f... (production, 20270194 + 20270196)
-- Same signature, CREATE OR REPLACE: owner, grants, SECURITY DEFINER and
-- volatility are kept (checked). reverse_sales_return was not changed by
-- 20270198 and is not touched. Writes no data.
--
-- After this undo a new return of a van bill goes to the oldest warehouse
-- again. Returns recorded meanwhile keep restock_location_id = their van, so
-- undoing one of them still takes its units off that van (where they are).
-- Run only with the owner's yes.

DO $undo$
DECLARE
  v_sig  text := 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)';
  v_def  text;
  v_acl  aclitem[];
  v_owner oid;
  v_vol  "char";
  v_conf text[];
  v_md5  text;
  v_want text := 'f04ca96f967e1866d1f00e9102e33b90';
  a text[][] := ARRAY[
    [E'  -- return_restocks_bill_location (20270194): the goods go back to the\n'
     || E'  -- warehouse the bill was sold from (sales.location_id).\n'
     || E'  -- return_goes_back_on_the_van (20270198): a van bill''s goods go back\n'
     || E'  -- on that van, the mirror of the van sale, while the van and its\n'
     || E'  -- location are live and the bill''s route (if any) is not closed.\n'
     || E'  -- The oldest warehouse, as before, when there is no bill, the bill has\n'
     || E'  -- no location, a deleted warehouse, or a van that is gone or whose\n'
     || E'  -- route is closed. Recorded on the return (restock_location_id);\n'
     || E'  -- reverse_sales_return takes it from there.\n'
     || E'  SELECT l.id INTO v_location\n'
     || E'    FROM public.sales s\n'
     || E'    JOIN public.inventory_locations l\n'
     || E'      ON l.id = s.location_id AND l.tenant_id = s.tenant_id\n'
     || E'     AND l.type = ''WAREHOUSE'' AND l.deleted_at IS NULL\n'
     || E'   WHERE p_sale_id IS NOT NULL AND s.id = p_sale_id AND s.tenant_id = p_tenant_id;\n'
     || E'  IF v_location IS NULL AND p_sale_id IS NOT NULL THEN\n'
     || E'    SELECT l.id INTO v_location\n'
     || E'      FROM public.sales s\n'
     || E'      JOIN public.inventory_locations l\n'
     || E'        ON l.id = s.location_id AND l.tenant_id = s.tenant_id\n'
     || E'       AND l.type = ''VEHICLE'' AND l.deleted_at IS NULL\n'
     || E'     WHERE s.id = p_sale_id AND s.tenant_id = p_tenant_id\n'
     || E'       AND NOT EXISTS (SELECT 1 FROM public.vehicles v\n'
     || E'                        WHERE v.tenant_id = s.tenant_id AND v.id = l.reference_id\n'
     || E'                          AND v.deleted_at IS NOT NULL)\n'
     || E'       AND (NULLIF(btrim(COALESCE(s.route_id, '''')), '''') IS NULL\n'
     || E'            OR EXISTS (SELECT 1 FROM public.routes r\n'
     || E'                        WHERE r.id = s.route_id AND r.tenant_id = s.tenant_id\n'
     || E'                          AND r.deleted_at IS NULL\n'
     || E'                          AND UPPER(COALESCE(r.status, '''')) NOT IN\n'
     || E'                              (''RECONCILED'', ''COMPLETED'', ''CLOSED'', ''CANCELLED'')));\n'
     || E'  END IF;\n'
     || E'  IF v_location IS NULL THEN\n',
     E'  -- return_restocks_bill_location (20270194): the goods go back to the\n'
     || E'  -- warehouse the bill was sold from (sales.location_id). The oldest\n'
     || E'  -- warehouse, as before, when there is no bill, the bill has no\n'
     || E'  -- location, or it is a van or a deleted warehouse. Recorded on the\n'
     || E'  -- return (restock_location_id); reverse_sales_return takes it from there.\n'
     || E'  SELECT l.id INTO v_location\n'
     || E'    FROM public.sales s\n'
     || E'    JOIN public.inventory_locations l\n'
     || E'      ON l.id = s.location_id AND l.tenant_id = s.tenant_id\n'
     || E'     AND l.type = ''WAREHOUSE'' AND l.deleted_at IS NULL\n'
     || E'   WHERE p_sale_id IS NOT NULL AND s.id = p_sale_id AND s.tenant_id = p_tenant_id;\n'
     || E'  IF v_location IS NULL THEN\n'],
    [E'''system'', p_tenant_id, ''RETURN'', p_id, ''SALES_RETURN'', true, NULL);',
     E'''system'', p_tenant_id, NULL, p_id, ''SALES_RETURN'', true, NULL);']];
  i int;
BEGIN
  SELECT md5(prosrc), proowner, proacl, provolatile, proconfig INTO v_md5, v_owner, v_acl, v_vol, v_conf
    FROM pg_proc WHERE oid = v_sig::regprocedure;
  IF v_md5 IS DISTINCT FROM '1857d19624c1cc7603fac873f79918d7' THEN
    RAISE EXCEPTION 'process_sales_return is not the 20270198 body (md5 %); nothing undone', v_md5;
  END IF;
  v_def := pg_get_functiondef(v_sig::regprocedure);
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_def) - length(replace(v_def, a[i][1], ''))) / length(a[i][1]) <> 1 THEN
      RAISE EXCEPTION 'process_sales_return: 20270198 text % not found exactly once', i;
    END IF;
    v_def := replace(v_def, a[i][1], a[i][2]);
  END LOOP;
  EXECUTE v_def;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) <> v_want THEN
    RAISE EXCEPTION 'undo did not give back the expected process_sales_return body exactly';
  END IF;
  IF (SELECT ROW(proowner, provolatile, prosecdef, proconfig) FROM pg_proc WHERE oid = v_sig::regprocedure)
       IS DISTINCT FROM ROW(v_owner, v_vol, true, v_conf)
     OR (SELECT proacl FROM pg_proc WHERE oid = v_sig::regprocedure) IS DISTINCT FROM v_acl
     OR (SELECT count(*) FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'process_sales_return: owner, volatility, settings, grants, SECURITY DEFINER or signature count changed';
  END IF;
END $undo$;

COMMENT ON COLUMN public.sales_returns.restock_location_id IS
  'Warehouse this return put its stock back into (20270194); reverse_sales_return takes it from here. NULL: recorded before 20270194, put back in the oldest warehouse.';

NOTIFY pgrst, 'reload schema';
