-- 20270175_admin_billing_orders
-- ═══════════════════════════════════════════════════════════════════════════
-- Payments across shops, for the Nexus admin portal (global admins only).
--
-- billing_orders RLS lets a shop read only its own rows. The portal's other
-- cross-shop reads (tenants, subscriptions, users) are allowed by RLS through
-- public.is_global_admin() (users.roles contains GLOBAL_ADMIN for auth.uid()),
-- so the same check guards these two functions: anyone else gets an error,
-- whatever the client shows.
--
--   admin_list_billing_orders(p_paid, p_limit, p_offset)
--       newest first, paged; p_paid true = paid orders, false = orders that
--       were opened and never paid (abandoned or still in checkout), NULL =
--       all. Each row carries total_count for paging.
--   admin_billing_month_totals()
--       the current month in India: live paid count and amount, test paid
--       count and amount (kept apart; never added to the live figure), and
--       orders opened but not paid.
-- ═══════════════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION public.admin_list_billing_orders(
  p_paid   boolean DEFAULT NULL,
  p_limit  integer DEFAULT 50,
  p_offset integer DEFAULT 0)
RETURNS TABLE (
  razorpay_order_id text, tenant_id uuid, shop_name text, plan text,
  amount_paise integer, mode text, status text, paid_via text,
  paid_at timestamptz, period_end timestamptz, created_at timestamptz,
  total_count bigint)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT public.is_global_admin() THEN
    RAISE EXCEPTION USING MESSAGE = 'Only a global admin can read payments across shops.', ERRCODE = '42501';
  END IF;
  RETURN QUERY
  SELECT o.razorpay_order_id, o.tenant_id, t.name, o.plan, o.amount_paise, o.mode, o.status,
         o.paid_via, o.paid_at, o.period_end, o.created_at,
         count(*) OVER ()
    FROM public.billing_orders o
    LEFT JOIN public.tenants t ON t.id = o.tenant_id
   WHERE p_paid IS NULL OR (o.status = 'paid') = p_paid
   ORDER BY COALESCE(o.paid_at, o.created_at) DESC, o.created_at DESC
   LIMIT LEAST(GREATEST(COALESCE(p_limit, 50), 1), 200)
  OFFSET GREATEST(COALESCE(p_offset, 0), 0);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_billing_month_totals()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_from timestamptz := date_trunc('month', now() AT TIME ZONE 'Asia/Kolkata') AT TIME ZONE 'Asia/Kolkata';
  v jsonb;
BEGIN
  IF NOT public.is_global_admin() THEN
    RAISE EXCEPTION USING MESSAGE = 'Only a global admin can read payments across shops.', ERRCODE = '42501';
  END IF;
  SELECT jsonb_build_object(
    'month_start', v_from,
    'live_paid_count',  count(*) FILTER (WHERE status = 'paid' AND mode = 'live' AND paid_at >= v_from),
    'live_paid_paise',  COALESCE(sum(amount_paise) FILTER (WHERE status = 'paid' AND mode = 'live' AND paid_at >= v_from), 0),
    'test_paid_count',  count(*) FILTER (WHERE status = 'paid' AND mode = 'test' AND paid_at >= v_from),
    'test_paid_paise',  COALESCE(sum(amount_paise) FILTER (WHERE status = 'paid' AND mode = 'test' AND paid_at >= v_from), 0),
    'unpaid_count',     count(*) FILTER (WHERE status <> 'paid' AND created_at >= v_from))
    INTO v
    FROM public.billing_orders;
  RETURN v;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_list_billing_orders(boolean, integer, integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_billing_month_totals() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_list_billing_orders(boolean, integer, integer) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.admin_billing_month_totals() TO authenticated, service_role;
