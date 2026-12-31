-- ==============================================================
-- UNDO 20270221: reconcile_vehicle_route back to the 20270218 body
-- ==============================================================
-- Exact reverse of the two anchored inserts; leaves 20270218 in place.

SET lock_timeout = '10s';
BEGIN;

DO $m$
DECLARE
  r      record;
  v_src  text;
  v_def  text;
  a_done constant text := $a$  IF upper(btrim(COALESCE(v_status, ''))) = 'RECONCILED' THEN
    RAISE EXCEPTION 'This trip is already ended (route %). It cannot be ended again.', p_route_id
      USING ERRCODE = 'P0001';
  END IF;$a$;
  n_done constant text := $a$  IF upper(btrim(COALESCE(v_status, ''))) = 'RECONCILED' THEN
    RAISE EXCEPTION 'This trip is already ended (route %). It cannot be ended again.', p_route_id
      USING ERRCODE = 'P0001';
  END IF;
  -- 20270221: a cancelled trip is not ended.
  IF upper(btrim(COALESCE(v_status, ''))) IN ('CANCELLED', 'CANCELED') THEN
    RAISE EXCEPTION 'This trip was cancelled (route %). A cancelled trip cannot be ended.', p_route_id
      USING ERRCODE = 'P0001';
  END IF;$a$;
  a_nf constant text := $a$    RAISE EXCEPTION 'Route % not found for tenant %', p_route_id, v_tenant_id;$a$;
  n_nf constant text := $a$    RAISE EXCEPTION 'Route % not found.', p_route_id   -- 20270221: no tenant id in the message
      USING ERRCODE = 'P0001';$a$;
  a_cap constant text := $a$  -- 20270218: a return cannot be more than the van holds for that item.
$a$;
  n_cap constant text := $a$  -- 20270221: every returned line names its item.
  IF EXISTS (SELECT 1
               FROM jsonb_to_recordset(COALESCE(p_returned_stock, '[]'::jsonb)) AS s("productId" TEXT, quantity NUMERIC)
              WHERE NULLIF(btrim(s."productId"), '') IS NULL) THEN
    RAISE EXCEPTION 'A returned line has no item. Pick the item for every line before ending the trip.'
      USING ERRCODE = 'P0001';
  END IF;

  -- 20270218: a return cannot be more than the van holds for that item.
$a$;
BEGIN
  SELECT p.oid, p.prosrc INTO r FROM pg_proc p
   WHERE p.oid = 'public.reconcile_vehicle_route(text,numeric,jsonb,numeric,uuid)'::regprocedure;
  IF position('-- 20270221' in r.prosrc) = 0 THEN RETURN; END IF;  -- not applied
  v_src := r.prosrc;
  IF (length(v_src) - length(replace(v_src, n_done, ''))) / length(n_done) <> 1
     OR (length(v_src) - length(replace(v_src, n_cap, ''))) / length(n_cap) <> 1
     OR (length(v_src) - length(replace(v_src, n_nf, ''))) / length(n_nf) <> 1 THEN
    RAISE EXCEPTION 'undo 20270221: reconcile_vehicle_route is not the 20270221 body; not changed';
  END IF;
  v_src := replace(replace(replace(v_src, n_done, a_done), n_cap, a_cap), n_nf, a_nf);
  v_def := pg_get_functiondef(r.oid);
  EXECUTE replace(v_def, r.prosrc, v_src);
END
$m$;

COMMIT;
