-- get_dashboard_kpis: one definition per figure, the same as the web's lists
-- ============================================================================
--
-- Owner decision (Dec 2026): the server total and the app's list must agree.
-- Five figures did not:
--
--   today_sales      counted deleted sales, and cancelled/failed/refunded ones;
--                    now the web's isCountableSale (components/reports/
--                    reportUtils.js): not deleted, voided_at IS NULL, and
--                    neither status nor "paymentStatus" in
--                    VOIDED/VOID/CANCELLED/FAILED/REFUNDED (case-insensitive).
--   today_expenses,  counted deleted rows; now deleted_at IS NULL, as the
--   today_purchases, lists (useFinance/usePurchases/useInventory) read.
--   total_products
--   low_stock_items  was "on the shelf and at/under the level" from
--                    products.stock; now the Dashboard tile's own rule,
--                    stockLevels.needsRestock (low OR out: at or under the
--                    reorder level) on the quantity the Dashboard uses -- the
--                    sum of the product's inventory_balances rows when it has
--                    any, else products.stock. Stocked products only (not RAW
--                    or SERVICE, blank = STANDARD), not deleted. Reorder level:
--                    "lowStockThreshold", else min_stock, else 10.
--                    The Inventory page's narrower "on the shelf" count is
--                    added as low_stock_on_shelf.
--   active_trips     was the constant 0; now the routes the Vehicles screen
--                    treats as running (vehiclesView.activeRoutesOf: status
--                    ACTIVE or IN_TRANSIT), not deleted.
--
-- Day boundary. sales.date, expenses.date and purchases.date are TEXT
-- (production catalog, 30 Dec 2026). Most rows hold the business date
-- 'YYYY-MM-DD' (todayISOInAppTZ); some hold an ISO timestamp with an offset or
-- Z. `date::date` took the first ten characters of those, i.e. the UTC day: a
-- sale at 00:30 IST stamped '...T19:00:00Z' landed on yesterday. Now:
--   'YYYY-MM-DD'                       -> that date
--   'YYYY-MM-DD[T ]hh..' + Z / offset  -> the date in Asia/Kolkata
--   'YYYY-MM-DD[T ]hh..' with no zone  -> its own date (shop wall-clock time)
--   anything else                      -> no day (never an error)
-- independent of the session's TimeZone. A lexical pre-filter of one day
-- either side (byte order, COLLATE "C") keeps the scan to the rows that can match.
--
-- current_cash_balance (no screen reads it) gets the same sale and day rules.
--
-- Unchanged: signature (uuid, text DEFAULT NULL), RETURNS jsonb, every existing
-- key, VOLATILE, SECURITY DEFINER, no search_path setting, the tenant guard,
-- and the grants (EXECUTE for postgres, authenticated, service_role only;
-- CREATE OR REPLACE keeps them, restated below). No new overload.
--
-- Guard: this replaces production's body as read on 30 Dec 2026
-- (md5 959cc1a220cfc28001579cba7222cc1d, identical on dev). Any other body
-- aborts the migration instead of being overwritten.

DO $guard$
DECLARE
  v_md5 text := md5(pg_get_functiondef('public.get_dashboard_kpis(uuid,text)'::regprocedure));
  v_def text := pg_get_functiondef('public.get_dashboard_kpis(uuid,text)'::regprocedure);
BEGIN
  IF v_md5 <> '959cc1a220cfc28001579cba7222cc1d' AND position('dashboard_kpis_one_definition' IN v_def) = 0 THEN
    RAISE EXCEPTION 'get_dashboard_kpis body is not the one this migration was written against (md5 %). Aborting.', v_md5;
  END IF;
END
$guard$;

