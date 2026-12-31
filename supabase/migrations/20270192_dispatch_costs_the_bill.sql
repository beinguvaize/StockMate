-- ============================================================================
-- A delivery bill is costed when it is dispatched
-- ============================================================================
--
-- The fault: a bill saved as Delivery (process_sale p_delivery_method
-- 'DELIVERY' -> fulfillment_status 'PENDING_DISPATCH') skips, by design, the
-- whole stock block of process_sale, because the goods leave at dispatch.
-- dispatch_sale then moved the stock but never took the batches and never
-- wrote sales."totalCogs": a delivery bill had no cost of goods, ever, and its
-- sale journal no COGS / Inventory lines. It also took the stock from the
-- shop's oldest warehouse instead of the place the bill was saved against.
--
-- This migration changes four functions. process_sale is NOT touched (its
-- body, md5 3620f957..., is the same before and after; the cost rule stays
-- where it is).
--
-- 1. dispatch_sale(text, uuid)
--    * Locks the bill row (FOR UPDATE) before reading its status.
--    * Resend: a bill already DISPATCHED returns quietly (was an error), so a
--      double tap or a retry after a dropped connection changes nothing.
--    * A voided or deleted bill is refused (HINT BILL_IS_VOIDED).
--    * Stock leaves sales.location_id (the place process_sale saved it
--      against); the oldest warehouse only when the bill has none, as before.
--    * The batches are taken and the bill is costed with process_sale's OWN
--      loop, copied line for line (open batches, earliest expiry, then oldest
--      received, then created; the product's costPrice for the units no batch
--      covers; costPrice is not written). It is not consume_fifo: that one
--      orders by received date only and falls back to the newest batch's
--      cost, so it is a different rule.
--    * One UPDATE writes fulfillment_status = 'DISPATCHED' and "totalCogs".
--      trg_gl_sales reposts the sale journal whenever "totalCogs" changes
--      (gl_post_sales), so the journal gains the same 5000 Dr / 1200 Cr lines
--      a FULFILLED bill gets, in the same single SALE journal, dated by the
--      bill's own date (gl_txn_date(sales.date)) -- the existing posting rule.
--      The cost is the batches' cost at the time of dispatch.
--    * Every unit on the bill is taken and costed, including units a return
--      recorded BEFORE dispatch. Such a return (possible only until
--      20270193) already put its units back on the shelf and took its cost
--      off COGS; taking only the unreturned units here would count the
--      return twice (stock and COGS both). From 20270193 on, no return can
--      be recorded before dispatch.
--    * products.stock: still derived from inventory_balances by its trigger.
--    * app.restoring: dispatch_sale is a user action, never part of a
--      restore; the triggers it fires already stand aside during one.
--
-- 2. edit_sale: a DISPATCHED bill is edited like a FULFILLED one (its stock
--    and batches are put back and taken again for the new lines, and
--    "totalCogs" rewritten). Before, editing a dispatched bill moved nothing,
--    which now would leave its batches and cost on the old lines.
--
-- 3. void_sale: a bill still PENDING_DISPATCH gives back no stock (none was
--    taken); before, voiding it added every unit to the shelf. A DISPATCHED
--    bill gives back its batches and stock like a FULFILLED one (unchanged
--    code: it already reads sale_batch_consumption and sales.location_id).
--
-- 4. unvoid_sale: the mirror. PENDING_DISPATCH takes no stock; DISPATCHED
--    takes the batches again and is costed, like FULFILLED.
--
-- Production on 14 Dec 2026: 0 DISPATCHED bills, 0 voided PENDING_DISPATCH
-- bills, 1 PENDING_DISPATCH bill (a demo shop). So 2-4 change nothing for any
-- existing row; they keep the new costed bills consistent.
--
-- Same signatures, CREATE OR REPLACE: no new overload; owner, grants,
-- SECURITY DEFINER, volatility and settings checked unchanged below.
-- Each body is md5-guarded against production's. No table, column or
-- trigger is added.
-- ============================================================================

