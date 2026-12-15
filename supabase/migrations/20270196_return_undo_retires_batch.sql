-- ============================================================================
-- Undo of a return takes back the batch the return minted
-- ============================================================================
--
-- The fault: a returned unit that has no batch to go back to (the bill
-- drew it at costPrice, or its consumption row is gone) is added by
-- process_sales_return through adjust_inventory_atomic(..., consume => true).
-- That function, when it can price the units (resolve_adjustment_cost: the
-- last supplier-bill cost, LAST_KNOWN, else the product's costPrice,
-- ESTIMATED), MINTS an ADJUSTMENT batch for them and re-averages costPrice
-- (recompute_product_cost). reverse_sales_return then took the units back
-- off the shelf (inventory_balances, movement_log OUT: that part was right)
-- but never touched the minted batch. After an undo the batch stayed with its
-- full quantity: batch stock with no shelf stock behind it, drawn by the next
-- sales (FIFO, at its cost) and averaged into costPrice.
--
-- The fix:
--   process_sales_return records the batch it minted, per line, on the
--   return: sales_returns.added_batches (new, nullable jsonb:
--   [{batch_id, product_id, qty}], '[]' when nothing was minted). The batch is
--   found right after adjust_inventory_atomic by what that call wrote, in
--   this transaction: same shop and product, origin ADJUSTMENT,
--   created_at = now() (the transaction's time), qty_received = the units,
--   note = the reason passed, and not already claimed by this or another
--   return (so several returns replayed in one transaction each get their
--   own). Nothing about stock or cost changes here.
--
--   reverse_sales_return takes the recorded units off that batch (never below
--   0, as it already does for batch restores) and, when the batch is then
--   empty and no sale ever drew from it, retires it (deleted_at). Then
--   recompute_product_cost (the one writer of costPrice) re-averages the
--   products touched.
--
--   A return recorded BEFORE this migration has added_batches NULL. Its batch
--   is touched only when it is proven to be that return's: same shop, origin
--   ADJUSTMENT, the return's exact reason text ('Sales return: <bill or
--   return id> (no original cost on record)'), created in the same
--   transaction as the return (created_at equal; and no other return of the
--   shop has that created_at), never drawn from (qty_remaining = qty_received,
--   no sale_batch_consumption row), and no larger than what the return
--   brought back of that product. Such a batch is retired whole. Anything
--   else is left exactly as it is.
--
-- What it does NOT do: it does not write costPrice itself. If the retired
-- batch was the product's only open batch, recompute_product_cost leaves
-- costPrice as it is (it only writes when an open batch exists), so the
-- value the minting set stays. The cost rule (FIFO order, costPrice fallback,
-- sales."totalCogs") is unchanged; what changes is that later sales no longer
-- draw the phantom batch: they draw the real batches, or costPrice.
--
-- Same signatures, CREATE OR REPLACE: no new overload; owner, grants,
-- SECURITY DEFINER, volatility and settings checked unchanged below. md5
-- guard on the live body: production's, or with 20270194 applied first (the
-- two touch different text). No row is changed by applying this.
-- ============================================================================

