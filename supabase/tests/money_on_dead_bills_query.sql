-- ==============================================================
-- Sizing, READ ONLY: money recorded on a bill after it was voided or deleted
-- (the gap 20270240 closes). One row per kind. No shop names.
--   cash_book_row  an IN row on the bill in Cash & Bank, written after the
--                  void / delete (grouped by its note: 'Collection on sale' is
--                  settle_sale_payment, 'POS sale (edited)' an edit)
--   client_receipt a client receipt naming the bill (for_sale_id, for_bills,
--                  or the id settle_sale_payment gives), written after it
--   deleted_bill_paid_later  a deleted bill whose last payment date is after
--                  the day it was deleted: a deleted bill keeps no cash book
--                  row, so only this trace is left. amount = its paid now,
--                  an upper bound
-- Not seen: a bill restored since (voided_at is cleared). A live receipt on a
-- dead bill is not lost: the replay spreads it over the client's other bills.
-- ==============================================================
WITH dead AS (
  SELECT id, tenant_id, "shopId", "paidAmount", "lastPaymentDate", deleted_at,
         LEAST(voided_at, deleted_at) AS dead_at,
         CASE WHEN deleted_at IS NOT NULL THEN 'deleted' ELSE 'voided' END AS state
    FROM public.sales
   WHERE voided_at IS NOT NULL OR deleted_at IS NOT NULL
), hit AS (
  SELECT 'cash_book_row: ' || COALESCE(a.note, '-') AS kind, d.state, d.tenant_id, d.id AS bill, a.amount, a.created_at AS at
    FROM dead d
    JOIN public.account_transactions a
      ON a.tenant_id = d.tenant_id AND a.ref_type = 'SALE' AND a.ref_id = d.id
     AND upper(a.direction) = 'IN' AND a.created_at > d.dead_at
  UNION ALL
  SELECT 'client_receipt', d.state, d.tenant_id, d.id, p.amount, p.created_at
    FROM dead d
    JOIN public.client_payments p
      ON p.tenant_id = d.tenant_id AND p.client_id = d."shopId" AND p.deleted_at IS NULL AND p.created_at > d.dead_at
     AND (p.for_sale_id = d.id OR d.id = ANY (p.for_bills) OR starts_with(p.id, 'CP-' || d.id || '-'))
  UNION ALL
  SELECT 'deleted_bill_paid_later', d.state, d.tenant_id, d.id, d."paidAmount", NULL
    FROM dead d
   WHERE d.deleted_at IS NOT NULL AND COALESCE(d."paidAmount", 0) > 0
     AND left(d."lastPaymentDate", 10) > ((d.deleted_at AT TIME ZONE 'Asia/Kolkata')::date)::text
)
SELECT kind, state, count(*) AS entries, count(DISTINCT bill) AS bills, count(DISTINCT tenant_id) AS shops,
       round(sum(amount)::numeric, 2) AS amount, min(at) AS first_at, max(at) AS last_at
  FROM hit
 GROUP BY kind, state
 ORDER BY kind, state;
