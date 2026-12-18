-- READ-ONLY sizing query for the 20270218 fault (for the Director to run on
-- prod). Writes nothing. Output: route ids, shop ids and counts only.
--
-- Source: movement_log. Each End trip call writes its return lines in one
-- transaction, so one call = one created_at value for the reason
-- 'Route reconcile return / Route: <id>'. Loads are 'Loaded on vehicle: ... /
-- Route: <id>' (IN on the van).
-- Limits: a repeat End trip that returned nothing leaves no stock line (only
-- actual_cash and reconciled_at were overwritten), so part A can undercount;
-- and since 20270198 a sales return puts goods back on the van, so "returned
-- more than loaded" in part B can be legitimate when the route had returns.

WITH ret AS (
  SELECT tenant_id, substring(reason from 'Route: (.*)$') AS route_id, product_id, created_at, quantity
    FROM public.movement_log
   WHERE reason LIKE 'Route reconcile return / Route: %' AND deleted_at IS NULL
), loaded AS (
  SELECT tenant_id, substring(reason from 'Route: (.*)$') AS route_id, product_id, sum(quantity) AS q
    FROM public.movement_log
   WHERE reason LIKE 'Loaded on vehicle: % / Route: %' AND deleted_at IS NULL
   GROUP BY 1, 2, 3
), calls AS (
  SELECT tenant_id, route_id, count(DISTINCT created_at) AS end_trip_calls_with_returns
    FROM ret GROUP BY 1, 2
), over AS (
  SELECT r.tenant_id, r.route_id,
         count(*)                         AS products_over,
         sum(r.q - COALESCE(l.q, 0))      AS units_over
    FROM (SELECT tenant_id, route_id, product_id, sum(quantity) AS q FROM ret GROUP BY 1, 2, 3) r
    LEFT JOIN loaded l USING (tenant_id, route_id, product_id)
   WHERE r.q > COALESCE(l.q, 0)
   GROUP BY 1, 2
)
SELECT COALESCE(c.tenant_id, o.tenant_id)   AS tenant_id,
       COALESCE(c.route_id, o.route_id)     AS route_id,
       rt.status,
       COALESCE(c.end_trip_calls_with_returns, 0) AS end_trip_calls_with_returns,
       COALESCE(o.products_over, 0)         AS products_returned_over_loaded,
       COALESCE(o.units_over, 0)            AS units_returned_over_loaded
  FROM calls c
  FULL JOIN over o ON o.tenant_id = c.tenant_id AND o.route_id = c.route_id
  LEFT JOIN public.routes rt ON rt.id = COALESCE(c.route_id, o.route_id)
 WHERE COALESCE(c.end_trip_calls_with_returns, 0) > 1 OR o.route_id IS NOT NULL
 ORDER BY 1, 2;

-- Totals for context: reconciled routes per shop.
SELECT tenant_id, count(*) AS reconciled_routes
  FROM public.routes WHERE status = 'RECONCILED' AND deleted_at IS NULL
 GROUP BY 1 ORDER BY 1;
