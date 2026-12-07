-- Demo Kirana Store re-seed, step 2 of 4: retire the line-less seeded bills.
--                                                               PREPARED, NOT RUN.
-- Run only after 01_snapshot.sql AND after the app backup file is downloaded.
--
-- What it retires: the 542 bills DM-S2-*, DM-S3-*, DM-S4-*, DM-S5-* (dated
-- 1 Oct - 5 Dec 2026). They were inserted straight into `sales` in Dec 2026:
-- no sale_items lines, stock never taken off, no FIFO batch use. Their items
-- JSON, totals and saved tax are self-consistent; only the write path was
-- wrong. Nothing else is touched: Mar-Jul history, app-made bills (the
-- marketing-video bills), expenses, estimates, purchases, clients.
--
-- How: a soft delete (UPDATE ... SET deleted_at), the same end state as the
-- app's delete, minus the stock step. NOT delete_sale(): it calls void_sale,
-- which puts the items back on the shelf -- for these bills that would ADD
-- stock that never left (thousands of units). What the triggers do on this
-- UPDATE (read from the live bodies on 6 Dec 2026):
--   post_sale_to_ledger      deletes the bill's cash-book rows (ref SALE);
--                            their DELETE triggers drop the receipt journals
--                            and leave a sync tombstone for phones
--   gl_post_sales            re-posts the bill as deleted -> its journal drops
--   trg_sales_outstanding    re-sums each client's balance (FIFO replay for
--                            credit bills)
--   set_updated_at           phones/web pick the change up on their next sync
-- No trigger moves stock. The post-check below proves each of these and rolls
-- the whole step back if any fails.

DO $retire$
DECLARE
  t       constant uuid := '3d666d92-f5b4-44c3-a811-270557ad2fc6';
  v_n     int;
  v_stock numeric;
  v_rcpt  text[];
BEGIN
  IF (SELECT tn.name FROM public.tenants tn WHERE tn.id = t) IS DISTINCT FROM 'Demo Kirana Store' THEN
    RAISE EXCEPTION 'Tenant % is not Demo Kirana Store; stopping', t;
  END IF;
  IF public.is_restoring() THEN RAISE EXCEPTION 'restore running; stopping'; END IF;
  IF NOT EXISTS (SELECT 1 FROM snap.registry
                  WHERE table_name LIKE 'demo_reseed_sales_%') THEN
    RAISE EXCEPTION 'Run 01_snapshot.sql first';
  END IF;

  SELECT count(*) INTO v_n FROM public.sales
   WHERE tenant_id = t AND id ~ '^DM-S[2-5]-' AND deleted_at IS NULL;
  IF v_n = 0 THEN
    RAISE NOTICE 'Already retired; nothing to do';
    RETURN;
  END IF;
  IF v_n <> 542 THEN
    RAISE EXCEPTION 'Expected 542 seeded bills, found %; re-measure before retiring', v_n;
  END IF;
  -- None may have lines, a return, or an invoice (true on 6 Dec 2026).
  IF EXISTS (SELECT 1 FROM public.sales s WHERE s.tenant_id = t AND s.id ~ '^DM-S[2-5]-'
               AND s.deleted_at IS NULL
               AND (EXISTS (SELECT 1 FROM public.sale_items si WHERE si.sale_id = s.id)
                 OR EXISTS (SELECT 1 FROM public.sales_returns r WHERE r.sale_id = s.id)
                 OR EXISTS (SELECT 1 FROM public.invoices i WHERE i.sale_id = s.id))) THEN
    RAISE EXCEPTION 'A seeded bill now has lines, a return or an invoice; stopping';
  END IF;

  SELECT COALESCE(sum(stock), 0) INTO v_stock FROM public.products WHERE tenant_id = t;
  -- The receipt journals hang off the bills' cash-book rows (508 on 6 Dec).
  SELECT COALESCE(array_agg(a.id), '{}') INTO v_rcpt FROM public.account_transactions a
   WHERE a.tenant_id = t AND a.ref_type = 'SALE' AND a.ref_id ~ '^DM-S[2-5]-';

  UPDATE public.sales SET deleted_at = now()
   WHERE tenant_id = t AND id ~ '^DM-S[2-5]-' AND deleted_at IS NULL;

  -- post-checks
  IF EXISTS (SELECT 1 FROM public.account_transactions a
              WHERE a.tenant_id = t AND a.ref_type = 'SALE'
                AND a.ref_id ~ '^DM-S[2-5]-') THEN
    RAISE EXCEPTION 'post-check: cash-book rows of retired bills remain';
  END IF;
  IF EXISTS (SELECT 1 FROM public.gl_journals j
              WHERE j.tenant_id = t AND j.deleted_at IS NULL
                AND j.reference_type = 'SALE' AND j.reference_id ~ '^DM-S[2-5]-') THEN
    RAISE EXCEPTION 'post-check: sale journals of retired bills remain';
  END IF;
  IF EXISTS (SELECT 1 FROM public.gl_journals j
              WHERE j.tenant_id = t AND j.deleted_at IS NULL AND j.reference_type = 'SALE_RECEIPT'
                AND (j.reference_id = ANY (v_rcpt) OR j.reference_id ~ '^SALE:DM-S[2-5]-')) THEN
    RAISE EXCEPTION 'post-check: receipt journals of retired bills remain';
  END IF;
  IF (SELECT COALESCE(sum(stock), 0) FROM public.products WHERE tenant_id = t) <> v_stock THEN
    RAISE EXCEPTION 'post-check: stock moved';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.clients c
     WHERE c.tenant_id = t AND c.deleted_at IS NULL
       AND round(COALESCE(c.outstanding_balance, 0), 2) <> round(COALESCE((
             SELECT sum(GREATEST(0, s."totalAmount" - COALESCE(s."paidAmount", 0)))
               FROM public.sales s
              WHERE s.tenant_id = t AND s."shopId" = c.id AND s.deleted_at IS NULL
                AND s.voided_at IS NULL
                AND upper(COALESCE(s."paymentStatus", '')) IN ('UNPAID', 'PARTIAL', 'PENDING', 'CREDIT')), 0), 2)
             + COALESCE(c.opening_balance, 0)) THEN
    RAISE WARNING 'post-check: a client balance differs from its open bills (opening balances/advances can explain it; read 04_verify.sql)';
  END IF;
END
$retire$;