ALTER TABLE public.sales_returns ADD COLUMN IF NOT EXISTS added_batches jsonb;
COMMENT ON COLUMN public.sales_returns.added_batches IS
  'Batches this return minted through adjust_inventory_atomic, [{batch_id, product_id, qty}] (20270196); reverse_sales_return retires them. NULL: recorded before 20270196.';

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
  v_ok    text[][] := ARRAY[
    ['c3fa7059c12a44e50b53e8c49e132f56', '0be000b66fafd1b68657adcbb70a3efe'],      -- production (20270193)
    ['1ea61daea8c128ac0ca564d1851ad7b0', 'f04ca96f967e1866d1f00e9102e33b90']];                          -- 20270194 applied first
  v_want  text;
  a text[][] := ARRAY[
    [E'  v_ql          RECORD;\nBEGIN\n',
     E'  v_ql          RECORD;\n  v_added       JSONB := ''[]''::jsonb;\n  v_new_batch   UUID;\nBEGIN\n'],
    [E'        ''system'', p_tenant_id, NULL, p_id, ''SALES_RETURN'', true, NULL);\n    END IF;\n  END LOOP;\n',
     E'        ''system'', p_tenant_id, NULL, p_id, ''SALES_RETURN'', true, NULL);\n'
     || E'      -- return_undo_retires_batch (20270196): when it can price the units,\n'
     || E'      -- adjust_inventory_atomic mints an ADJUSTMENT batch for them, in this\n'
     || E'      -- transaction, with this reason. Record which one, so an undo of this\n'
     || E'      -- return retires exactly that batch.\n'
     || E'      SELECT b.id INTO v_new_batch\n'
     || E'        FROM public.product_batches b\n'
     || E'       WHERE b.tenant_id = p_tenant_id AND b.product_id = v_pid\n'
     || E'         AND b.origin = ''ADJUSTMENT'' AND b.created_at = now()\n'
     || E'         AND b.qty_received = v_left AND b.deleted_at IS NULL\n'
     || E'         AND b.note = ''Sales return: '' || COALESCE(p_sale_id, p_id) || '' (no original cost on record)''\n'
     || E'         AND NOT v_added @> jsonb_build_array(jsonb_build_object(''batch_id'', b.id))\n'
     || E'         AND NOT EXISTS (SELECT 1 FROM public.sales_returns r\n'
     || E'                          WHERE r.tenant_id = p_tenant_id\n'
     || E'                            AND r.added_batches @> jsonb_build_array(jsonb_build_object(''batch_id'', b.id)))\n'
     || E'       ORDER BY b.id LIMIT 1;\n'
     || E'      IF v_new_batch IS NOT NULL THEN\n'
     || E'        v_added := v_added || jsonb_build_object(''batch_id'', v_new_batch, ''product_id'', v_pid, ''qty'', v_left);\n'
     || E'      END IF;\n'
     || E'    END IF;\n  END LOOP;\n'],
    [E'SET batch_restores = v_restores, ',
     E'SET batch_restores = v_restores, added_batches = v_added, ']];
  i int;
