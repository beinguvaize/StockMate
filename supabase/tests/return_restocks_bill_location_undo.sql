-- ==============================================================
-- Undo 20270194_return_restocks_bill_location
-- ==============================================================
-- Puts process_sales_return and reverse_sales_return back to the bodies they
-- had before 20270194, by cutting its text out again, and refuses unless the
-- result is byte-for-byte the expected body:
--   process_sales_return  1ea61dae... -> c3fa7059... (production, 20270193)
--                         f04ca96f... -> 0be000b6... (20270196 still applied)
--   reverse_sales_return  69eda90f... -> 09cfed46... (production)
--                         f810baea... -> aedf386b... (20270196 still applied)
-- Same signatures, CREATE OR REPLACE: owner, grants, SECURITY DEFINER and
-- volatility are kept (checked). Writes no data.
--
-- The column sales_returns.restock_location_id is KEPT (nullable, harmless):
-- dropping it would lose where returns made meanwhile put their stock. After
-- this undo, an undo of such a return takes its units from the oldest
-- warehouse again (today's rule); for a return whose bill was at another
-- warehouse, move those units by hand or re-apply 20270194 first.
-- Run only with the owner's yes.

DO $undo$
DECLARE
  v_sig  text := 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)';
  v_def  text;
  v_acl  aclitem[];
  v_md5  text;
  v_want text;
  v_pairs text[][] := ARRAY[['1ea61daea8c128ac0ca564d1851ad7b0', 'c3fa7059c12a44e50b53e8c49e132f56'],
                            ['f04ca96f967e1866d1f00e9102e33b90', '0be000b66fafd1b68657adcbb70a3efe']];
  a text[][] := ARRAY[
    [E'\n  -- return_restocks_bill_location (20270194): the goods go back to the\n'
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
     || E'  IF v_location IS NULL THEN\n'
     || E'    SELECT id INTO v_location FROM public.inventory_locations\n'
     || E'     WHERE tenant_id = p_tenant_id AND type = ''WAREHOUSE''\n'
     || E'     ORDER BY created_at ASC NULLS LAST LIMIT 1;\n'
     || E'  END IF;\n\n  -- WITH ORDINALITY',
     E'\n  SELECT id INTO v_location FROM public.inventory_locations\n'
     || E'   WHERE tenant_id = p_tenant_id AND type = ''WAREHOUSE''\n'
     || E'   ORDER BY created_at ASC NULLS LAST LIMIT 1;\n\n  -- WITH ORDINALITY'],
    [E'        v_pid, v_location, v_left,\n',
     E'        v_pid, NULL, v_left,\n'],
    [E'cost_reversed = v_total_back,\n         restock_location_id = v_location\n   WHERE id = p_id AND tenant_id = p_tenant_id;',
     E'cost_reversed = v_total_back\n   WHERE id = p_id AND tenant_id = p_tenant_id;']];
  i int;
BEGIN
  SELECT md5(prosrc), proacl INTO v_md5, v_acl FROM pg_proc WHERE oid = v_sig::regprocedure;
  SELECT v_pairs[j][2] INTO v_want FROM generate_subscripts(v_pairs, 1) j WHERE v_pairs[j][1] = v_md5;
  IF v_want IS NULL THEN
    RAISE EXCEPTION 'process_sales_return is not a 20270194 body (md5 %); nothing undone', v_md5;
  END IF;
  v_def := pg_get_functiondef(v_sig::regprocedure);
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_def) - length(replace(v_def, a[i][1], ''))) / length(a[i][1]) <> 1 THEN
      RAISE EXCEPTION 'process_sales_return: 20270194 text % not found exactly once', i;
    END IF;
    v_def := replace(v_def, a[i][1], a[i][2]);
  END LOOP;
  EXECUTE v_def;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) <> v_want THEN
    RAISE EXCEPTION 'undo did not give back the expected process_sales_return body exactly';
  END IF;
  IF (SELECT proacl FROM pg_proc WHERE oid = v_sig::regprocedure) IS DISTINCT FROM v_acl
     OR NOT (SELECT prosecdef FROM pg_proc WHERE oid = v_sig::regprocedure)
     OR (SELECT count(*) FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'process_sales_return: grants, SECURITY DEFINER or signature count changed';
  END IF;
END $undo$;

DO $undo$
DECLARE
  v_sig  text := 'public.reverse_sales_return(text,uuid)';
  v_def  text;
  v_acl  aclitem[];
  v_md5  text;
  v_want text;
  v_pairs text[][] := ARRAY[['69eda90fd1ea6968072465d09f7cfaa6', '09cfed4662f69ae59fea1e1e7714fb45'],
                            ['f810baeac8c50f1b6851215492699b53', 'aedf386bc637dfdf66d754459d226b4c']];
  a text[][] := ARRAY[
    [E'  -- The location the return put the goods back into. From 20270194 the\n'
     || E'  -- return records it (restock_location_id: the bill''s warehouse, or the\n'
     || E'  -- oldest). A return recorded before that has none: it restored to the\n'
     || E'  -- tenant''s oldest warehouse, so they leave from there, as before.\n'
     || E'  v_location := v_ret.restock_location_id;\n'
     || E'  IF v_location IS NULL THEN\n'
     || E'    SELECT id INTO v_location FROM public.inventory_locations\n'
     || E'     WHERE tenant_id = p_tenant_id AND type = ''WAREHOUSE''\n'
     || E'     ORDER BY created_at ASC NULLS LAST LIMIT 1;\n'
     || E'  END IF;\n',
     E'  -- The location the return put the goods back into: process_sales_return\n'
     || E'  -- restores to the tenant''s oldest warehouse, so they leave from there.\n'
     || E'  SELECT id INTO v_location FROM public.inventory_locations\n'
     || E'   WHERE tenant_id = p_tenant_id AND type = ''WAREHOUSE''\n'
     || E'   ORDER BY created_at ASC NULLS LAST LIMIT 1;\n']];
  i int;
BEGIN
  SELECT md5(prosrc), proacl INTO v_md5, v_acl FROM pg_proc WHERE oid = v_sig::regprocedure;
  SELECT v_pairs[j][2] INTO v_want FROM generate_subscripts(v_pairs, 1) j WHERE v_pairs[j][1] = v_md5;
  IF v_want IS NULL THEN
    RAISE EXCEPTION 'reverse_sales_return is not a 20270194 body (md5 %); nothing undone', v_md5;
  END IF;
  v_def := pg_get_functiondef(v_sig::regprocedure);
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_def) - length(replace(v_def, a[i][1], ''))) / length(a[i][1]) <> 1 THEN
      RAISE EXCEPTION 'reverse_sales_return: 20270194 text % not found exactly once', i;
    END IF;
    v_def := replace(v_def, a[i][1], a[i][2]);
  END LOOP;
  EXECUTE v_def;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) <> v_want THEN
    RAISE EXCEPTION 'undo did not give back the expected reverse_sales_return body exactly';
  END IF;
  IF (SELECT proacl FROM pg_proc WHERE oid = v_sig::regprocedure) IS DISTINCT FROM v_acl
     OR NOT (SELECT prosecdef FROM pg_proc WHERE oid = v_sig::regprocedure)
     OR (SELECT count(*) FROM pg_proc WHERE proname = 'reverse_sales_return' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'reverse_sales_return: grants, SECURITY DEFINER or signature count changed';
  END IF;
END $undo$;

NOTIFY pgrst, 'reload schema';
