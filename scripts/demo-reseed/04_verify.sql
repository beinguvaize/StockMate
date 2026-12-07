-- Demo Kirana Store re-seed, step 4 of 4: read-only checks. Safe to run any
-- time. Every row should say ok = true; a false names what to look at.

WITH t AS (SELECT '3d666d92-f5b4-44c3-a811-270557ad2fc6'::uuid AS t),
new_bills AS (
  SELECT s.* FROM public.sales s, t
   WHERE s.tenant_id = t.t AND s.id LIKE 'DM7-%' AND s.deleted_at IS NULL
),
prod AS (
  SELECT p.id, round(COALESCE(p.stock, 0)::numeric, 3) AS stock,
         round(COALESCE((SELECT sum(b.quantity) FROM public.inventory_balances b
                          WHERE b.product_id = p.id AND b.tenant_id = p.tenant_id), 0)::numeric, 3) AS bal,
         round(COALESCE((SELECT sum(pb.qty_remaining) FROM public.product_batches pb
                          WHERE pb.product_id = p.id AND pb.tenant_id = p.tenant_id
                            AND pb.deleted_at IS NULL), 0)::numeric, 3) AS batches
    FROM public.products p, t
   WHERE p.tenant_id = t.t AND p.deleted_at IS NULL AND p.id LIKE 'DM-P-%'
)
SELECT 'old seeded bills retired' AS check_name,
       (SELECT count(*) FROM public.sales s, t WHERE s.tenant_id = t.t
           AND s.id ~ '^DM-S[2-5]-' AND s.deleted_at IS NULL)::text AS value,
       (SELECT count(*) FROM public.sales s, t WHERE s.tenant_id = t.t
           AND s.id ~ '^DM-S[2-5]-' AND s.deleted_at IS NULL) = 0 AS ok
UNION ALL
SELECT 'new bills by month',
       (SELECT string_agg(m || ':' || n, ' ') FROM (SELECT to_char(date::date, 'YYYY-MM') m, count(*) n
          FROM new_bills GROUP BY 1 ORDER BY 1) x),
       (SELECT count(*) FROM new_bills) BETWEEN 600 AND 720
UNION ALL
SELECT 'every new bill has lines',
       (SELECT count(*) FROM new_bills nb WHERE NOT EXISTS
          (SELECT 1 FROM public.sale_items si WHERE si.sale_id = nb.id AND si.deleted_at IS NULL))::text || ' without',
       NOT EXISTS (SELECT 1 FROM new_bills nb WHERE NOT EXISTS
          (SELECT 1 FROM public.sale_items si WHERE si.sale_id = nb.id AND si.deleted_at IS NULL))
UNION ALL
SELECT 'every new bill took cost from batches',
       (SELECT count(*) FROM new_bills nb WHERE NOT EXISTS
          (SELECT 1 FROM public.sale_batch_consumption c WHERE c.sale_id = nb.id))::text || ' without',
       NOT EXISTS (SELECT 1 FROM new_bills nb WHERE NOT EXISTS
          (SELECT 1 FROM public.sale_batch_consumption c WHERE c.sale_id = nb.id))
UNION ALL
SELECT 'every new bill has a sale journal',
       (SELECT count(*) FROM new_bills nb, t WHERE NOT EXISTS
          (SELECT 1 FROM public.gl_journals j WHERE j.tenant_id = t.t AND j.reference_type = 'SALE'
              AND j.reference_id = nb.id AND j.deleted_at IS NULL))::text || ' without',
       NOT EXISTS (SELECT 1 FROM new_bills nb, t WHERE NOT EXISTS
          (SELECT 1 FROM public.gl_journals j WHERE j.tenant_id = t.t AND j.reference_type = 'SALE'
              AND j.reference_id = nb.id AND j.deleted_at IS NULL))
UNION ALL
SELECT 'paid bills reached the cash book',
       (SELECT count(*) FROM new_bills nb WHERE nb."paymentMethod" <> 'CREDIT' AND NOT EXISTS
          (SELECT 1 FROM public.account_transactions a WHERE a.ref_type = 'SALE' AND a.ref_id = nb.id))::text || ' missing',
       NOT EXISTS (SELECT 1 FROM new_bills nb WHERE nb."paymentMethod" <> 'CREDIT' AND NOT EXISTS
          (SELECT 1 FROM public.account_transactions a WHERE a.ref_type = 'SALE' AND a.ref_id = nb.id))
