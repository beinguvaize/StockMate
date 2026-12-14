-- ==============================================================
-- Undo 20270192_dispatch_costs_the_bill
-- ==============================================================
-- Puts back production's bodies from before 20270192, byte for byte:
--   dispatch_sale  md5 16b6b6576abaf6f27c837ba30ac60393 (the old body, below)
--   edit_sale      md5 7ef75e4d7d171992a32dc1eddf43c236 (patch lines taken out)
--   void_sale      md5 fae5669fca039ef1d0445bc4a0d92c09
--   unvoid_sale    md5 54de04332e7d49ed9226b2d061587592
-- Each refuses unless the live body is 20270192's and the result is the old
-- one exactly. Same signatures, CREATE OR REPLACE: owner, grants, SECURITY
-- DEFINER, volatility and settings kept (checked). Writes no data.
--
-- Note: bills dispatched while 20270192 was live keep their batch rows and
-- totalCogs; after the undo, editing such a DISPATCHED bill would again move
-- nothing (the old fault). Undo 20270193 first if both are undone (it does
-- not depend on this one, but its refusal is what keeps new bills clean).
-- Run only with the owner's yes.

DO $undo$
DECLARE
  r      record;
  v_def  text;
  v_acl  aclitem[];
  v_cfg  text;
  v_sec  boolean;
  v_vol  "char";
  i      int;
  a      text[][];
BEGIN
  -- ── dispatch_sale ──
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.dispatch_sale(text,uuid)'::regprocedure) <> 'a86ed89a0c1fb85092aeb428738555e8' THEN
    RAISE EXCEPTION 'dispatch_sale is not the 20270192 body; nothing undone';
  END IF;
  SELECT proacl, proconfig::text, prosecdef, provolatile INTO v_acl, v_cfg, v_sec, v_vol
    FROM pg_proc WHERE oid = 'public.dispatch_sale(text,uuid)'::regprocedure;
  EXECUTE $def$
