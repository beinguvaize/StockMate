-- PREPARED, NOT APPLIED. Needs the owner's yes before it runs anywhere.
--
-- Thirteen automatic invoice rows (id 'INV-' || sale_id) carry CGST/SGST on
-- bills that charged no GST.
--
-- Where they came from: on 2026-05-30, right after process_sale started
-- writing the automatic invoice for a credit bill (prod migration
-- `process_sale_auto_invoice`), a one-off SQL backfill created 15 missing
-- invoice rows for older credit bills (commit ff0bea82: "Backfilled 15
-- missing invoice rows for past credit sales on prod"). That backfill was
-- never saved as a migration. It treated every total as 18% GST-inclusive:
-- taxable = total / 1.18, the rest split half CGST, half SGST, and it wrote
-- taxRate 18 on every line in `items`. All 15 rows share one created_at.
-- Two of the 15 were later soft-deleted with their sales and are left alone
-- here (no reader shows a deleted invoice); 13 are live.
--
-- What the bills themselves say, for all 13: sales.tax is empty, every
-- sale_items line has tax_rate 0, sale_gst_amount() is 0 in any mode, the
-- shop's tax_mode is NONE, and the invoice grand_total equals the sale total.
-- So only the split is wrong, not the total: taxable value = the sale total,
-- tax = 0.
--
-- It cannot happen again from today's code: process_sale and edit_sale write
-- the automatic invoice without any tax column (all default to 0);
-- convert_sale_to_invoice uses the sale's own tax and returns an existing
-- invoice untouched; the web createInvoice path mints its own id, never
-- 'INV-' || sale_id.
--
-- What this changes, on exactly those 13 rows and nothing else:
--   taxable_amount -> grand_total (which equals the sale total; asserted)
--   tax_total, cgst_amount, sgst_amount, igst_amount -> 0
--   items[*].taxRate -> 0 (the lines' own rate, as sale_items records it).
--     Without this the GSTR-1 rate and HSN tables and the printed invoice
--     (which derive tax from the lines when the stored tax is 0) would still
--     show 18%.
-- It does NOT touch grand_total, paid_amount, payment_status, dates, numbers,
-- client fields, or the IRN columns (one row carries a SIMULATED IRN from a
-- June test; its e_invoice_irn job says simulated: true, nothing was filed).
--
-- Triggers on invoices UPDATE: only trg_set_updated_at (BEFORE UPDATE, sets
-- updated_at = now()). That is wanted: the phone's delta sync pulls rows by
-- updated_at, so phones pick up the corrected rows. The INSERT triggers
-- (trg_invoices_auto_irn, trg_invoices_bill_number) and the DELETE trigger
-- (trg_soft_delete) do not fire. No trigger on invoices touches the ledger,
-- GL, client outstanding or paid amounts; the GL posts from sales, and the
-- sale journals for these bills carry no GST line.
--
-- The rows are pinned by a hash of their sorted id list, so the migration
-- refuses to run if the set has changed in any way. No ids or figures are
-- written here.
--
-- Before-values go to snap.stray_auto_invoice_gst_20270150 (pinned, never
-- swept). UNDO, in one statement:
--
--   UPDATE public.invoices i
--      SET taxable_amount = b.taxable_amount, tax_total = b.tax_total,
--          cgst_amount = b.cgst_amount, sgst_amount = b.sgst_amount,
--          igst_amount = b.igst_amount, items = b.items
--     FROM snap.stray_auto_invoice_gst_20270150 b
--    WHERE i.id = b.id AND i.tenant_id = b.tenant_id;
--
-- (updated_at moves forward again on undo; that is fine and makes phones
-- re-pull.)

CREATE TEMP TABLE _stray_inv ON COMMIT DROP AS
SELECT i.id, i.tenant_id
  FROM public.invoices i
 WHERE i.sale_id IS NOT NULL
   AND i.id = 'INV-' || i.sale_id
   AND i.deleted_at IS NULL
   AND COALESCE(i.cgst_amount, 0) + COALESCE(i.sgst_amount, 0) + COALESCE(i.igst_amount, 0) > 0;

DO $pre$
DECLARE
  v_n    int;
  v_hash text;
  v_bad  int;
BEGIN
  IF public.is_restoring() THEN
    RAISE EXCEPTION 'A shop restore is running in this transaction; not repairing invoices now';
  END IF;

  SELECT count(*), md5(string_agg(id, ',' ORDER BY id)) INTO v_n, v_hash FROM _stray_inv;
  IF v_n <> 13 OR v_hash IS DISTINCT FROM 'b6ea05f1ddd15d6ca2c17ab945143ba6' THEN
    RAISE EXCEPTION 'Stray invoice set changed (found %, hash %); re-check before repairing', v_n, v_hash;
  END IF;

  -- Every row must be a bill that itself says 0 GST, with the same total.
  SELECT count(*) INTO v_bad
    FROM _stray_inv t
    JOIN public.invoices i ON i.id = t.id AND i.tenant_id = t.tenant_id
    LEFT JOIN public.sales s ON s.id = i.sale_id AND s.tenant_id = i.tenant_id
    LEFT JOIN public.business_profile bp ON bp.tenant_id = i.tenant_id
   WHERE s.id IS NULL
      OR s.deleted_at IS NOT NULL
      OR COALESCE(s.tax, 0) <> 0
      OR upper(COALESCE(bp.tax_mode, '')) <> 'NONE'
      OR i.grand_total IS DISTINCT FROM ROUND(s."totalAmount"::numeric, 2)
      OR COALESCE(i.round_off, 0) <> 0
      OR COALESCE(i.discount_total, 0) <> 0
      OR EXISTS (SELECT 1 FROM public.sale_items si
                  WHERE si.sale_id = s.id AND si.deleted_at IS NULL
                    AND COALESCE(si.tax_rate, 0) <> 0);
  IF v_bad <> 0 THEN
    RAISE EXCEPTION '% of the 13 rows no longer match a 0-GST bill with the same total; not repairing', v_bad;
  END IF;
END
$pre$;

CREATE TABLE snap.stray_auto_invoice_gst_20270150 AS
SELECT i.id, i.tenant_id, i.taxable_amount, i.tax_total, i.cgst_amount,
       i.sgst_amount, i.igst_amount, i.items, i.grand_total, i.paid_amount,
       i.payment_status, i.updated_at, now() AS snapped_at
  FROM public.invoices i
  JOIN _stray_inv t ON t.id = i.id AND t.tenant_id = i.tenant_id;

INSERT INTO snap.registry (table_name, reason, row_count, expires_at)
VALUES ('stray_auto_invoice_gst_20270150',
        'before 20270150: GST split removed from 13 automatic invoices of 0-GST bills (undo source)',
        13, NULL);

UPDATE public.invoices i
   SET taxable_amount = i.grand_total,
       tax_total      = 0,
       cgst_amount    = 0,
       sgst_amount    = 0,
       igst_amount    = 0,
       items = CASE
         WHEN jsonb_typeof(i.items) = 'array' THEN (
           SELECT COALESCE(jsonb_agg(
                    CASE WHEN jsonb_typeof(e) = 'object' AND e ? 'taxRate'
                         THEN jsonb_set(e, '{taxRate}', '0'::jsonb)
                         ELSE e END
                    ORDER BY ord), '[]'::jsonb)
             FROM jsonb_array_elements(i.items) WITH ORDINALITY AS x(e, ord))
         ELSE i.items END
  FROM _stray_inv t
 WHERE i.id = t.id AND i.tenant_id = t.tenant_id;

DO $post$
DECLARE
  v_left   int;
  v_fixed  int;
  v_moved  int;
  v_rated  int;
BEGIN
  -- No live automatic invoice anywhere carries GST any more.
  SELECT count(*) INTO v_left
    FROM public.invoices i
   WHERE i.sale_id IS NOT NULL AND i.id = 'INV-' || i.sale_id AND i.deleted_at IS NULL
     AND COALESCE(i.cgst_amount, 0) + COALESCE(i.sgst_amount, 0) + COALESCE(i.igst_amount, 0) > 0;

  -- The 13 now read: taxable = total, no tax.
  SELECT count(*) INTO v_fixed
    FROM public.invoices i JOIN snap.stray_auto_invoice_gst_20270150 b ON b.id = i.id
   WHERE i.taxable_amount = i.grand_total AND i.tax_total = 0
     AND i.cgst_amount = 0 AND i.sgst_amount = 0 AND i.igst_amount = 0;

  -- Nothing else on them moved.
  SELECT count(*) INTO v_moved
    FROM public.invoices i JOIN snap.stray_auto_invoice_gst_20270150 b ON b.id = i.id
   WHERE i.grand_total IS DISTINCT FROM b.grand_total
      OR i.paid_amount IS DISTINCT FROM b.paid_amount
      OR i.payment_status IS DISTINCT FROM b.payment_status
      OR jsonb_array_length(COALESCE(i.items, '[]')) <> jsonb_array_length(COALESCE(b.items, '[]'));

  SELECT count(*) INTO v_rated
    FROM public.invoices i JOIN snap.stray_auto_invoice_gst_20270150 b ON b.id = i.id,
         jsonb_array_elements(COALESCE(i.items, '[]')) e
   WHERE jsonb_typeof(e) = 'object' AND COALESCE(NULLIF(e->>'taxRate', ''), '0')::numeric <> 0;

  IF v_left <> 0 OR v_fixed <> 13 OR v_moved <> 0 OR v_rated <> 0 THEN
    RAISE EXCEPTION 'post-check failed: left %, fixed %, moved %, rated lines %',
      v_left, v_fixed, v_moved, v_rated;
  END IF;
END
$post$;