BEGIN
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace) <> 1
     OR to_regprocedure(v_sig) IS NULL THEN
    RAISE EXCEPTION 'process_sales_return is not the one 12-parameter function: resolve that first';
  END IF;
  SELECT md5(prosrc), proowner, proacl, provolatile, proconfig INTO v_md5, v_owner, v_acl, v_vol, v_conf
    FROM pg_proc WHERE oid = v_sig::regprocedure;
  IF v_md5 IN (SELECT v_ok[j][2] FROM generate_subscripts(v_ok, 1) j) THEN
    RAISE EXCEPTION 'process_sales_return already records minted batches (20270196)';
  END IF;
  SELECT v_ok[j][2] INTO v_want FROM generate_subscripts(v_ok, 1) j WHERE v_ok[j][1] = v_md5;
  IF v_want IS NULL THEN
    RAISE EXCEPTION 'process_sales_return is not production''s body (md5 %); re-anchor 20270196', v_md5;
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
    ['09cfed4662f69ae59fea1e1e7714fb45', 'aedf386bc637dfdf66d754459d226b4c'],      -- production
    ['69eda90fd1ea6968072465d09f7cfaa6', 'f810baeac8c50f1b6851215492699b53']];                          -- 20270194 applied first
  v_want  text;
  a text[][] := ARRAY[
    [E'  v_location UUID;\nBEGIN\n',
     E'  v_location UUID;\n  v_pids     TEXT[] := ARRAY[]::text[];\nBEGIN\n'],
    [E'\n  IF v_ret.sale_id IS NOT NULL AND COALESCE(v_ret.cost_reversed, 0) > 0 THEN\n',
     E'\n  -- return_undo_retires_batch (20270196): units the return could not put\n'
     || E'  -- back on a batch went in through adjust_inventory_atomic, which minted\n'
     || E'  -- an ADJUSTMENT batch for them. Take those units off that batch again\n'
     || E'  -- (never below 0, like the restores above); a batch now empty that no\n'
     || E'  -- sale ever drew from is retired. From 20270196 the return records the\n'
     || E'  -- batch (added_batches). A return recorded before has none: only a batch\n'
     || E'  -- proven to be its own is retired -- same shop, ADJUSTMENT, this return''s\n'
     || E'  -- reason text, created in the same transaction as the return (and no\n'
     || E'  -- other return of the shop shares that time), never drawn from, no more\n'
     || E'  -- than the return brought back. Anything else is left as it is.\n'
     || E'  IF v_ret.added_batches IS NOT NULL THEN\n'
     || E'    FOR v_r IN SELECT * FROM jsonb_array_elements(v_ret.added_batches) LOOP\n'
     || E'      v_batch := (v_r->>''batch_id'')::UUID;\n'
     || E'      v_qty   := COALESCE((v_r->>''qty'')::NUMERIC, 0);\n'
     || E'      CONTINUE WHEN v_batch IS NULL OR v_qty <= 0;\n'
     || E'      UPDATE public.product_batches b\n'
     || E'         SET qty_remaining = GREATEST(0, b.qty_remaining - v_qty),\n'
     || E'             deleted_at    = CASE WHEN b.qty_remaining - v_qty <= 0\n'
     || E'                                   AND NOT EXISTS (SELECT 1 FROM public.sale_batch_consumption c\n'
     || E'                                                    WHERE c.batch_id = b.id)\n'
     || E'                                  THEN NOW() END,\n'
     || E'             updated_at    = NOW()\n'
     || E'       WHERE b.id = v_batch AND b.tenant_id = p_tenant_id AND b.deleted_at IS NULL\n'
     || E'      RETURNING b.product_id INTO v_pid;\n'
     || E'      IF FOUND THEN v_pids := v_pids || v_pid; END IF;\n'
     || E'    END LOOP;\n'
     || E'  ELSIF (SELECT count(*) FROM public.sales_returns r\n'
     || E'          WHERE r.tenant_id = p_tenant_id AND r.created_at = v_ret.created_at) = 1 THEN\n'
     || E'    FOR v_pid, v_batch IN\n'
     || E'      SELECT b.product_id, b.id\n'
     || E'        FROM public.product_batches b\n'
     || E'       WHERE b.tenant_id = p_tenant_id AND b.origin = ''ADJUSTMENT''\n'
     || E'         AND b.deleted_at IS NULL AND b.created_at = v_ret.created_at\n'
     || E'         AND b.note = ''Sales return: '' || COALESCE(v_ret.sale_id, v_ret.id) || '' (no original cost on record)''\n'
     || E'         AND b.qty_received > 0 AND b.qty_remaining = b.qty_received\n'
     || E'         AND NOT EXISTS (SELECT 1 FROM public.sale_batch_consumption c WHERE c.batch_id = b.id)\n'
     || E'         AND b.qty_received <= (SELECT COALESCE(sum(si.quantity), 0) FROM public.sales_return_items si\n'
     || E'                                 WHERE si.return_id = v_ret.id AND si.tenant_id = p_tenant_id\n'
     || E'                                   AND si.product_id = b.product_id AND si.deleted_at IS NULL)\n'
     || E'       FOR UPDATE OF b\n'
     || E'    LOOP\n'
     || E'      UPDATE public.product_batches\n'
     || E'         SET qty_remaining = 0, deleted_at = NOW(), updated_at = NOW()\n'
     || E'       WHERE id = v_batch;\n'
     || E'      v_pids := v_pids || v_pid;\n'
     || E'    END LOOP;\n'
     || E'  END IF;\n'
     || E'  FOR v_pid IN SELECT DISTINCT x FROM unnest(v_pids) AS x LOOP\n'
     || E'    PERFORM public.recompute_product_cost(p_tenant_id, v_pid);\n'
     || E'  END LOOP;\n'
     || E'\n  IF v_ret.sale_id IS NOT NULL AND COALESCE(v_ret.cost_reversed, 0) > 0 THEN\n']];
  i int;
BEGIN
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'reverse_sales_return' AND pronamespace = 'public'::regnamespace) <> 1
     OR to_regprocedure(v_sig) IS NULL THEN
    RAISE EXCEPTION 'reverse_sales_return is not the one 2-parameter function: resolve that first';
  END IF;
  SELECT md5(prosrc), proowner, proacl, provolatile, proconfig INTO v_md5, v_owner, v_acl, v_vol, v_conf
    FROM pg_proc WHERE oid = v_sig::regprocedure;
  IF v_md5 IN (SELECT v_ok[j][2] FROM generate_subscripts(v_ok, 1) j) THEN
    RAISE EXCEPTION 'reverse_sales_return already retires minted batches (20270196)';
  END IF;
  SELECT v_ok[j][2] INTO v_want FROM generate_subscripts(v_ok, 1) j WHERE v_ok[j][1] = v_md5;
  IF v_want IS NULL THEN
    RAISE EXCEPTION 'reverse_sales_return is not production''s body (md5 %); re-anchor 20270196', v_md5;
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
