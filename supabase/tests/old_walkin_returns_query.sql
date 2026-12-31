-- ==============================================================
-- READ-ONLY: walk-in returns made before 20270189 (no cash-book row)
-- ==============================================================
-- Before 20270189 a walk-in return (no customer on it) credited Cash in the
-- books (gl_post_sales_return_row: Cr 1000) but wrote NO cash-book row
-- (account_transactions), so the drawer, the cash book and the day book never
-- saw the money go out. From 20270189 every new walk-in return writes its
-- refund ('RFD-' || return id) and so its cash-book row.
--
-- Owner decision 4: the past is NOT rewritten (closed days stay as counted).
-- This query only lists, per shop, the old walk-in returns that have no
-- refund row, so the owner can see the total. It writes nothing; safe on
-- production.
--
-- in_books: the bill is not voided, so the GL counts the return as cash out.
-- A return on a bill voided later is out of the books with its bill (20270167).

SELECT r.tenant_id,
       t.name                                                         AS shop,
       count(*)                                                       AS walkin_returns,
       ROUND(SUM(COALESCE(r.total_amount, 0)), 2)                     AS total_value,
       count(*) FILTER (WHERE NOT COALESCE(public.sale_void_for_books(r.tenant_id, r.sale_id), false)) AS in_books,
       ROUND(SUM(COALESCE(r.total_amount, 0))
             FILTER (WHERE NOT COALESCE(public.sale_void_for_books(r.tenant_id, r.sale_id), false)), 2) AS in_books_value,
       MIN(r.date)                                                    AS first_date,
       MAX(r.date)                                                    AS last_date
  FROM public.sales_returns r
  JOIN public.tenants t ON t.id = r.tenant_id
 WHERE r.deleted_at IS NULL
   AND NULLIF(btrim(COALESCE(r.client_id, '')), '') IS NULL
   AND COALESCE(r.total_amount, 0) > 0
   AND NOT EXISTS (SELECT 1 FROM public.client_refunds f
                    WHERE f.tenant_id = r.tenant_id AND f.return_id = r.id AND f.deleted_at IS NULL)
 GROUP BY r.tenant_id, t.name
 ORDER BY total_value DESC;
