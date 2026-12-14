-- ==============================================================
-- Read-only: bills where more was returned than sold (per product)
-- ==============================================================
-- The fault 20270191 closes: process_sales_return never limited the quantity
-- returned per bill line, so a bill could be returned (and paid back) twice.
-- This lists the rows already over the limit. It writes nothing.
--
-- Same counting as 20270191: sold = the bill's sales.items as it stands
-- (sale_items when it has no items array), returned = items of the bill's
-- standing returns (deleted_at IS NULL; an undone return is deleted).
-- Voided bills are listed too (voided = true): their returns still stand.
--
-- Set the tenant filter before running. NULL = every shop: do NOT run that on
-- production without the owner's yes (it reads real shops).
--   psql -v tenant="'<uuid>'" -f supabase/tests/over_returned_bills_query.sql
-- or replace :tenant below.

WITH params AS (SELECT :tenant::uuid AS tenant),
bills AS (
  SELECT s.tenant_id, s.id AS sale_id, s.bill_no, s.date, (s.voided_at IS NOT NULL) AS voided,
         CASE WHEN jsonb_typeof(s.items) = 'array' THEN s.items END AS items
    FROM public.sales s, params p
   WHERE (p.tenant IS NULL OR s.tenant_id = p.tenant)
     AND s.deleted_at IS NULL
     AND EXISTS (SELECT 1 FROM public.sales_returns r
                  WHERE r.sale_id = s.id AND r.tenant_id = s.tenant_id AND r.deleted_at IS NULL)
),
sold AS (
  SELECT b.tenant_id, b.sale_id, e.it->>'id' AS product_id,
         max(e.it->>'name') AS product_name,
         sum(CASE WHEN (e.it->>'quantity') ~ '^[0-9]+(\.[0-9]+)?$' THEN (e.it->>'quantity')::numeric ELSE 0 END) AS qty
    FROM bills b, jsonb_array_elements(b.items) AS e(it)
   WHERE b.items IS NOT NULL
   GROUP BY 1, 2, 3
  UNION ALL
  SELECT b.tenant_id, b.sale_id, si.product_id, max(si.product_name), sum(COALESCE(si.quantity, 0))
    FROM bills b JOIN public.sale_items si
      ON si.sale_id = b.sale_id AND si.tenant_id = b.tenant_id AND si.deleted_at IS NULL
   WHERE b.items IS NULL
   GROUP BY 1, 2, 3
),
returned AS (
  SELECT r.tenant_id, r.sale_id, e.it->>'id' AS product_id,
         max(e.it->>'name') AS product_name,
         sum(CASE WHEN (e.it->>'quantity') ~ '^[0-9]+(\.[0-9]+)?$' THEN (e.it->>'quantity')::numeric ELSE 0 END) AS qty,
         count(DISTINCT r.id) AS returns,
         string_agg(DISTINCT r.id, ', ') AS return_ids
    FROM public.sales_returns r
    JOIN bills b ON b.sale_id = r.sale_id AND b.tenant_id = r.tenant_id,
         jsonb_array_elements(CASE WHEN jsonb_typeof(r.items) = 'array' THEN r.items ELSE '[]'::jsonb END) AS e(it)
   WHERE r.deleted_at IS NULL AND NULLIF(btrim(e.it->>'id'), '') IS NOT NULL
   GROUP BY 1, 2, 3
)
SELECT b.tenant_id, b.sale_id, b.bill_no, b.date, b.voided,
       rt.product_id, COALESCE(sd.product_name, rt.product_name) AS product_name,
       COALESCE(sd.qty, 0) AS sold_qty, rt.qty AS returned_qty,
       rt.qty - COALESCE(sd.qty, 0) AS over_by, rt.returns, rt.return_ids,
       (SELECT COALESCE(sum(f.amount), 0) FROM public.client_refunds f
         WHERE f.tenant_id = b.tenant_id AND f.deleted_at IS NULL
           AND f.return_id = ANY (string_to_array(rt.return_ids, ', '))) AS refunded_on_these_returns
  FROM returned rt
  JOIN bills b ON b.sale_id = rt.sale_id AND b.tenant_id = rt.tenant_id
  LEFT JOIN sold sd ON sd.sale_id = rt.sale_id AND sd.tenant_id = rt.tenant_id AND sd.product_id = rt.product_id
 WHERE rt.qty > COALESCE(sd.qty, 0) + 0.0005
 ORDER BY b.tenant_id, b.date, b.sale_id, rt.product_id;
