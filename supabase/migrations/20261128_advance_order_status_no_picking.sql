-- ============================================================
-- advance_order_status: (re)created, Confirmed -> Dispatched direct
-- ============================================================
-- Production has the `orders` table but never got this function, so every
-- stage change on the Orders page failed there. The approved drawing has no
-- Picking step: Confirmed goes straight to Dispatched. Picking stays a valid
-- place to be (a row already in it can still move on or be cancelled), it is
-- just no longer required.
--
-- What the function needs from `orders` (status, route_id, sale_id,
-- invoice_id, updated_at, tenant_id) is already in production and dev
-- (catalog read 28 Nov 2026), and there is no CHECK on status, so nothing
-- else from 20260425_orders_pipeline.sql is carried here.
--
-- Same as the original: plpgsql, VOLATILE (it writes), SECURITY DEFINER,
-- same signature (so CREATE OR REPLACE keeps one overload). New: the caller
-- must belong to p_tenant_id (or be a global admin), the same rule as the
-- orders RLS policy. SECURITY DEFINER skips RLS, so without this any signed-in
-- user could move another shop's order by passing that shop's id.
-- Idempotent: safe to run again.

CREATE OR REPLACE FUNCTION public.advance_order_status(
  p_order_id   UUID,
  p_status     TEXT,
  p_tenant_id  UUID,
  p_route_id   TEXT DEFAULT NULL,
  p_sale_id    TEXT DEFAULT NULL,
  p_invoice_id TEXT DEFAULT NULL
) RETURNS VOID
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_current TEXT;
  v_next    TEXT := upper(coalesce(p_status, ''));
BEGIN
  IF p_tenant_id IS NULL
     OR (p_tenant_id IS DISTINCT FROM public.current_tenant_id() AND NOT public.is_global_admin()) THEN
    RAISE EXCEPTION 'Not allowed to change orders for this shop.' USING ERRCODE = '42501';
  END IF;

  SELECT status INTO v_current
  FROM public.orders
  WHERE id = p_order_id AND tenant_id = p_tenant_id
  FOR UPDATE;

  IF v_current IS NULL THEN
    RAISE EXCEPTION 'Order not found' USING ERRCODE = 'P0002';
  END IF;

  IF NOT (
    (v_current = 'DRAFT'      AND v_next IN ('CONFIRMED', 'CANCELLED')) OR
    (v_current = 'CONFIRMED'  AND v_next IN ('DISPATCHED', 'PICKING', 'CANCELLED')) OR
    (v_current = 'PICKING'    AND v_next IN ('DISPATCHED', 'CANCELLED')) OR
    (v_current = 'DISPATCHED' AND v_next IN ('DELIVERED', 'CANCELLED')) OR
    (v_current = 'DELIVERED'  AND v_next = 'INVOICED') OR
    (v_current = 'CANCELLED'  AND v_next = 'DRAFT')   -- reopen
  ) THEN
    RAISE EXCEPTION 'Invalid transition: % -> %', v_current, v_next USING ERRCODE = '22023';
  END IF;

  UPDATE public.orders SET
    status     = v_next,
    route_id   = COALESCE(p_route_id,   route_id),
    sale_id    = COALESCE(p_sale_id,    sale_id),
    invoice_id = COALESCE(p_invoice_id, invoice_id),
    updated_at = NOW()
  WHERE id = p_order_id AND tenant_id = p_tenant_id;
END;
$$;

REVOKE ALL ON FUNCTION public.advance_order_status(uuid, text, uuid, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.advance_order_status(uuid, text, uuid, text, text, text) TO authenticated;