-- ── 1. dispatch_sale ────────────────────────────────────────────────────────
DO $patch$
DECLARE
  v_sig   text := 'public.dispatch_sale(text,uuid)';
  v_acl   aclitem[];
  v_owner oid;
  v_vol   "char";
  v_conf  text[];
BEGIN
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'dispatch_sale' AND pronamespace = 'public'::regnamespace) <> 1
     OR to_regprocedure(v_sig) IS NULL THEN
    RAISE EXCEPTION 'dispatch_sale is not the one 2-parameter function: resolve that first';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) <> '16b6b6576abaf6f27c837ba30ac60393' THEN
    RAISE EXCEPTION 'dispatch_sale is not production''s body; re-anchor 20270192';
  END IF;
  SELECT proowner, proacl, provolatile, proconfig INTO v_owner, v_acl, v_vol, v_conf
    FROM pg_proc WHERE oid = v_sig::regprocedure;

  EXECUTE $def$
CREATE OR REPLACE FUNCTION public.dispatch_sale(p_sale_id text, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
-- dispatch_costs_the_bill (20270192)
DECLARE
  v_sale           RECORD;
  item             RECORD;
  v_source_location UUID;
  v_remaining      NUMERIC;
  v_batch          RECORD;
  v_take           NUMERIC;
  v_total_cogs     NUMERIC := 0;
BEGIN
  SELECT * INTO v_sale FROM public.sales WHERE id = p_sale_id LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Sale not found: %', p_sale_id;
  END IF;

  -- Only someone in the sale's shop (or a global admin) moves its stock.
  -- IS DISTINCT FROM: a caller with no shop (NULL) is refused too.
  IF NOT COALESCE(v_sale.tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = '42501';
  END IF;

  -- The bill row is locked, then read again: two dispatches at once take
  -- turns, and the second sees DISPATCHED.
  SELECT * INTO v_sale FROM public.sales
   WHERE id = p_sale_id AND tenant_id = v_sale.tenant_id
   FOR UPDATE;

  -- A resend of a dispatch that went through: nothing left to do.
  IF v_sale.fulfillment_status = 'DISPATCHED' THEN
    RETURN;
  END IF;

  IF v_sale.voided_at IS NOT NULL OR v_sale.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION USING
      MESSAGE = 'This bill is voided, so it cannot be dispatched.',
      HINT    = 'BILL_IS_VOIDED', ERRCODE = '23514';
  END IF;

  IF v_sale.fulfillment_status IS DISTINCT FROM 'PENDING_DISPATCH' THEN
    RAISE EXCEPTION 'Sale % is not pending dispatch (status: %)', p_sale_id, v_sale.fulfillment_status;
  END IF;

  -- The place the bill was saved against (process_sale stores it); the
  -- oldest warehouse only for a bill saved without one, as before.
  v_source_location := v_sale.location_id;
  IF v_source_location IS NULL THEN
    SELECT id INTO v_source_location
    FROM public.inventory_locations
    WHERE tenant_id = v_sale.tenant_id AND type = 'WAREHOUSE'
    ORDER BY created_at ASC NULLS LAST LIMIT 1;
  END IF;

  FOR item IN SELECT * FROM jsonb_to_recordset(v_sale.items) AS x(id TEXT, quantity NUMERIC, name TEXT) LOOP
    INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
    VALUES (v_source_location, item.id, 0, v_sale.tenant_id)
    ON CONFLICT (location_id, product_id, tenant_id) DO NOTHING;

    UPDATE public.inventory_balances
    SET quantity = GREATEST(0, quantity - item.quantity), updated_at = NOW()
    WHERE location_id = v_source_location AND product_id = item.id AND tenant_id = v_sale.tenant_id;

    -- products.stock is derived from inventory_balances by trg_sync_product_stock; a second writer here double-counted the movement.

    INSERT INTO public.movement_log (id, date, product_id, product_name, type, quantity, reason, user_id, tenant_id)
    VALUES (
      gen_random_uuid()::text, to_char(NOW(),'YYYY-MM-DD'), item.id, item.name,
      'OUT', item.quantity, 'Dispatched: ' || p_sale_id, p_user_id, v_sale.tenant_id
    );

    -- The cost rule of process_sale, copied line for line (20270192): open
    -- batches, earliest expiry first, then oldest received; the product's
    -- cost price for the units no batch covers. Keep the two in step.
    v_remaining := item.quantity;
    FOR v_batch IN SELECT id, qty_remaining, unit_cost FROM public.product_batches
      WHERE tenant_id = v_sale.tenant_id AND product_id = item.id
        AND deleted_at IS NULL AND qty_remaining > 0
      ORDER BY expiry_date ASC NULLS LAST, received_date ASC NULLS LAST, created_at ASC
    LOOP
      EXIT WHEN v_remaining <= 0;
      v_take := LEAST(v_batch.qty_remaining, v_remaining);
      v_total_cogs := v_total_cogs + v_take * COALESCE(v_batch.unit_cost, 0);
      INSERT INTO public.sale_batch_consumption (id, tenant_id, sale_id, product_id, batch_id, qty_taken, unit_cost)
      VALUES (gen_random_uuid(), v_sale.tenant_id, p_sale_id, item.id, v_batch.id, v_take, v_batch.unit_cost);
      UPDATE public.product_batches SET qty_remaining = qty_remaining - v_take, updated_at = NOW()
        WHERE id = v_batch.id;
      v_remaining := v_remaining - v_take;
    END LOOP;

    IF v_remaining > 0 THEN
      v_total_cogs := v_total_cogs + v_remaining *
        COALESCE((SELECT "costPrice" FROM public.products
                  WHERE id = item.id AND tenant_id = v_sale.tenant_id), 0);
    END IF;
  END LOOP;

  -- One write: trg_gl_sales reposts the sale journal with its cost lines.
  UPDATE public.sales
     SET fulfillment_status = 'DISPATCHED',
         "totalCogs"        = v_total_cogs
   WHERE id = p_sale_id AND tenant_id = v_sale.tenant_id;
END;
$function$
$def$;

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
END $patch$;

-- ── 2-4. edit_sale, void_sale, unvoid_sale: anchored patches ────────────────
DO $patch$
DECLARE
  r       record;
  v_def   text;
  v_acl   aclitem[];
  v_owner oid;
  v_vol   "char";
  v_conf  text[];
  v_sec   boolean;
  i       int;
  a       text[][];
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      (1, 'edit_sale',   'public.edit_sale(text,jsonb,numeric,text,text,numeric,text,text,uuid,uuid,boolean,numeric)', '7ef75e4d7d171992a32dc1eddf43c236'),
      (2, 'void_sale',   'public.void_sale(text,text,uuid)',     'fae5669fca039ef1d0445bc4a0d92c09'),
      (3, 'unvoid_sale', 'public.unvoid_sale(text,numeric,uuid)', '54de04332e7d49ed9226b2d061587592')
    ) AS f(n, fname, sig, want_md5)
    ORDER BY n
  LOOP
    IF (SELECT count(*) FROM pg_proc WHERE proname = r.fname AND pronamespace = 'public'::regnamespace) <> 1
       OR to_regprocedure(r.sig) IS NULL THEN
      RAISE EXCEPTION '% is not one function with the expected signature', r.fname;
    END IF;
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = r.sig::regprocedure) <> r.want_md5 THEN
      RAISE EXCEPTION '% is not production''s body; re-anchor 20270192', r.fname;
    END IF;
    SELECT proowner, proacl, provolatile, proconfig, prosecdef INTO v_owner, v_acl, v_vol, v_conf, v_sec
      FROM pg_proc WHERE oid = r.sig::regprocedure;
    v_def := pg_get_functiondef(r.sig::regprocedure);

    IF r.n = 1 THEN
      -- edit_sale: the anchor is there twice (put back, take again); both change.
      a := ARRAY[[E'  IF COALESCE(v_sale.fulfillment_status, ''FULFILLED'') = ''FULFILLED'' THEN\n',
                  E'  -- dispatch_costs_the_bill (20270192): a dispatched bill has its batches and cost too.\n'
                  || E'  IF COALESCE(v_sale.fulfillment_status, ''FULFILLED'') IN (''FULFILLED'', ''DISPATCHED'') THEN\n',
                  '2']];
    ELSIF r.n = 2 THEN
      a := ARRAY[[E'    v_back := item.qty - v_ret_here;\n    CONTINUE WHEN v_ret_here > 0 AND v_back <= 0;\n\n    -- A line whose product no longer exists',
                  E'    v_back := item.qty - v_ret_here;\n    CONTINUE WHEN v_ret_here > 0 AND v_back <= 0;\n'
                  || E'    -- dispatch_costs_the_bill (20270192): a bill not dispatched yet never\n'
                  || E'    -- took its stock, so voiding it gives none back.\n'
                  || E'    CONTINUE WHEN v_sale.fulfillment_status = ''PENDING_DISPATCH'';\n'
                  || E'\n    -- A line whose product no longer exists',
                  '1']];
    ELSE
      a := ARRAY[[E'  v_fulfilled := COALESCE(v_sale.fulfillment_status, ''FULFILLED'') = ''FULFILLED'';\n',
                  E'  -- dispatch_costs_the_bill (20270192): a dispatched bill is taken again\n'
                  || E'  -- with its batches and cost, like a fulfilled one.\n'
                  || E'  v_fulfilled := COALESCE(v_sale.fulfillment_status, ''FULFILLED'') IN (''FULFILLED'', ''DISPATCHED'');\n',
                  '1'],
                 [E'    v_back := item.qty - v_ret_here;\n    CONTINUE WHEN v_ret_here > 0 AND v_back <= 0;\n\n    IF v_location IS NOT NULL AND item.pid IS NOT NULL THEN',
                  E'    v_back := item.qty - v_ret_here;\n    CONTINUE WHEN v_ret_here > 0 AND v_back <= 0;\n'
                  || E'    -- dispatch_costs_the_bill (20270192): a bill not dispatched yet takes\n'
                  || E'    -- no stock (void_sale gave none back).\n'
                  || E'    CONTINUE WHEN v_sale.fulfillment_status = ''PENDING_DISPATCH'';\n'
                  || E'\n    IF v_location IS NOT NULL AND item.pid IS NOT NULL THEN',
                  '1']];
    END IF;

    FOR i IN 1 .. array_length(a, 1) LOOP
      IF (length(v_def) - length(replace(v_def, a[i][1], ''))) / length(a[i][1]) <> a[i][3]::int THEN
        RAISE EXCEPTION '% anchor % not found exactly % time(s)', r.fname, i, a[i][3];
      END IF;
      v_def := replace(v_def, a[i][1], a[i][2]);
    END LOOP;

    EXECUTE v_def;

    IF (SELECT count(*) FROM pg_proc WHERE proname = r.fname AND pronamespace = 'public'::regnamespace) <> 1 THEN
      RAISE EXCEPTION '%: a second signature appeared', r.fname;
    END IF;
    IF (SELECT ROW(proowner, provolatile, prosecdef, proconfig::text COLLATE "C") FROM pg_proc WHERE oid = r.sig::regprocedure)
       IS DISTINCT FROM ROW(v_owner, v_vol, v_sec, v_conf::text COLLATE "C") THEN
      RAISE EXCEPTION '%: owner, volatility, SECURITY DEFINER or settings changed', r.fname;
    END IF;
    IF (SELECT array_agg(x::text ORDER BY x::text) FROM pg_proc p, unnest(p.proacl) x WHERE p.oid = r.sig::regprocedure)
       IS DISTINCT FROM (SELECT array_agg(x::text ORDER BY x::text) FROM unnest(v_acl) x) THEN
      RAISE EXCEPTION '% grants changed', r.fname;
    END IF;
    IF (SELECT prosrc FROM pg_proc WHERE oid = r.sig::regprocedure) NOT LIKE '%dispatch_costs_the_bill (20270192)%' THEN
      RAISE EXCEPTION '%: the patch did not land', r.fname;
    END IF;
  END LOOP;
END $patch$;

NOTIFY pgrst, 'reload schema';
