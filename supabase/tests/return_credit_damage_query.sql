-- ==============================================================
-- What 20270102 will change in client balances -- READ ONLY
-- ==============================================================
-- Per shop: how many clients' stored balance differs from the new definition
-- (bills owed - unallocated payments - live return credit) and by how much.
-- Self-contained (does not need the migration's _client_balance), so it can be
-- run on production before applying, as a plain SELECT. Writes nothing.
--
--   will_change              stored balance differs from the new definition:
--                            it moves to the new figure at the client's next
--                            sale / payment / return / void (not at apply).
--   ..._with_returns         of those, clients that have live return credit
--                            (the fault this migration fixes)
--   ..._other_drift          of those, clients with NO return credit: drift
--                            the old re-sum would also have corrected at the
--                            next event; not caused by this change
--   net_change / gross       sum of (new - stored) and of |new - stored|
--   drift_vs_old_definition  clients whose stored balance already differs from
--                            the OLD definition (what the old re-sum would set)

WITH owed AS (
  SELECT tenant_id, "shopId" AS cid,
         SUM(GREATEST(0, COALESCE("totalAmount", 0) - COALESCE("paidAmount", 0))) AS v
    FROM public.sales
   WHERE deleted_at IS NULL AND voided_at IS NULL AND "shopId" IS NOT NULL
     AND UPPER(COALESCE("paymentStatus", '')) IN ('UNPAID', 'PARTIAL', 'PENDING', 'CREDIT')
   GROUP BY 1, 2
), pool AS (
  SELECT tenant_id, client_id AS cid, SUM(amount) AS v
    FROM public.client_payments WHERE deleted_at IS NULL GROUP BY 1, 2
), alloc AS (
  SELECT tenant_id, "shopId" AS cid,
         SUM(LEAST(COALESCE("paidAmount", 0), COALESCE("totalAmount", 0))) AS v
    FROM public.sales
   WHERE "paymentMethod" = 'CREDIT' AND deleted_at IS NULL AND voided_at IS NULL
   GROUP BY 1, 2
), rets AS (
  SELECT r.tenant_id, r.client_id AS cid, SUM(COALESCE(r.total_amount, 0)) AS v, COUNT(*) AS n
    FROM public.sales_returns r
    LEFT JOIN public.sales s ON s.id = r.sale_id AND s.tenant_id = r.tenant_id
   WHERE r.deleted_at IS NULL AND COALESCE(r.client_id, '') <> ''
     AND (s.id IS NULL OR (s.deleted_at IS NULL AND s.voided_at IS NULL))
   GROUP BY 1, 2
), calc AS (
  SELECT c.tenant_id, c.id,
         COALESCE(c.outstanding_balance, 0) AS stored,
         ROUND(COALESCE(o.v, 0) - GREATEST(0, COALESCE(p.v, 0) - COALESCE(a.v, 0)), 2)                       AS old_def,
         ROUND(COALESCE(o.v, 0) - GREATEST(0, COALESCE(p.v, 0) - COALESCE(a.v, 0)) - COALESCE(r.v, 0), 2)    AS new_def,
         COALESCE(r.n, 0) AS nret
    FROM public.clients c
    LEFT JOIN owed  o ON o.tenant_id = c.tenant_id AND o.cid = c.id
    LEFT JOIN pool  p ON p.tenant_id = c.tenant_id AND p.cid = c.id
    LEFT JOIN alloc a ON a.tenant_id = c.tenant_id AND a.cid = c.id
    LEFT JOIN rets  r ON r.tenant_id = c.tenant_id AND r.cid = c.id
   WHERE c.deleted_at IS NULL
)
SELECT t.name AS shop, calc.tenant_id,
       COUNT(*)                                                                   AS clients,
       COUNT(*) FILTER (WHERE nret > 0)                                           AS clients_with_return_credit,
       COUNT(*) FILTER (WHERE ABS(stored - new_def) >= 0.01)                      AS will_change,
       COUNT(*) FILTER (WHERE ABS(stored - new_def) >= 0.01 AND nret > 0)         AS will_change_with_returns,
       COUNT(*) FILTER (WHERE ABS(stored - new_def) >= 0.01 AND nret = 0)         AS will_change_other_drift,
       ROUND(COALESCE(SUM(new_def - stored)      FILTER (WHERE ABS(stored - new_def) >= 0.01), 0), 2) AS net_change,
       ROUND(COALESCE(SUM(ABS(new_def - stored)) FILTER (WHERE ABS(stored - new_def) >= 0.01), 0), 2) AS gross_change,
       COUNT(*) FILTER (WHERE ABS(stored - old_def) >= 0.01)                      AS drift_vs_old_definition
  FROM calc
  JOIN public.tenants t ON t.id = calc.tenant_id
 GROUP BY t.name, calc.tenant_id
HAVING COUNT(*) FILTER (WHERE ABS(stored - new_def) >= 0.01) > 0
    OR COUNT(*) FILTER (WHERE nret > 0) > 0
 ORDER BY gross_change DESC, shop;
