-- ==============================================================
-- reconcile_vehicle_route: end a trip once, return only what the van holds
-- ==============================================================
-- Live fault (Tester, 17 Dec 2026): an already RECONCILED route could be
-- reconciled again, and a return was not checked against the van, so 50
-- units "returned" from an empty van added 50 to the warehouse from nothing
-- (the van side clamps at 0), repeatable, and actual_cash was overwritten
-- each time.
--
-- Two checks are added; nothing else in the function changes:
--   1. the route row is locked (FOR UPDATE) and a route that is already
--      RECONCILED is refused with a clear message;
--   2. before any stock moves, each returned product (quantities for the
--      same product added up) must be <= the van's balance for it; if not,
--      the call is refused with a message naming the item. No silent clamp.
--
-- Applied as a text patch on the LIVE body: each anchor must appear exactly
-- once, or the migration stops and changes nothing. Undo:
-- supabase/tests/route_reconcile_once_undo.sql (the reverse patch).
-- Signature and grants are unchanged (no new overload).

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
  IF position('-- 20270218' in r.prosrc) > 0 THEN RETURN; END IF;  -- already applied
  v_src := r.prosrc;
  IF (length(v_src) - length(replace(v_src, a_decl, ''))) / length(a_decl) <> 1
     OR (length(v_src) - length(replace(v_src, a_found, ''))) / length(a_found) <> 1
     OR (length(v_src) - length(replace(v_src, a_move, ''))) / length(a_move) <> 1 THEN
    RAISE EXCEPTION '20270218: reconcile_vehicle_route is not as expected; not changed';
  END IF;
  v_src := replace(replace(replace(v_src, a_decl, n_decl), a_found, n_found), a_move, n_move);
  v_def := pg_get_functiondef(r.oid);
  IF (length(v_def) - length(replace(v_def, r.prosrc, ''))) / length(r.prosrc) <> 1 THEN
    RAISE EXCEPTION '20270218: body not found exactly once in its definition';
  END IF;
  EXECUTE replace(v_def, r.prosrc, v_src);
END
$m$;

COMMIT;