UNION ALL
SELECT 'credit bills have their automatic invoice',
       (SELECT count(*) FROM new_bills nb WHERE nb."paymentMethod" = 'CREDIT' AND NOT EXISTS
          (SELECT 1 FROM public.invoices i WHERE i.id = 'INV-' || nb.id))::text || ' missing',
       NOT EXISTS (SELECT 1 FROM new_bills nb WHERE nb."paymentMethod" = 'CREDIT' AND NOT EXISTS
          (SELECT 1 FROM public.invoices i WHERE i.id = 'INV-' || nb.id))
UNION ALL
SELECT 'all journals of the shop balance',
       (SELECT count(*) FROM (SELECT j.id FROM public.gl_journals j JOIN public.gl_lines l ON l.journal_id = j.id, t
           WHERE j.tenant_id = t.t AND j.deleted_at IS NULL AND l.deleted_at IS NULL
           GROUP BY j.id HAVING round(sum(l.debit) - sum(l.credit), 2) <> 0) x)::text || ' unbalanced',
       NOT EXISTS (SELECT 1 FROM public.gl_journals j JOIN public.gl_lines l ON l.journal_id = j.id, t
           WHERE j.tenant_id = t.t AND j.deleted_at IS NULL AND l.deleted_at IS NULL
           GROUP BY j.id HAVING round(sum(l.debit) - sum(l.credit), 2) <> 0)
UNION ALL
SELECT 'stock = balances for every product',
       (SELECT count(*) FROM prod WHERE stock <> bal)::text || ' differ',
       NOT EXISTS (SELECT 1 FROM prod WHERE stock <> bal)
UNION ALL
SELECT 'no product went to 0 by running short',
       (SELECT string_agg(id, ',') FROM prod WHERE stock <= 0),
       NOT EXISTS (SELECT 1 FROM prod WHERE stock <= 0)
UNION ALL
SELECT 'open batches vs stock (difference = older unbatched stock)',
       (SELECT string_agg(id || ' ' || (stock - batches), ', ') FROM prod WHERE stock <> batches),
       true
UNION ALL
SELECT 'new purchases carry bill no + supplier GSTIN + tax split',
       (SELECT count(*) FROM public.purchases p, t WHERE p.tenant_id = t.t AND p.id LIKE 'DM7-P-%'
           AND p.deleted_at IS NULL)::text || ' lines',
       NOT EXISTS (SELECT 1 FROM public.purchases p, t WHERE p.tenant_id = t.t AND p.id LIKE 'DM7-P-%'
           AND p.deleted_at IS NULL
           AND (COALESCE(p.bill_no, '') = '' OR COALESCE(p.supplier_gstin, '') = ''
                OR p.taxable_amount IS NULL))
UNION ALL
SELECT 'inter-state purchases are IGST only',
       (SELECT count(*) FROM public.purchases p, t WHERE p.tenant_id = t.t AND p.supplier_id = 'DM-S-07'
           AND p.deleted_at IS NULL)::text || ' lines',
       NOT EXISTS (SELECT 1 FROM public.purchases p, t WHERE p.tenant_id = t.t AND p.supplier_id = 'DM-S-07'
           AND p.deleted_at IS NULL AND (COALESCE(p.cgst_amount, 0) + COALESCE(p.sgst_amount, 0) > 0))
UNION ALL
SELECT 'returns written with lines',
       (SELECT count(*) FROM public.sales_returns r, t WHERE r.tenant_id = t.t AND r.id LIKE 'DM7-R-%')::text,
       NOT EXISTS (SELECT 1 FROM public.sales_returns r, t WHERE r.tenant_id = t.t AND r.id LIKE 'DM7-R-%'
           AND NOT EXISTS (SELECT 1 FROM public.sales_return_items ri WHERE ri.return_id = r.id))
UNION ALL
SELECT 'no line-save failures logged during the run',
       (SELECT count(*) FROM public.platform_error_logs e, t WHERE e.tenant_id = t.t
           AND e.error_code = 'SALE_LINES_NOT_SAVED')::text,
       NOT EXISTS (SELECT 1 FROM public.platform_error_logs e, t WHERE e.tenant_id = t.t
           AND e.error_code = 'SALE_LINES_NOT_SAVED')
UNION ALL
SELECT 'GST on the new bills by rate (from lines, EXCLUSIVE shop)',
       (SELECT string_agg(r || '%: ' || g, '  ') FROM (
          SELECT si.tax_rate::int AS r, round(sum(si.line_total * si.tax_rate / 100.0), 2) AS g
            FROM public.sale_items si JOIN new_bills nb ON nb.id = si.sale_id
           WHERE si.deleted_at IS NULL GROUP BY 1 ORDER BY 1) x),
       true;
-- Then open GSTR-3B and GSTR-1 for Sep, Oct, Nov in the demo shop on the web:
-- get_gstr3b_outward checks the caller's shop, so it cannot be read from here.
