-- ============================================================================
-- A return puts the goods back in the warehouse the bill was sold from
-- ============================================================================
--
-- The fault: process_sales_return put every returned unit into the shop's
-- OLDEST warehouse, whatever warehouse the bill took them from
-- (sales.location_id). The units it could put back on a batch went there by
-- name; the units with no batch to go back to went through
-- adjust_inventory_atomic with no location, which takes "a" warehouse
-- (WHERE type = 'WAREHOUSE' LIMIT 1, no ORDER BY). In a shop with two
-- warehouses the stock of the selling one stayed short and the other gained.
--
-- The rule (process_sales_return):
--   * The goods go back to the bill's own location when it is a live
--     WAREHOUSE of the shop (sales.location_id).
--   * Otherwise -- no bill, a bill with no location, a van (VEHICLE) bill,
--     or a deleted warehouse -- the shop's oldest warehouse, exactly as
--     before. A van bill keeps today's behaviour on purpose: van stock has
--     its own books (vehicle_stock_movements, van EOD), and whether a return
--     of a van bill goes back on the van is an owner decision.
--   * Both parts of a line (batch-restored and no-batch) now go to that one
--     place: adjust_inventory_atomic is given the location instead of NULL.
--   * The place is recorded on the return: sales_returns.restock_location_id
--     (new, nullable uuid, no default, no FK: restore and older backups are
--     unaffected).
--
-- The undo (reverse_sales_return) takes the units from restock_location_id.
-- A return recorded BEFORE this migration has it NULL, and is undone exactly
-- as today: from the oldest warehouse. That is where those returns put the
-- batch-restored units (the code that ran: v_location = oldest warehouse);
-- their no-batch units went to adjust_inventory_atomic's "LIMIT 1"
-- warehouse, which is the same one in a one-warehouse shop and cannot be
-- proven in a shop with several (movement_log has no location). So no old
-- return is stranded or moved by this change: it behaves as it did.
--
-- Batches are not per location: product_batches.warehouse_id exists but no
-- sale, dispatch, return or consume loop reads it (all draw shop-wide), so
-- batch restores are unaffected.
--
-- Same signatures, CREATE OR REPLACE: no new overload; owner, grants,
-- SECURITY DEFINER, volatility and settings checked unchanged below. Patched
-- by anchor, with an md5 guard on the live body: production's current body,
-- or that body with 20270196 already applied (the two touch different text,
-- so either can go first). Stock already in place is not moved. The cost rule
-- is untouched.
-- ============================================================================

ALTER TABLE public.sales_returns ADD COLUMN IF NOT EXISTS restock_location_id uuid;
COMMENT ON COLUMN public.sales_returns.restock_location_id IS
  'Warehouse this return put its stock back into (20270194); reverse_sales_return takes it from here. NULL: recorded before 20270194, put back in the oldest warehouse.';

-- ── process_sales_return ────────────────────────────────────────────────────
DO $patch$
DECLARE
  v_sig   text := 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)';
  v_def   text;
  v_acl   aclitem[];
  v_owner oid;
  v_vol   "char";
  v_conf  text[];
  v_md5   text;
  -- live body -> body this patch must give
  v_ok    text[][] := ARRAY[
    ['c3fa7059c12a44e50b53e8c49e132f56', '1ea61daea8c128ac0ca564d1851ad7b0'],      -- production (20270193)
    ['0be000b66fafd1b68657adcbb70a3efe', 'f04ca96f967e1866d1f00e9102e33b90']];                          -- 20270196 applied first
  v_want  text;
  a text[][] := ARRAY[
    [E'\n  SELECT id INTO v_location FROM public.inventory_locations\n'
     || E'   WHERE tenant_id = p_tenant_id AND type = ''WAREHOUSE''\n'
     || E'   ORDER BY created_at ASC NULLS LAST LIMIT 1;\n\n  -- WITH ORDINALITY',
     E'\n  -- return_restocks_bill_location (20270194): the goods go back to the\n'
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
     || E'  END IF;\n\n  -- WITH ORDINALITY'],
    [E'        v_pid, NULL, v_left,\n',
     E'        v_pid, v_location, v_left,\n'],
    [E'cost_reversed = v_total_back\n   WHERE id = p_id AND tenant_id = p_tenant_id;',
     E'cost_reversed = v_total_back,\n         restock_location_id = v_location\n   WHERE id = p_id AND tenant_id = p_tenant_id;']];
  i int;
BEGIN
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace) <> 1
     OR to_regprocedure(v_sig) IS NULL THEN
    RAISE EXCEPTION 'process_sales_return is not the one 12-parameter function: resolve that first';
  END IF;
  SELECT md5(prosrc), proowner, proacl, provolatile, proconfig INTO v_md5, v_owner, v_acl, v_vol, v_conf
    FROM pg_proc WHERE oid = v_sig::regprocedure;
  IF v_md5 IN (SELECT v_ok[j][2] FROM generate_subscripts(v_ok, 1) j) THEN
    RAISE EXCEPTION 'process_sales_return already restocks the bill''s location (20270194)';
  END IF;
  SELECT v_ok[j][2] INTO v_want FROM generate_subscripts(v_ok, 1) j WHERE v_ok[j][1] = v_md5;
  IF v_want IS NULL THEN
    RAISE EXCEPTION 'process_sales_return is not production''s body (md5 %); re-anchor 20270194', v_md5;
  END IF;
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
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) IS DISTINCT FROM v_want THEN
    RAISE EXCEPTION 'process_sales_return: patched body is not the reviewed one (md5 %)',
      (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure);
  END IF;
