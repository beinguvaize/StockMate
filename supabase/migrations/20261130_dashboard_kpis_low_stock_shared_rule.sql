-- get_dashboard_kpis: low_stock_items counts by the shared low-stock rule
-- ============================================================================
--
-- low_stock_items counted every product with stock < 50: services, raw
-- material and deleted products included, and no regard for the product's own
-- reorder level. The web's one rule (src/lib/stockLevels.js, isLowStock, the
-- Inventory page's "Low stock" figure) is:
--
--   * stocked products only (product_type not RAW or SERVICE, blank = STANDARD,
--     lib/productTypes isStocked), not deleted (the Inventory page loads
--     deleted_at IS NULL only);
--   * on the shelf: stock above 0 (out of stock is its own figure there);
--   * at or below the product's own reorder level: "lowStockThreshold", else
--     min_stock (ownReorderLevel's order for the columns products has), else 10.
--
-- ONLY that one count changes. Everything else is the body read from
-- production (lmviftlynuhopzmvaxeu, catalog only, 30 Nov 2026), which matches
-- 20260722_guard_get_dashboard_kpis.sql: dev had drifted (no voided_at filters
-- on today_sales and current_cash_balance, and EXECUTE still granted to PUBLIC
-- and anon), so applying this file catches dev up as well.
--
-- Same signature (no second overload), VOLATILE, SECURITY DEFINER, no
-- search_path setting, same grants as production: authenticated and
-- service_role only. CREATE OR REPLACE keeps existing grants, so they are
-- restated below.

CREATE OR REPLACE FUNCTION public.get_dashboard_kpis(p_tenant_id uuid, p_date text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 VOLATILE
 SECURITY DEFINER
AS $function$
DECLARE
  v_today date := COALESCE(NULLIF(p_date,'')::date, CURRENT_DATE);
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  RETURN jsonb_build_object(
    'today_sales',     COALESCE((SELECT sum("totalAmount") FROM public.sales
                                 WHERE tenant_id=p_tenant_id AND date::date = v_today
                                   AND voided_at IS NULL), 0),
    'today_expenses',  COALESCE((SELECT sum(amount) FROM public.expenses
                                 WHERE tenant_id=p_tenant_id AND date::date = v_today), 0),
    'today_purchases', COALESCE((SELECT sum(total_amount) FROM public.purchases
                                 WHERE tenant_id=p_tenant_id AND date::date = v_today), 0),
    'outstanding_collections',
                       COALESCE((SELECT sum(outstanding_balance) FROM public.clients
                                 WHERE tenant_id=p_tenant_id AND deleted_at IS NULL), 0),
    'total_products',  COALESCE((SELECT count(*) FROM public.products
                                 WHERE tenant_id=p_tenant_id), 0),
    'low_stock_items', COALESCE((SELECT count(*) FROM public.products
                                 WHERE tenant_id=p_tenant_id
                                   AND deleted_at IS NULL
                                   AND upper(COALESCE(NULLIF(product_type,''),'STANDARD')) NOT IN ('RAW','SERVICE')
                                   AND COALESCE(stock,0) > 0
                                   AND COALESCE(stock,0) <= COALESCE("lowStockThreshold", min_stock, 10)), 0),
    'active_trips',    0,
    'current_cash_balance',
                       COALESCE((SELECT sum("totalAmount") FROM public.sales
                                 WHERE tenant_id=p_tenant_id AND "paymentStatus"='PAID'
                                   AND date::date = v_today
                                   AND voided_at IS NULL
                                   AND COALESCE("paymentMethod",'CASH')='CASH'), 0)
                       - COALESCE((SELECT sum(amount) FROM public.expenses
                                   WHERE tenant_id=p_tenant_id AND date::date = v_today), 0)
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.get_dashboard_kpis(uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_dashboard_kpis(uuid, text) FROM anon;
GRANT EXECUTE ON FUNCTION public.get_dashboard_kpis(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_dashboard_kpis(uuid, text) TO service_role;