CREATE OR REPLACE FUNCTION public.get_dashboard_kpis(p_tenant_id uuid, p_date text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
-- dashboard_kpis_one_definition (20261230)
DECLARE
  v_today date := COALESCE(NULLIF(p_date,'')::date, (now() AT TIME ZONE 'Asia/Kolkata')::date);
  v_lo    text;
  v_hi    text;
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  -- Text bounds one day either side: an IST day is never more than a day
  -- away from the date written at the front of the stored text.
  v_lo := to_char(v_today - 1, 'YYYY-MM-DD');
  v_hi := to_char(v_today + 2, 'YYYY-MM-DD');

  RETURN (
    WITH
    day_sales AS (
      SELECT s."totalAmount", s."paymentStatus", s."paymentMethod"
        FROM public.sales s
       WHERE s.tenant_id = p_tenant_id
         AND s.deleted_at IS NULL
         AND s.voided_at IS NULL
         AND upper(COALESCE(s.status, '')) NOT IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
         AND upper(COALESCE(s."paymentStatus", '')) NOT IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
         AND s.date COLLATE "C" >= v_lo AND s.date COLLATE "C" < v_hi
         AND (CASE
                WHEN s.date ~ '^\d{4}-\d{2}-\d{2}$' THEN s.date::date
                WHEN s.date ~ '^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}.*(Z|[+-]\d{2}(:?\d{2})?)$'
                  THEN (s.date::timestamptz AT TIME ZONE 'Asia/Kolkata')::date
                WHEN s.date ~ '^\d{4}-\d{2}-\d{2}' THEN substr(s.date, 1, 10)::date
              END) = v_today
    ),
    day_expenses AS (
      SELECT e.amount
        FROM public.expenses e
       WHERE e.tenant_id = p_tenant_id
         AND e.deleted_at IS NULL
         AND e.date COLLATE "C" >= v_lo AND e.date COLLATE "C" < v_hi
         AND (CASE
                WHEN e.date ~ '^\d{4}-\d{2}-\d{2}$' THEN e.date::date
                WHEN e.date ~ '^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}.*(Z|[+-]\d{2}(:?\d{2})?)$'
                  THEN (e.date::timestamptz AT TIME ZONE 'Asia/Kolkata')::date
                WHEN e.date ~ '^\d{4}-\d{2}-\d{2}' THEN substr(e.date, 1, 10)::date
              END) = v_today
    ),
    day_purchases AS (
      SELECT p.total_amount
        FROM public.purchases p
       WHERE p.tenant_id = p_tenant_id
         AND p.deleted_at IS NULL
         AND p.date COLLATE "C" >= v_lo AND p.date COLLATE "C" < v_hi
         AND (CASE
                WHEN p.date ~ '^\d{4}-\d{2}-\d{2}$' THEN p.date::date
                WHEN p.date ~ '^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}.*(Z|[+-]\d{2}(:?\d{2})?)$'
                  THEN (p.date::timestamptz AT TIME ZONE 'Asia/Kolkata')::date
                WHEN p.date ~ '^\d{4}-\d{2}-\d{2}' THEN substr(p.date, 1, 10)::date
              END) = v_today
    ),
    stocked AS (
      SELECT pr.id,
             COALESCE(pr."lowStockThreshold", pr.min_stock, 10) AS level,
             COALESCE(pr.stock, 0) AS own_stock,
             (SELECT sum(COALESCE(b.quantity, 0)) FROM public.inventory_balances b
               WHERE b.tenant_id = p_tenant_id AND b.product_id = pr.id) AS bal_qty,
             (SELECT count(*) FROM public.inventory_balances b
               WHERE b.tenant_id = p_tenant_id AND b.product_id = pr.id) AS bal_rows
        FROM public.products pr
       WHERE pr.tenant_id = p_tenant_id
         AND pr.deleted_at IS NULL
         AND upper(COALESCE(NULLIF(pr.product_type,''),'STANDARD')) NOT IN ('RAW','SERVICE')
    )
    SELECT jsonb_build_object(
      'today_sales',     COALESCE((SELECT sum("totalAmount") FROM day_sales), 0),
      'today_expenses',  COALESCE((SELECT sum(amount) FROM day_expenses), 0),
      'today_purchases', COALESCE((SELECT sum(total_amount) FROM day_purchases), 0),
      'outstanding_collections',
                         COALESCE((SELECT sum(outstanding_balance) FROM public.clients
                                   WHERE tenant_id=p_tenant_id AND deleted_at IS NULL), 0),
      'total_products',  COALESCE((SELECT count(*) FROM public.products
                                   WHERE tenant_id=p_tenant_id AND deleted_at IS NULL), 0),
      -- needsRestock on the Dashboard's quantity (low OR out).
      'low_stock_items', (SELECT count(*) FROM stocked
                           WHERE (CASE WHEN bal_rows > 0 THEN bal_qty ELSE own_stock END) <= level),
      -- isLowStock (the Inventory page's "Low stock": on the shelf only).
      'low_stock_on_shelf', (SELECT count(*) FROM stocked
                              WHERE own_stock > 0 AND own_stock <= level),
      'active_trips',    COALESCE((SELECT count(*) FROM public.routes
                                   WHERE tenant_id=p_tenant_id AND deleted_at IS NULL
                                     AND status IN ('ACTIVE','IN_TRANSIT')), 0),
      'current_cash_balance',
                         COALESCE((SELECT sum("totalAmount") FROM day_sales
                                   WHERE "paymentStatus"='PAID'
                                     AND COALESCE("paymentMethod",'CASH')='CASH'), 0)
                         - COALESCE((SELECT sum(amount) FROM day_expenses), 0)
    )
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.get_dashboard_kpis(uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_dashboard_kpis(uuid, text) FROM anon;
GRANT EXECUTE ON FUNCTION public.get_dashboard_kpis(uuid, text) TO authenticated, service_role;