END $patch$;

-- ── reverse_sales_return ────────────────────────────────────────────────────
DO $patch$
DECLARE
  v_sig   text := 'public.reverse_sales_return(text,uuid)';
  v_def   text;
  v_acl   aclitem[];
  v_owner oid;
  v_vol   "char";
  v_conf  text[];
  v_md5   text;
  v_ok    text[][] := ARRAY[
    ['09cfed4662f69ae59fea1e1e7714fb45', '69eda90fd1ea6968072465d09f7cfaa6'],      -- production
    ['aedf386bc637dfdf66d754459d226b4c', 'f810baeac8c50f1b6851215492699b53']];                          -- 20270196 applied first
  v_want  text;
  a text[][] := ARRAY[
    [E'  -- The location the return put the goods back into: process_sales_return\n'
     || E'  -- restores to the tenant''s oldest warehouse, so they leave from there.\n'
     || E'  SELECT id INTO v_location FROM public.inventory_locations\n'
     || E'   WHERE tenant_id = p_tenant_id AND type = ''WAREHOUSE''\n'
     || E'   ORDER BY created_at ASC NULLS LAST LIMIT 1;\n',
     E'  -- The location the return put the goods back into. From 20270194 the\n'
     || E'  -- return records it (restock_location_id: the bill''s warehouse, or the\n'
     || E'  -- oldest). A return recorded before that has none: it restored to the\n'
     || E'  -- tenant''s oldest warehouse, so they leave from there, as before.\n'
     || E'  v_location := v_ret.restock_location_id;\n'
     || E'  IF v_location IS NULL THEN\n'
     || E'    SELECT id INTO v_location FROM public.inventory_locations\n'
     || E'     WHERE tenant_id = p_tenant_id AND type = ''WAREHOUSE''\n'
     || E'     ORDER BY created_at ASC NULLS LAST LIMIT 1;\n'
     || E'  END IF;\n']];
  i int;
BEGIN
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'reverse_sales_return' AND pronamespace = 'public'::regnamespace) <> 1
     OR to_regprocedure(v_sig) IS NULL THEN
    RAISE EXCEPTION 'reverse_sales_return is not the one 2-parameter function: resolve that first';
  END IF;
  SELECT md5(prosrc), proowner, proacl, provolatile, proconfig INTO v_md5, v_owner, v_acl, v_vol, v_conf
    FROM pg_proc WHERE oid = v_sig::regprocedure;
  IF v_md5 IN (SELECT v_ok[j][2] FROM generate_subscripts(v_ok, 1) j) THEN
    RAISE EXCEPTION 'reverse_sales_return already reads restock_location_id (20270194)';
  END IF;
  SELECT v_ok[j][2] INTO v_want FROM generate_subscripts(v_ok, 1) j WHERE v_ok[j][1] = v_md5;
  IF v_want IS NULL THEN
    RAISE EXCEPTION 'reverse_sales_return is not production''s body (md5 %); re-anchor 20270194', v_md5;
  END IF;
  v_def := pg_get_functiondef(v_sig::regprocedure);
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_def) - length(replace(v_def, a[i][1], ''))) / length(a[i][1]) <> 1 THEN
      RAISE EXCEPTION 'reverse_sales_return anchor % not found exactly once', i;
    END IF;
    v_def := replace(v_def, a[i][1], a[i][2]);
  END LOOP;

  EXECUTE v_def;

  IF (SELECT count(*) FROM pg_proc WHERE proname = 'reverse_sales_return' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'reverse_sales_return: a second signature appeared';
  END IF;
  IF (SELECT ROW(proowner, provolatile, prosecdef, proconfig) FROM pg_proc WHERE oid = v_sig::regprocedure)
     IS DISTINCT FROM ROW(v_owner, v_vol, true, v_conf) THEN
    RAISE EXCEPTION 'reverse_sales_return: owner, volatility, SECURITY DEFINER or settings changed';
  END IF;
  IF (SELECT array_agg(x::text ORDER BY x::text) FROM pg_proc p, unnest(p.proacl) x WHERE p.oid = v_sig::regprocedure)
     IS DISTINCT FROM (SELECT array_agg(x::text ORDER BY x::text) FROM unnest(v_acl) x) THEN
    RAISE EXCEPTION 'reverse_sales_return grants changed';
  END IF;
  IF has_function_privilege('anon', v_sig::regprocedure, 'EXECUTE')
     OR NOT has_function_privilege('authenticated', v_sig::regprocedure, 'EXECUTE') THEN
    RAISE EXCEPTION 'reverse_sales_return: EXECUTE grants wrong';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) IS DISTINCT FROM v_want THEN
    RAISE EXCEPTION 'reverse_sales_return: patched body is not the reviewed one (md5 %)',
      (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure);
  END IF;
END $patch$;

NOTIFY pgrst, 'reload schema';