CREATE OR REPLACE FUNCTION public.dispatch_sale(p_sale_id text, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_sale           RECORD;
  item             RECORD;
  v_source_location UUID;
BEGIN
  SELECT * INTO v_sale FROM public.sales WHERE id = p_sale_id LIMIT 1;

  IF v_sale IS NULL THEN
    RAISE EXCEPTION 'Sale not found: %', p_sale_id;
  END IF;

  -- Only someone in the sale's shop (or a global admin) moves its stock.
  -- IS DISTINCT FROM: a caller with no shop (NULL) is refused too.
  IF NOT COALESCE(v_sale.tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = '42501';
  END IF;

  IF v_sale.fulfillment_status != 'PENDING_DISPATCH' THEN
    RAISE EXCEPTION 'Sale % is not pending dispatch (status: %)', p_sale_id, v_sale.fulfillment_status;
  END IF;

  SELECT id INTO v_source_location
  FROM public.inventory_locations
  WHERE tenant_id = v_sale.tenant_id AND type = 'WAREHOUSE'
  ORDER BY created_at ASC NULLS LAST LIMIT 1;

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
  END LOOP;

  UPDATE public.sales SET fulfillment_status = 'DISPATCHED' WHERE id = p_sale_id;
END;
$function$
$def$;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.dispatch_sale(text,uuid)'::regprocedure) <> '16b6b6576abaf6f27c837ba30ac60393' THEN
    RAISE EXCEPTION 'dispatch_sale undo did not give back the old body exactly';
  END IF;
  IF (SELECT proacl FROM pg_proc WHERE oid = 'public.dispatch_sale(text,uuid)'::regprocedure) IS DISTINCT FROM v_acl
     OR (SELECT proconfig::text COLLATE "C" FROM pg_proc WHERE oid = 'public.dispatch_sale(text,uuid)'::regprocedure) IS DISTINCT FROM v_cfg COLLATE "C"
     OR (SELECT prosecdef FROM pg_proc WHERE oid = 'public.dispatch_sale(text,uuid)'::regprocedure) IS DISTINCT FROM v_sec
     OR (SELECT provolatile FROM pg_proc WHERE oid = 'public.dispatch_sale(text,uuid)'::regprocedure) IS DISTINCT FROM v_vol
     OR (SELECT count(*) FROM pg_proc WHERE proname = 'dispatch_sale' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'dispatch_sale: grants, settings, SECURITY DEFINER, volatility or signature count changed';
  END IF;

  -- ── edit_sale, void_sale, unvoid_sale: the patch lines taken out again ──
  FOR r IN
    SELECT * FROM (VALUES
      (1, 'edit_sale',   'public.edit_sale(text,jsonb,numeric,text,text,numeric,text,text,uuid,uuid,boolean,numeric)', 'b771b462de04c1cc5a77836f500799f8', '7ef75e4d7d171992a32dc1eddf43c236'),
      (2, 'void_sale',   'public.void_sale(text,text,uuid)',      '6493f0a759db5005d7aa8da444c21296', 'fae5669fca039ef1d0445bc4a0d92c09'),
      (3, 'unvoid_sale', 'public.unvoid_sale(text,numeric,uuid)', 'bc595af2d54eba0b6845591b598b6389', '54de04332e7d49ed9226b2d061587592')
    ) AS f(n, fname, sig, now_md5, old_md5)
    ORDER BY n
  LOOP
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = r.sig::regprocedure) <> r.now_md5 THEN
      RAISE EXCEPTION '% is not the 20270192 body; nothing undone', r.fname;
    END IF;
    SELECT proacl, proconfig::text, prosecdef, provolatile INTO v_acl, v_cfg, v_sec, v_vol
      FROM pg_proc WHERE oid = r.sig::regprocedure;
    v_def := pg_get_functiondef(r.sig::regprocedure);
    IF r.n = 1 THEN
      a := ARRAY[[E'  -- dispatch_costs_the_bill (20270192): a dispatched bill has its batches and cost too.\n'
                  || E'  IF COALESCE(v_sale.fulfillment_status, ''FULFILLED'') IN (''FULFILLED'', ''DISPATCHED'') THEN\n',
                  E'  IF COALESCE(v_sale.fulfillment_status, ''FULFILLED'') = ''FULFILLED'' THEN\n', '2']];
    ELSIF r.n = 2 THEN
      a := ARRAY[[E'    -- dispatch_costs_the_bill (20270192): a bill not dispatched yet never\n'
                  || E'    -- took its stock, so voiding it gives none back.\n'
                  || E'    CONTINUE WHEN v_sale.fulfillment_status = ''PENDING_DISPATCH'';\n', '', '1']];
    ELSE
      a := ARRAY[[E'  -- dispatch_costs_the_bill (20270192): a dispatched bill is taken again\n'
                  || E'  -- with its batches and cost, like a fulfilled one.\n'
                  || E'  v_fulfilled := COALESCE(v_sale.fulfillment_status, ''FULFILLED'') IN (''FULFILLED'', ''DISPATCHED'');\n',
                  E'  v_fulfilled := COALESCE(v_sale.fulfillment_status, ''FULFILLED'') = ''FULFILLED'';\n', '1'],
                 [E'    -- dispatch_costs_the_bill (20270192): a bill not dispatched yet takes\n'
                  || E'    -- no stock (void_sale gave none back).\n'
                  || E'    CONTINUE WHEN v_sale.fulfillment_status = ''PENDING_DISPATCH'';\n', '', '1']];
    END IF;
    FOR i IN 1 .. array_length(a, 1) LOOP
      IF (length(v_def) - length(replace(v_def, a[i][1], ''))) / length(a[i][1]) <> a[i][3]::int THEN
        RAISE EXCEPTION '% undo anchor % not found % time(s)', r.fname, i, a[i][3];
      END IF;
      v_def := replace(v_def, a[i][1], a[i][2]);
    END LOOP;
    EXECUTE v_def;
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = r.sig::regprocedure) <> r.old_md5 THEN
      RAISE EXCEPTION '% undo did not give back the old body exactly', r.fname;
    END IF;
    IF (SELECT proacl FROM pg_proc WHERE oid = r.sig::regprocedure) IS DISTINCT FROM v_acl
       OR (SELECT proconfig::text COLLATE "C" FROM pg_proc WHERE oid = r.sig::regprocedure) IS DISTINCT FROM v_cfg COLLATE "C"
       OR (SELECT prosecdef FROM pg_proc WHERE oid = r.sig::regprocedure) IS DISTINCT FROM v_sec
       OR (SELECT provolatile FROM pg_proc WHERE oid = r.sig::regprocedure) IS DISTINCT FROM v_vol
       OR (SELECT count(*) FROM pg_proc WHERE proname = r.fname AND pronamespace = 'public'::regnamespace) <> 1 THEN
      RAISE EXCEPTION '%: grants, settings, SECURITY DEFINER, volatility or signature count changed', r.fname;
    END IF;
  END LOOP;
END $undo$;

NOTIFY pgrst, 'reload schema';
