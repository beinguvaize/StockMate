-- Exact undo of 20270218: puts reconcile_vehicle_route back as it was
-- (reverse text patch; stops if the function is not as 20270218 left it).
SET lock_timeout = '10s';
BEGIN;

DO $m$
DECLARE
  r      record;
  v_src  text;
  v_def  text;
  a_decl constant text := $a$  item             RECORD;
BEGIN$a$;
  n_decl constant text := $a$  item             RECORD;
  v_status         TEXT;   -- 20270218
  v_bad            TEXT;   -- 20270218
BEGIN$a$;
  a_found constant text := $a$  IF v_vehicle_id IS NULL THEN
    RAISE EXCEPTION 'Route % not found for tenant %', p_route_id, v_tenant_id;
  END IF;$a$;
  n_found constant text := $a$  IF v_vehicle_id IS NULL THEN
    RAISE EXCEPTION 'Route % not found for tenant %', p_route_id, v_tenant_id;
  END IF;

  -- 20270218: a trip is ended once. The row lock makes a second, concurrent
  -- call wait and then see RECONCILED.
  SELECT status INTO v_status FROM public.routes
   WHERE id = p_route_id AND tenant_id = v_tenant_id
   FOR UPDATE;
  IF upper(btrim(COALESCE(v_status, ''))) = 'RECONCILED' THEN
    RAISE EXCEPTION 'This trip is already ended (route %). It cannot be ended again.', p_route_id
      USING ERRCODE = 'P0001';
  END IF;$a$;
  a_move constant text := $a$  IF v_vehicle_loc_id IS NOT NULL
     AND v_warehouse_loc IS NOT NULL
     AND jsonb_array_length(p_returned_stock) > 0
  THEN$a$;
  n_move constant text := $a$  -- 20270218: a return cannot be more than the van holds for that item.
  IF v_vehicle_loc_id IS NOT NULL
     AND v_warehouse_loc IS NOT NULL
     AND jsonb_array_length(p_returned_stock) > 0
  THEN
    SELECT string_agg(format('%s (returning %s, the van has %s)',
                             COALESCE(p.name, x.pid), x.q, COALESCE(b.quantity, 0)), '; ' ORDER BY x.pid)
      INTO v_bad
      FROM (SELECT s."productId" AS pid, sum(s.quantity) AS q
              FROM jsonb_to_recordset(p_returned_stock) AS s("productId" TEXT, quantity NUMERIC)
             WHERE s.quantity > 0
             GROUP BY s."productId") x
      LEFT JOIN public.inventory_balances b
             ON b.product_id = x.pid AND b.location_id = v_vehicle_loc_id AND b.deleted_at IS NULL
      LEFT JOIN public.products p
             ON p.id = x.pid AND p.tenant_id = v_tenant_id
     WHERE x.q > COALESCE(b.quantity, 0);
    IF v_bad IS NOT NULL THEN
      RAISE EXCEPTION 'More is being returned than the van holds: %', v_bad
        USING ERRCODE = 'P0001';
    END IF;
  END IF;

  IF v_vehicle_loc_id IS NOT NULL
     AND v_warehouse_loc IS NOT NULL
     AND jsonb_array_length(p_returned_stock) > 0
  THEN$a$;
BEGIN
  SELECT p.oid, p.prosrc INTO r FROM pg_proc p
   WHERE p.oid = 'public.reconcile_vehicle_route(text,numeric,jsonb,numeric,uuid)'::regprocedure;
  IF position('-- 20270218' in r.prosrc) = 0 THEN RETURN; END IF;  -- already undone
  v_src := r.prosrc;
  IF (length(v_src) - length(replace(v_src, n_decl, ''))) / length(n_decl) <> 1
     OR (length(v_src) - length(replace(v_src, n_found, ''))) / length(n_found) <> 1
     OR (length(v_src) - length(replace(v_src, n_move, ''))) / length(n_move) <> 1 THEN
    RAISE EXCEPTION '20270218 undo: reconcile_vehicle_route is not as 20270218 left it; not changed';
  END IF;
  v_src := replace(replace(replace(v_src, n_move, a_move), n_found, a_found), n_decl, a_decl);
  v_def := pg_get_functiondef(r.oid);
  IF (length(v_def) - length(replace(v_def, r.prosrc, ''))) / length(r.prosrc) <> 1 THEN
    RAISE EXCEPTION '20270218: body not found exactly once in its definition';
  END IF;
  EXECUTE replace(v_def, r.prosrc, v_src);
END
$m$;


COMMIT;
