-- DEV-ONLY. Do not run on production.
-- Applied to DEV (tiywdsbaymrnqmlkxupj) on 6 Dec 2026 through the Supabase MCP
-- apply_migration, one migration per section below, each all-or-nothing.
-- Purpose: bring DEV's rules to production's (lmviftlynuhopzmvaxeu) as of 6 Dec 2026
-- for migrations 20270132-20270136, 20270141, 20270142, 20270146.
-- Comments outside function bodies are abbreviated relative to what was sent;
-- all executable statements and every function body are exactly what ran.
--
-- Result per file:
--   20270132 collections_are_receipts  - copied (method b). DEV had the 2 Dec version
--            (20270104_collections_are_receipts): 3 of 4 columns already existed and
--            all 9 "before" md5s differed. Bodies = the file's text; post-check proves
--            each equals prod's current pg_get_functiondef (settle_client_payment and
--            settle_sale_payment equal 20270141's "before" md5, then patched below).
--            Added client_payments.for_bills; stale overloads settle_client_payment
--            8-arg and settle_sale_payment 5-arg dropped.
--   20270133 caller_may                - copied (method b): existed on DEV (2 Dec).
--   20270134 delete_sale_refusals      - copied (method b): DEV had the 2 Dec body.
--   20270135 client_delete_needs_settled - copied (method b): function + trigger existed
--            (trigger already identical to prod); body brought to prod's 20270135 body.
--   20270142 client_delete_counts_opening_balance - applied STRICTLY as written.
--   20270136 delete_purchase           - STOPPED (method c), nothing applied: its guard pins
--            prod bodies of post_purchase_to_ledger, gl_post_purchases, process_purchase
--            (21-arg), purchase_paid_at_counter and adjust_inventory_atomic (12-arg). On DEV
--            the purchase family is the DEV-only paid-account shape (process_purchase 23-arg,
--            different ledger triggers, no purchase_paid_at_counter). DEV keeps its own
--            2 Dec delete_purchase.
--   20270141 close_access_holes_2_shop_check - 31 of 42 patched by the file's own logic
--            (strict per item) + convert_sale_to_invoice; 3 copied from prod's current
--            definition (adjust_inventory_atomic: 11-arg dropped, 12-arg created;
--            get_account_balances, get_supplier_owed: created); 8 NOT touched (DEV-only
--            parameter shapes: edit_purchase, edit_purchase_bill, edit_supplier_payment,
--            issue_invoice_number, process_purchase, reconcile_purchase_money,
--            settle_purchase_payment; and delete_purchase, see 20270136).
--   20270146 close_access_holes_3_six_shop_checks - 5 of 6 patched by the file's own logic;
--            void_sale copied from prod's current definition (DEV had the 2 Dec body).
-- Bodies copied from prod (method b): every function of 20270132-20270135, plus
-- adjust_inventory_atomic, get_account_balances, get_supplier_owed, void_sale.

-- ============ 1. dev_copy_20270132_collections_are_receipts ============
-- DEV copy (method b): DEV holds an earlier 2 Dec version of this migration
-- (20270104_collections_are_receipts), so the production "before" md5s cannot
-- match. Bodies below are this file's text; the post-check asserts each one is
-- byte-identical to production's current pg_get_functiondef (or, for the two
-- that 20270141 patches next, to 20270141's own "before" md5).
DO $guard$
BEGIN
  IF to_regprocedure('public.settle_client_payment(text,uuid,text,numeric,date,text,text,text)') IS NULL
     OR to_regprocedure('public.settle_sale_payment(text,numeric,uuid,text,date)') IS NULL
     OR (SELECT count(*) FROM pg_proc WHERE proname IN ('settle_sale_payment','settle_client_payment') AND pronamespace = 'public'::regnamespace) <> 2 THEN
    RAISE EXCEPTION 'DEV is not in the expected shape (settle_client_payment 8-arg, settle_sale_payment 5-arg, one each)';
  END IF;
  IF (SELECT string_agg(column_name || ':' || data_type || ':' || COALESCE(column_default, ''), ',' ORDER BY column_name)
        FROM information_schema.columns WHERE table_schema = 'public'
         AND ((table_name = 'sales' AND column_name = 'receipt_paid')
           OR (table_name = 'client_payments' AND column_name IN ('allocated_to', 'for_sale_id', 'for_bills'))))
     IS DISTINCT FROM 'allocated_to:jsonb:,for_sale_id:text:,receipt_paid:numeric:0' THEN
    RAISE EXCEPTION 'DEV columns are not the expected earlier shape';
  END IF;
END
$guard$;

-- ── columns ─────────────────────────────────────────────────────────────────
-- All nullable: a backup taken before this migration restores them as NULL
-- (no receipt money, an old receipt), which is exactly what those rows were.
ALTER TABLE public.client_payments ADD COLUMN for_bills    text[];
-- allocated_to, for_sale_id, sales.receipt_paid already exist on DEV with the same type/default (checked above).

COMMENT ON COLUMN public.client_payments.allocated_to IS
  'Bills this receipt''s money is on, [{sale_id, amount}], written only by _fifo_replay_client_payments. NULL = a receipt recorded before 20270132 (pays credit bills only).';
COMMENT ON COLUMN public.client_payments.for_sale_id IS
  'The bill a one-bill Record payment was made against; the replay fills it first.';
COMMENT ON COLUMN public.client_payments.for_bills IS
  'The bills ticked on Collect payment, in the order given (settle_client_payment p_bills); the replay fills them first, then the oldest bill.';
COMMENT ON COLUMN public.sales.receipt_paid IS
  'The part of paidAmount put there by client_payments receipts (written only by _fifo_replay_client_payments). paidAmount - receipt_paid is the bill''s own money (counter, old collections).';

CREATE INDEX IF NOT EXISTS client_payments_new_receipts_idx
  ON public.client_payments (tenant_id, client_id)
  WHERE allocated_to IS NOT NULL AND deleted_at IS NULL;

-- ── the replay ──────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public._fifo_replay_client_payments(p_tenant_id uuid, p_client_id text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
-- collections_are_receipts (20270132)
-- credit_part_payment_is_a_payment (20270101)
DECLARE
  v_prev_flag  text := COALESCE(current_setting('app.fifo_replay', true), '');
  v_ids        text[];
  v_total      numeric[];
  v_credit     boolean[];
  v_base       numeric[];   -- old money on the bill (credit: old receipts; other: its own)
  v_new        numeric[];   -- new receipts' money on the bill
  v_paid       numeric[];
  v_status     text[];
  v_rpaid      numeric[];
  v_n          int;
  i            int;
  v_pool       numeric;
  v_take       numeric;
  v_left       numeric;
  v_alloc      jsonb;
  v_target     numeric;
  v_tstatus    text;
  pay          record;
  v_bill       text;
BEGIN
  IF p_client_id IS NULL OR p_tenant_id IS NULL THEN RETURN; END IF;

  -- A "shopId" that is not a client of this shop can hold no payments
  -- (client_payments.client_id references clients): nothing to allocate, and
  -- a paid amount on such a bill is left as it was written.
  IF NOT EXISTS (SELECT 1 FROM public.clients
                  WHERE id = p_client_id AND tenant_id = p_tenant_id) THEN
    PERFORM public._recalc_outstanding_for_client(p_tenant_id, p_client_id);
    RETURN;
  END IF;

  -- The sales and payments triggers stand aside for the replay's own writes.
  PERFORM set_config('app.fifo_replay', 'on', true);

  -- The client's live bills, oldest first.
  SELECT array_agg(s.id ORDER BY s.date ASC, s.created_at ASC, s.id ASC),
         array_agg(ROUND(COALESCE(s."totalAmount", 0)::numeric, 2) ORDER BY s.date ASC, s.created_at ASC, s.id ASC),
         array_agg((s."paymentMethod" = 'CREDIT') ORDER BY s.date ASC, s.created_at ASC, s.id ASC),
         array_agg(CASE
             WHEN s."paymentMethod" = 'CREDIT' THEN 0
             -- A non-credit bill with no receipt money that is not open (PAID,
             -- COMPLETED, a legacy cash sale with no paidAmount...) is settled:
             -- receipts never land on it.
             WHEN COALESCE(s.receipt_paid, 0) = 0
                  AND UPPER(COALESCE(s."paymentStatus", '')) NOT IN ('UNPAID','PARTIAL','PENDING','CREDIT')
               THEN ROUND(COALESCE(s."totalAmount", 0)::numeric, 2)
             ELSE LEAST(ROUND(COALESCE(s."totalAmount", 0)::numeric, 2),
                        GREATEST(0, ROUND((COALESCE(s."paidAmount", 0) - COALESCE(s.receipt_paid, 0))::numeric, 2)))
           END ORDER BY s.date ASC, s.created_at ASC, s.id ASC),
         array_agg(COALESCE(s."paidAmount", 0) ORDER BY s.date ASC, s.created_at ASC, s.id ASC),
         array_agg(s."paymentStatus" ORDER BY s.date ASC, s.created_at ASC, s.id ASC),
         array_agg(COALESCE(s.receipt_paid, 0) ORDER BY s.date ASC, s.created_at ASC, s.id ASC)
    INTO v_ids, v_total, v_credit, v_base, v_paid, v_status, v_rpaid
    FROM public.sales s
   WHERE s.tenant_id = p_tenant_id
     AND s."shopId"  = p_client_id
     AND s.deleted_at IS NULL
     AND s.voided_at  IS NULL;

  v_n := COALESCE(array_length(v_ids, 1), 0);
  v_new := array_fill(0::numeric, ARRAY[GREATEST(v_n, 1)]);

  -- 1. Old receipts over credit bills, oldest first (the allocation as it was).
  SELECT COALESCE(SUM(amount), 0) INTO v_pool
    FROM public.client_payments
   WHERE tenant_id = p_tenant_id AND client_id = p_client_id
     AND deleted_at IS NULL AND allocated_to IS NULL;

  FOR i IN 1..v_n LOOP
    IF v_credit[i] THEN
      v_take := LEAST(v_pool, v_total[i]);
      IF v_take < 0 THEN v_take := 0; END IF;
      v_base[i] := v_take;
      v_pool := v_pool - v_take;
    END IF;
  END LOOP;

  -- 2. New receipts, oldest first: the bill each names, then oldest bill first.
  FOR pay IN
    SELECT id, amount, for_sale_id, for_bills, allocated_to
      FROM public.client_payments
     WHERE tenant_id = p_tenant_id AND client_id = p_client_id
       AND deleted_at IS NULL AND allocated_to IS NOT NULL
     ORDER BY date ASC, created_at ASC, id ASC
  LOOP
    v_left  := GREATEST(0, ROUND(COALESCE(pay.amount, 0)::numeric, 2));
    v_alloc := '[]'::jsonb;

    -- The bills the receipt names, in order: the one bill of a Record
    -- payment (for_sale_id), or the bills ticked on Collect payment
    -- (for_bills). A named bill that is no longer live is skipped.
    FOREACH v_bill IN ARRAY (CASE WHEN pay.for_sale_id IS NOT NULL THEN ARRAY[pay.for_sale_id] ELSE ARRAY[]::text[] END
                             || COALESCE(pay.for_bills, ARRAY[]::text[])) LOOP
      EXIT WHEN v_left <= 0;
      i := array_position(v_ids, v_bill);
      CONTINUE WHEN i IS NULL;
      v_take := LEAST(v_left, v_total[i] - v_base[i] - v_new[i]);
      CONTINUE WHEN v_take <= 0;
      v_new[i] := v_new[i] + v_take;
      v_left   := v_left - v_take;
      IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_alloc) e WHERE e->>'sale_id' = v_ids[i]) THEN
        SELECT COALESCE(jsonb_agg(CASE WHEN e->>'sale_id' = v_ids[i]
                 THEN jsonb_build_object('sale_id', v_ids[i], 'amount', (e->>'amount')::numeric + v_take)
                 ELSE e END), '[]'::jsonb)
          INTO v_alloc FROM jsonb_array_elements(v_alloc) e;
      ELSE
        v_alloc := v_alloc || jsonb_build_object('sale_id', v_ids[i], 'amount', v_take);
      END IF;
    END LOOP;

    FOR i IN 1..v_n LOOP
      EXIT WHEN v_left <= 0;
      v_take := LEAST(v_left, v_total[i] - v_base[i] - v_new[i]);
      CONTINUE WHEN v_take <= 0;
      v_new[i] := v_new[i] + v_take;
      v_left   := v_left - v_take;
      -- One entry per bill: a pinned bill topped up again merges.
      IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_alloc) e WHERE e->>'sale_id' = v_ids[i]) THEN
        SELECT COALESCE(jsonb_agg(CASE WHEN e->>'sale_id' = v_ids[i]
                 THEN jsonb_build_object('sale_id', v_ids[i], 'amount', (e->>'amount')::numeric + v_take)
                 ELSE e END), '[]'::jsonb)
          INTO v_alloc FROM jsonb_array_elements(v_alloc) e;
      ELSE
        v_alloc := v_alloc || jsonb_build_object('sale_id', v_ids[i], 'amount', v_take);
      END IF;
    END LOOP;

    IF pay.allocated_to IS DISTINCT FROM v_alloc THEN
      UPDATE public.client_payments
         SET allocated_to = v_alloc
       WHERE id = pay.id AND tenant_id = p_tenant_id;
    END IF;
  END LOOP;

  -- 3. Write the bills that change.
  FOR i IN 1..v_n LOOP
    v_target := v_base[i] + v_new[i];
    IF v_credit[i] THEN
      v_tstatus := CASE WHEN v_target >= v_total[i] THEN 'PAID'
                        WHEN v_target > 0 THEN 'PARTIAL' ELSE 'UNPAID' END;
    ELSIF v_new[i] = 0 AND v_rpaid[i] = 0 THEN
      CONTINUE;  -- a non-credit bill no receipt touches: never written here
    ELSE
      v_tstatus := CASE WHEN v_target >= v_total[i] THEN 'PAID'
                        WHEN v_target > 0 THEN 'PARTIAL' ELSE 'UNPAID' END;
    END IF;

    IF v_paid[i] IS DISTINCT FROM v_target
       OR v_status[i] IS DISTINCT FROM v_tstatus
       OR v_rpaid[i] IS DISTINCT FROM v_new[i] THEN
      UPDATE public.sales
         SET "paidAmount" = v_target, "paymentStatus" = v_tstatus, receipt_paid = v_new[i]
       WHERE id = v_ids[i] AND tenant_id = p_tenant_id;
    END IF;

    -- The bill's invoices carry its paid amount too: the automatic one
    -- ('INV-' || bill) as before, and a live GST invoice issued for it.
    UPDATE public.invoices
       SET paid_amount = v_target, payment_status = v_tstatus
     WHERE tenant_id = p_tenant_id
       AND (id = 'INV-' || v_ids[i] OR (sale_id = v_ids[i] AND deleted_at IS NULL))
       AND (paid_amount IS DISTINCT FROM v_target OR payment_status IS DISTINCT FROM v_tstatus);
  END LOOP;

  -- 4. A voided or deleted bill gives its receipt money back (the receipts
  --    above have already re-spread it). Its own money and status stay.
  UPDATE public.sales s
     SET "paidAmount" = GREATEST(0, COALESCE(s."paidAmount", 0) - s.receipt_paid),
         receipt_paid = 0
   WHERE s.tenant_id = p_tenant_id
     AND s."shopId"  = p_client_id
     AND s.receipt_paid <> 0
     AND (s.deleted_at IS NOT NULL OR s.voided_at IS NOT NULL);

  -- The old reset also cleared the invoices of voided credit sales.
  UPDATE public.invoices i
  SET paid_amount = 0, payment_status = 'UNPAID'
  FROM public.sales s
  WHERE i.id         = 'INV-' || s.id
    AND i.tenant_id  = p_tenant_id
    AND s.tenant_id  = p_tenant_id
    AND s."shopId"   = p_client_id
    AND s."paymentMethod" = 'CREDIT'
    AND s.deleted_at IS NULL
    AND s.voided_at  IS NOT NULL
    AND (i.paid_amount IS DISTINCT FROM 0 OR i.payment_status IS DISTINCT FROM 'UNPAID');

  -- Recompute clients.outstanding_balance.
  PERFORM public._recalc_outstanding_for_client(p_tenant_id, p_client_id);

  PERFORM set_config('app.fifo_replay', v_prev_flag, true);
END;
$function$;

ALTER FUNCTION public._fifo_replay_client_payments(uuid,text) VOLATILE;
REVOKE ALL ON FUNCTION public._fifo_replay_client_payments(uuid,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._fifo_replay_client_payments(uuid,text) TO service_role;

-- ── the balance: new receipts on non-credit bills are not an advance ────────
CREATE OR REPLACE FUNCTION public._client_balance(p_tenant_id uuid, p_client_id text)
 RETURNS numeric
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- collections_are_receipts (20270132)
-- return_credit_in_client_balance (20270102)
DECLARE
  v_owed    numeric;
  v_pool    numeric;
  v_alloc   numeric;
  v_ralloc  numeric;
  v_returns numeric;
BEGIN
  IF p_client_id IS NULL OR p_tenant_id IS NULL THEN RETURN NULL; END IF;

  -- Dues: unpaid remainder across ALL active sales.
  SELECT COALESCE(SUM(GREATEST(0,
              COALESCE(s."totalAmount",0) - COALESCE(s."paidAmount",0))), 0)
    INTO v_owed
  FROM public.sales s
  WHERE s.tenant_id = p_tenant_id
    AND s."shopId"  = p_client_id
    AND s.deleted_at IS NULL
    AND s.voided_at  IS NULL
    AND UPPER(COALESCE(s."paymentStatus",'')) IN ('UNPAID','PARTIAL','PENDING','CREDIT');

  -- Advance: payment pool not yet consumed by bills.
  SELECT COALESCE(SUM(amount), 0) INTO v_pool
  FROM public.client_payments
  WHERE tenant_id = p_tenant_id AND client_id = p_client_id AND deleted_at IS NULL;

  SELECT COALESCE(SUM(LEAST(COALESCE(s."paidAmount",0), COALESCE(s."totalAmount",0))), 0)
    INTO v_alloc
  FROM public.sales s
  WHERE s.tenant_id = p_tenant_id
    AND s."shopId"  = p_client_id
    AND s."paymentMethod" = 'CREDIT'
    AND s.deleted_at IS NULL
    AND s.voided_at  IS NULL;

  -- What new receipts put on non-credit bills (0 before 20270132).
  SELECT COALESCE(SUM(s.receipt_paid), 0)
    INTO v_ralloc
  FROM public.sales s
  WHERE s.tenant_id = p_tenant_id
    AND s."shopId"  = p_client_id
    AND s."paymentMethod" IS DISTINCT FROM 'CREDIT'
    AND s.receipt_paid <> 0
    AND s.deleted_at IS NULL
    AND s.voided_at  IS NULL;

  -- Return credit: returns booked to this client's account (the GL credits
  -- Receivables for them), not deleted, whose bill -- if they name one -- is
  -- still live. A voided or deleted bill already left the balance whole.
  SELECT COALESCE(SUM(COALESCE(r.total_amount, 0)), 0)
    INTO v_returns
  FROM public.sales_returns r
  LEFT JOIN public.sales s ON s.id = r.sale_id AND s.tenant_id = r.tenant_id
  WHERE r.tenant_id = p_tenant_id
    AND r.client_id = p_client_id
    AND r.deleted_at IS NULL
    AND (s.id IS NULL OR (s.deleted_at IS NULL AND s.voided_at IS NULL));

  RETURN ROUND(v_owed - GREATEST(0, v_pool - v_alloc - v_ralloc) - v_returns, 2);
END;
$function$;

ALTER FUNCTION public._client_balance(uuid,text) STABLE;
REVOKE ALL ON FUNCTION public._client_balance(uuid,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._client_balance(uuid,text) TO service_role;

-- ── the payments trigger stands aside for the replay's own writes ───────────
CREATE OR REPLACE FUNCTION public._trg_payments_recalc_outstanding()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
-- collections_are_receipts (20270132)
DECLARE
  v_client_id text;
  v_tenant_id uuid;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  -- The replay writing a receipt's allocated_to: it is already running.
  IF COALESCE(current_setting('app.fifo_replay', true), '') = 'on' THEN
    RETURN NULL;
  END IF;

  IF TG_OP = 'DELETE' THEN
    v_client_id := OLD.client_id;
    v_tenant_id := OLD.tenant_id;
  ELSIF TG_OP = 'INSERT' THEN
    v_client_id := NEW.client_id;
    v_tenant_id := NEW.tenant_id;
  ELSE -- UPDATE
    v_client_id := NEW.client_id;
    v_tenant_id := NEW.tenant_id;
    -- Client changed → replay old side too.
    IF OLD.client_id IS DISTINCT FROM NEW.client_id THEN
      PERFORM public._fifo_replay_client_payments(OLD.tenant_id, OLD.client_id);
    END IF;
  END IF;

  -- Always do full FIFO replay: sales.paidAmount + invoices.paid_amount +
  -- clients.outstanding_balance all stay in sync on every payment change.
  PERFORM public._fifo_replay_client_payments(v_tenant_id, v_client_id);
  RETURN NULL;
END;
$function$;

ALTER FUNCTION public._trg_payments_recalc_outstanding() VOLATILE;
-- Grants left as production has them (CREATE OR REPLACE keeps them).

-- ── the GL trigger: an allocated_to write by the replay is not a new posting ─
CREATE OR REPLACE FUNCTION public.gl_post_client_payments()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- collections_are_receipts (20270132)
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;
  -- The replay only writes allocated_to: no money changed.
  IF TG_OP = 'UPDATE' AND COALESCE(current_setting('app.fifo_replay', true), '') = 'on' THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'DELETE' THEN
    PERFORM public.gl_drop_source_journal(OLD.tenant_id, 'PAYMENT', OLD.id::text);
    RETURN OLD;
  END IF;
  PERFORM public.gl_post_client_payment_row(NEW);
  RETURN NEW;
END
$function$;

ALTER FUNCTION public.gl_post_client_payments() VOLATILE;
-- Grants left as production has them (CREATE OR REPLACE keeps them).

-- ── the sales trigger: receipt money on a non-credit bill re-allocates ──────
CREATE OR REPLACE FUNCTION public._trg_sales_recalc_outstanding()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- collections_are_receipts (20270132)
-- credit_part_payment_is_a_payment (20270101)
DECLARE
  v_replay  boolean := false;
  v_changed boolean := false;
  v_spread  boolean := false;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  -- The replay's own writes: it re-sums the balance itself when it is done.
  IF COALESCE(current_setting('app.fifo_replay', true), '') = 'on' THEN
    RETURN NULL;
  END IF;

  IF TG_OP = 'INSERT' THEN
    v_spread := NEW."shopId" IS NOT NULL AND EXISTS (
      SELECT 1 FROM public.client_payments cp
       WHERE cp.tenant_id = NEW.tenant_id AND cp.client_id = NEW."shopId"
         AND cp.allocated_to IS NOT NULL AND cp.deleted_at IS NULL);
    IF NEW."shopId" IS NOT NULL AND (NEW."paymentMethod" = 'CREDIT' OR v_spread) THEN
      PERFORM public._fifo_replay_client_payments(NEW.tenant_id, NEW."shopId");
    ELSE
      PERFORM public._recalc_outstanding_for_client(NEW.tenant_id, NEW."shopId");
    END IF;
  ELSIF TG_OP = 'DELETE' THEN
    IF OLD."shopId" IS NOT NULL
       AND (OLD."paymentMethod" = 'CREDIT' OR COALESCE(OLD.receipt_paid, 0) <> 0) THEN
      PERFORM public._fifo_replay_client_payments(OLD.tenant_id, OLD."shopId");
    ELSE
      PERFORM public._recalc_outstanding_for_client(OLD.tenant_id, OLD."shopId");
    END IF;
  ELSE
    v_changed := OLD."totalAmount"   IS DISTINCT FROM NEW."totalAmount"
              OR OLD."shopId"        IS DISTINCT FROM NEW."shopId"
              OR OLD."paymentMethod" IS DISTINCT FROM NEW."paymentMethod"
              OR OLD.date            IS DISTINCT FROM NEW.date
              OR OLD.created_at      IS DISTINCT FROM NEW.created_at
              OR (OLD.deleted_at IS NULL) <> (NEW.deleted_at IS NULL)
              OR (OLD.voided_at  IS NULL) <> (NEW.voided_at  IS NULL);
    v_replay := (OLD."paymentMethod" = 'CREDIT' OR NEW."paymentMethod" = 'CREDIT') AND v_changed;

    -- A non-credit bill: when receipt money is or may be on it, a change to
    -- the bill or to its own paid amount re-spreads the client's receipts.
    IF NOT v_replay
       AND (v_changed
            OR OLD."paidAmount"    IS DISTINCT FROM NEW."paidAmount"
            OR OLD."paymentStatus" IS DISTINCT FROM NEW."paymentStatus") THEN
      v_replay := COALESCE(OLD.receipt_paid, 0) <> 0 OR COALESCE(NEW.receipt_paid, 0) <> 0
        OR EXISTS (SELECT 1 FROM public.client_payments cp
                    WHERE cp.tenant_id = NEW.tenant_id
                      AND cp.client_id IN (NEW."shopId", OLD."shopId")
                      AND cp.allocated_to IS NOT NULL AND cp.deleted_at IS NULL);
    END IF;

    IF v_replay THEN
      PERFORM public._fifo_replay_client_payments(NEW.tenant_id, NEW."shopId");
      IF OLD."shopId" IS DISTINCT FROM NEW."shopId" THEN
        PERFORM public._fifo_replay_client_payments(OLD.tenant_id, OLD."shopId");
      END IF;
    ELSE
      PERFORM public._recalc_outstanding_for_client(NEW.tenant_id, NEW."shopId");
      IF OLD."shopId" IS DISTINCT FROM NEW."shopId" THEN
        PERFORM public._recalc_outstanding_for_client(OLD.tenant_id, OLD."shopId");
      END IF;
    END IF;
  END IF;
  RETURN NULL;
END;
$function$;

ALTER FUNCTION public._trg_sales_recalc_outstanding() VOLATILE;
-- Grants left as production has them (CREATE OR REPLACE keeps them).

-- ── post_sale_to_ledger: a bill posts its own money, never a receipt's ─────
-- The 20270109 body (md5 d1800028...) with the two lines that read paidAmount
-- changed to read paidAmount - receipt_paid. Nothing else differs.
CREATE OR REPLACE FUNCTION public.post_sale_to_ledger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- collections_are_receipts (20270132)
-- ledger_accounts_provisioned_once (20270109)
DECLARE
  v_method   text    := UPPER(COALESCE(NEW."paymentMethod", 'CASH'));
  v_want     text;
  v_acc      record;
  v_amount   numeric := COALESCE(NEW."paidAmount", 0) - COALESCE(NEW.receipt_paid, 0);
  v_delta    numeric;
  v_when     date;
  v_new_id   text;
  v_first    boolean;
  v_edited   boolean;
  v_coll     text    := NULLIF(UPPER(TRIM(COALESCE(current_setting('app.collection_method', true), ''))), '');
  v_cmethod  text;
  v_coll_sum numeric;
BEGIN
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF NEW.deleted_at IS NOT NULL THEN
      DELETE FROM account_transactions
       WHERE ref_type='SALE' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id;
      RETURN NEW;
    END IF;

    -- Receipt money on the bill is posted by its client_payments row, so
    -- only the bill's own money counts.
    v_delta  := v_amount - (COALESCE(OLD."paidAmount", 0) - COALESCE(OLD.receipt_paid, 0));
    v_edited := UPPER(COALESCE(OLD."paymentMethod",'CASH')) <> v_method
                OR COALESCE(OLD.date,'') <> COALESCE(NEW.date,'');

    IF NOT v_edited AND v_delta = 0 THEN
      RETURN NEW;
    END IF;

    IF NOT v_edited AND v_delta > 0 AND v_method <> 'CREDIT' THEN
      v_when    := COALESCE(NULLIF(NEW."lastPaymentDate",'')::date, NEW.date::date, CURRENT_DATE);
      v_cmethod := COALESCE(v_coll, v_method);

      SELECT * INTO v_acc FROM accounts
       WHERE tenant_id = NEW.tenant_id AND deleted_at IS NULL
         AND type = CASE v_cmethod WHEN 'CASH' THEN 'CASH'
                                   WHEN 'UPI'  THEN 'UPI' ELSE 'BANK' END
       ORDER BY is_default DESC, created_at ASC LIMIT 1;
      IF v_acc IS NULL THEN
        SELECT * INTO v_acc FROM accounts
         WHERE tenant_id = NEW.tenant_id AND deleted_at IS NULL AND type <> 'LOAN'
         ORDER BY is_default DESC, created_at ASC LIMIT 1;
      END IF;
      IF v_acc IS NULL THEN
        -- No account at all: create the default one, as a sale does, rather
        -- than refuse the collection.
        SELECT * INTO v_acc FROM public.ledger_account_provision(
          NEW.tenant_id,
          CASE v_cmethod WHEN 'CASH' THEN 'CASH' WHEN 'UPI' THEN 'UPI' ELSE 'BANK' END,
          'post_sale_to_ledger');
      END IF;

      INSERT INTO account_transactions
        (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note, location_id)
      VALUES ('ATX-' || substr(md5(NEW.id || v_when::text || v_delta::text || now()::text || clock_timestamp()::text), 1, 12),
              NEW.tenant_id, COALESCE(v_acc.linked_bank_account_id, v_acc.id),
              v_when, 'IN', v_delta, v_cmethod, 'SALE', NEW.id, 'Collection on sale',
              NEW.location_id);
      RETURN NEW;
    END IF;

    SELECT COALESCE(SUM(amount), 0) INTO v_coll_sum
      FROM account_transactions
     WHERE ref_type='SALE' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id
       AND note = 'Collection on sale';

    IF v_method = 'CREDIT' OR v_amount < v_coll_sum THEN
      DELETE FROM account_transactions
       WHERE ref_type='SALE' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id;
    ELSE
      DELETE FROM account_transactions
       WHERE ref_type='SALE' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id
         AND note IS DISTINCT FROM 'Collection on sale';
      v_amount := v_amount - v_coll_sum;
    END IF;
  END IF;

  IF v_method = 'CREDIT' OR v_amount <= 0 THEN RETURN NEW; END IF;

  IF TG_OP = 'INSERT' AND EXISTS (
       SELECT 1 FROM account_transactions
        WHERE ref_type='SALE' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id) THEN
    RETURN NEW;
  END IF;

  v_want := CASE v_method WHEN 'CASH' THEN 'CASH' WHEN 'UPI' THEN 'UPI' ELSE 'BANK' END;

  SELECT * INTO v_acc FROM accounts
   WHERE tenant_id = NEW.tenant_id AND deleted_at IS NULL AND type = v_want
   ORDER BY is_default DESC, created_at ASC LIMIT 1;
  IF v_acc IS NULL THEN
    SELECT * INTO v_acc FROM accounts
     WHERE tenant_id = NEW.tenant_id AND deleted_at IS NULL AND type <> 'LOAN'
     ORDER BY is_default DESC, created_at ASC LIMIT 1;
  END IF;

  IF v_acc IS NULL THEN
    SELECT * INTO v_acc FROM public.ledger_account_provision(NEW.tenant_id, v_want, 'post_sale_to_ledger');
  END IF;

  INSERT INTO account_transactions
    (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note, location_id)
  VALUES ('ATX-' || substr(md5(NEW.id || now()::text || clock_timestamp()::text), 1, 12),
          NEW.tenant_id, COALESCE(v_acc.linked_bank_account_id, v_acc.id),
          COALESCE(NEW.date::date, CURRENT_DATE), 'IN', v_amount, v_method, 'SALE', NEW.id,
          CASE WHEN TG_OP='UPDATE' THEN 'POS sale (edited)' ELSE 'POS sale' END,
          NEW.location_id);
  RETURN NEW;
END $function$;

ALTER FUNCTION public.post_sale_to_ledger() VOLATILE;
-- Grants left as production has them (CREATE OR REPLACE keeps them).

-- ── settle_client_payment: one receipt for the whole amount ─────────────────
-- Owner-approved (6 Dec): "Collect payment with bills ticked" is decided here,
-- not on the phone. New optional last parameter p_bills text[]: the ticked
-- bills, in the order to fill them. Each entry may be a sale id, 'SALE:' ||
-- sale id, or an invoice id (its bill is used). The receipt fills them in that
-- order, each up to what it still owes; what is left is spread like any
-- collection (oldest open bill first, then an advance), because the money was
-- received and must be recorded once: refusing would only make the cashier
-- redo the sum. Refused, nothing written: an id that is not a bill of this
-- shop (BILL_NOT_FOUND; another shop's bill reads the same), a bill of
-- another client (BILL_OF_ANOTHER_CLIENT), a voided or deleted bill
-- (BILL_NOT_LIVE), an invoice with no bill behind it (INVOICE_HAS_NO_BILL;
-- none exist on production today, and receipt money lives on bills only).
--
-- Adding the parameter makes a new signature: the 8-argument one is dropped
-- here and its grants copied. Installed apps call it by name with the eight
-- old parameters; PostgREST resolves that to this function (p_bills
-- defaults to NULL), which then behaves as the untargeted collection.
--
-- Resend (p_id, processed_ops, as before): a second call with the same p_id
-- writes nothing and answers with the receipt as it now stands
-- (duplicate: true, payment_id, on_bills).
DROP FUNCTION public.settle_client_payment(text, uuid, text, numeric, date, text, text, text);

CREATE FUNCTION public.settle_client_payment(p_id text, p_tenant_id uuid, p_client_id text, p_amount numeric, p_date date, p_method text DEFAULT 'CASH'::text, p_notes text DEFAULT NULL::text, p_recorded_by text DEFAULT NULL::text, p_bills text[] DEFAULT NULL::text[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- collections_are_receipts (20270132)
DECLARE
  v_alloc     jsonb;
  v_allocated numeric := 0;
  v_amount    numeric;
  v_bills     text[] := ARRAY[]::text[];
  v_raw       text;
  v_sale_id   text;
  v_sale      record;
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  IF UPPER(COALESCE(p_method, '')) IN ('CREDIT', 'CREDIT_SALE', 'UDHAAR') THEN
    RAISE EXCEPTION 'Choose how the money was paid (Cash, UPI or Bank). "%" is not a payment method.', p_method
      USING ERRCODE = '22023';
  END IF;

  -- A resend of the same op id (desktop outbox, phone queue) records nothing
  -- and answers with the receipt the first call wrote.
  INSERT INTO public.processed_ops (fn, op_id, tenant_id)
  VALUES ('settle_client_payment', p_id, p_tenant_id)
  ON CONFLICT DO NOTHING;
  IF NOT FOUND THEN
    SELECT amount, allocated_to INTO v_amount, v_alloc
      FROM public.client_payments
     WHERE id = p_id AND tenant_id = p_tenant_id AND deleted_at IS NULL;
    IF NOT FOUND THEN
      RETURN jsonb_build_object('duplicate', true, 'allocated', 0, 'unallocated', 0, 'cash_sale_portion', 0, 'payment_row_amount', 0);
    END IF;
    SELECT COALESCE(SUM((e->>'amount')::numeric), 0) INTO v_allocated
      FROM jsonb_array_elements(COALESCE(v_alloc, '[]'::jsonb)) e;
    RETURN jsonb_build_object(
      'duplicate',          true,
      'allocated',          v_allocated,
      'unallocated',        v_amount - v_allocated,
      'cash_sale_portion',  0,
      'payment_row_amount', v_amount,
      'payment_id',         p_id,
      'on_bills',           COALESCE(v_alloc, '[]'::jsonb)
    );
  END IF;

  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'amount must be positive';
  END IF;

  -- The ticked bills, resolved to bills of this client, in order, once each.
  FOREACH v_raw IN ARRAY COALESCE(p_bills, ARRAY[]::text[]) LOOP
    CONTINUE WHEN NULLIF(TRIM(v_raw), '') IS NULL;
    v_sale_id := CASE WHEN v_raw LIKE 'SALE:%' THEN substr(v_raw, 6) ELSE v_raw END;
    SELECT s.id, s."shopId", s.deleted_at, s.voided_at INTO v_sale
      FROM public.sales s WHERE s.id = v_sale_id AND s.tenant_id = p_tenant_id;
    IF NOT FOUND THEN
      SELECT i.sale_id INTO v_sale_id
        FROM public.invoices i
       WHERE i.id = v_raw AND i.tenant_id = p_tenant_id AND i.deleted_at IS NULL;
      IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE = '22023',
          MESSAGE = format('Bill %s was not found in this shop. Refresh the list and tick the bills again.', v_raw),
          HINT = 'BILL_NOT_FOUND';
      END IF;
      IF v_sale_id IS NULL THEN
        RAISE EXCEPTION USING ERRCODE = '22023',
          MESSAGE = format('Invoice %s has no bill behind it, so a payment cannot be put on it. Collect without ticking it.', v_raw),
          HINT = 'INVOICE_HAS_NO_BILL';
      END IF;
      SELECT s.id, s."shopId", s.deleted_at, s.voided_at INTO v_sale
        FROM public.sales s WHERE s.id = v_sale_id AND s.tenant_id = p_tenant_id;
      IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE = '22023',
          MESSAGE = format('Bill %s was not found in this shop. Refresh the list and tick the bills again.', v_raw),
          HINT = 'BILL_NOT_FOUND';
      END IF;
    END IF;
    IF v_sale."shopId" IS DISTINCT FROM p_client_id THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = format('Bill %s belongs to another client. Refresh the list and tick the bills again.', v_raw),
        HINT = 'BILL_OF_ANOTHER_CLIENT';
    END IF;
    IF v_sale.deleted_at IS NOT NULL OR v_sale.voided_at IS NOT NULL THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = format('Bill %s was voided or deleted. Refresh the list and tick the bills again.', v_raw),
        HINT = 'BILL_NOT_LIVE';
    END IF;
    IF NOT (v_sale.id = ANY (v_bills)) THEN
      v_bills := v_bills || v_sale.id;
    END IF;
  END LOOP;

  -- One receipt for everything received. Its triggers post the cash book and
  -- the journal once, and the replay spreads it: the ticked bills first, in
  -- order, then the client's open bills oldest first; what is left is an
  -- advance.
  INSERT INTO public.client_payments
    (id, tenant_id, client_id, amount, date, payment_method, notes, recorded_by, allocated_to, for_bills)
  VALUES
    (p_id, p_tenant_id, p_client_id, p_amount, p_date, p_method, p_notes, p_recorded_by, '[]'::jsonb,
     NULLIF(v_bills, ARRAY[]::text[]))
  ON CONFLICT (id) DO NOTHING;

  SELECT allocated_to INTO v_alloc
    FROM public.client_payments
   WHERE id = p_id AND tenant_id = p_tenant_id;

  SELECT COALESCE(SUM((e->>'amount')::numeric), 0) INTO v_allocated
    FROM jsonb_array_elements(COALESCE(v_alloc, '[]'::jsonb)) e;

  -- Reminders and aging read when a bill last saw money. As before, only the
  -- non-credit bills the money went to (a credit bill never got it).
  UPDATE public.sales
     SET "lastPaymentDate" = p_date
   WHERE tenant_id = p_tenant_id
     AND id IN (SELECT e->>'sale_id' FROM jsonb_array_elements(COALESCE(v_alloc, '[]'::jsonb)) e)
     AND "paymentMethod" IS DISTINCT FROM 'CREDIT'
     AND "lastPaymentDate" IS DISTINCT FROM p_date::text;

  -- Same keys as before. cash_sale_portion + payment_row_amount is still
  -- the whole amount (an installed phone adds the two); no money is put on a
  -- bill outside the receipt any more.
  RETURN jsonb_build_object(
    'allocated',          v_allocated,
    'unallocated',        p_amount - v_allocated,
    'cash_sale_portion',  0,
    'payment_row_amount', p_amount,
    'payment_id',         p_id,
    'on_bills',           COALESCE(v_alloc, '[]'::jsonb)
  );
END $function$;

ALTER FUNCTION public.settle_client_payment(text, uuid, text, numeric, date, text, text, text, text[]) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.settle_client_payment(text, uuid, text, numeric, date, text, text, text, text[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.settle_client_payment(text, uuid, text, numeric, date, text, text, text, text[]) TO authenticated, service_role;

-- ── settle_sale_payment: a client's non-credit bill gets a pinned receipt ───
-- The 20270104 body (md5 e5235f32..., 6 arguments with p_op_id), replaced in
-- place. What changes: a live non-credit bill of a real client (v_pinned) is
-- paid by a NEW receipt pinned to it (allocated_to '[]', for_sale_id), capped
-- at what the bill owes, instead of a direct raise of paidAmount. Its id is
-- derived from the op id exactly as a credit bill's is, so the resend guard
-- answers a resend with the first call's receipt. Credit bills, walk-in bills
-- and voided / deleted bills: unchanged.
DROP FUNCTION public.settle_sale_payment(text, numeric, uuid, text, date);

CREATE OR REPLACE FUNCTION public.settle_sale_payment(p_sale_id text, p_amount numeric, p_tenant_id uuid, p_method text DEFAULT NULL::text, p_date date DEFAULT NULL::date, p_op_id text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- collections_are_receipts (20270132)
-- credit_part_payment_is_a_payment (20270101)
-- settle_sale_payment_resend_guard (20270104)
DECLARE
  v_sale   record;
  v_total  numeric;
  v_paid   numeric;
  v_status text;
  v_method text := NULLIF(UPPER(TRIM(COALESCE(p_method, ''))), '');
  v_when   date := COALESCE(p_date, (now() AT TIME ZONE 'Asia/Kolkata')::date);
  v_take   numeric := 0;
  v_pay_id text;
  v_credit boolean;
  v_pinned boolean;
  v_dup    boolean := false;
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'Payment amount must be positive';
  END IF;
  IF v_method IN ('CREDIT', 'CREDIT_SALE', 'UDHAAR') THEN
    RAISE EXCEPTION 'Choose how the money was paid (Cash, UPI or Bank). "%" is not a payment method.', p_method
      USING ERRCODE = '22023';
  END IF;
  IF v_method IS NOT NULL AND v_method NOT IN ('CASH', 'UPI', 'BANK', 'CARD') THEN
    RAISE EXCEPTION 'Unknown payment method "%". Use Cash, UPI or Bank.', p_method
      USING ERRCODE = '22023';
  END IF;

  -- Resend guard. One op id per payment the cashier made: the first call
  -- claims it, a retry or a replay of the same id writes nothing. A call
  -- that fails rolls its claim back with everything else, so a refused
  -- payment can be sent again under the same id.
  IF p_op_id IS NOT NULL THEN
    INSERT INTO public.processed_ops (fn, op_id, tenant_id)
    VALUES ('settle_sale_payment', p_tenant_id::text || ':' || p_op_id, p_tenant_id)
    ON CONFLICT DO NOTHING;
    v_dup := NOT FOUND;
  END IF;

  SELECT * INTO v_sale
    FROM public.sales
   WHERE id = p_sale_id AND tenant_id = p_tenant_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Sale % not found for tenant %', p_sale_id, p_tenant_id;
  END IF;

  v_total := ROUND(COALESCE(v_sale."totalAmount", 0)::numeric, 2);

  -- A live bill of a real client: the money is a client receipt.
  --   CREDIT bill (v_credit): an old-style receipt (credit bills, oldest
  --   first), as 20270101 made it.
  --   Any other bill (v_pinned): a receipt pinned to this bill; the replay
  --   puts it on this bill first.
  v_credit := v_sale."shopId" IS NOT NULL
     AND v_sale.deleted_at IS NULL
     AND v_sale.voided_at IS NULL
     AND EXISTS (SELECT 1 FROM public.clients c
                  WHERE c.id = v_sale."shopId" AND c.tenant_id = p_tenant_id);
  v_pinned := v_credit AND v_sale."paymentMethod" IS DISTINCT FROM 'CREDIT';
  v_credit := v_credit AND v_sale."paymentMethod" = 'CREDIT';

  -- A resend: the bill as it stands now, and what the first call recorded.
  IF v_dup THEN
    v_paid := ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2);
    IF v_credit OR v_pinned THEN
      v_pay_id := 'CP-' || p_sale_id || '-' || substr(md5(p_tenant_id::text || ':' || p_op_id), 1, 10);
      SELECT cp.amount INTO v_take
        FROM public.client_payments cp
       WHERE cp.id = v_pay_id AND cp.tenant_id = p_tenant_id;
      IF NOT FOUND THEN
        v_take := 0;
        v_pay_id := NULL;
      END IF;
      RETURN jsonb_build_object(
        'sale_id',     p_sale_id,
        'paid_amount', v_paid,
        'outstanding', v_total - v_paid,
        'status',      v_sale."paymentStatus",
        'method',      v_method,
        'recorded',    v_take,
        'payment_id',  v_pay_id,
        'duplicate',   true
      );
    END IF;
    RETURN jsonb_build_object(
      'sale_id',     p_sale_id,
      'paid_amount', v_paid,
      'outstanding', v_total - v_paid,
      'status',      v_sale."paymentStatus",
      'method',      v_method,
      'duplicate',   true
    );
  END IF;

  -- The replay the receipt's trigger runs is the only writer of the bill's
  -- paid amount for receipt money, so a direct write here would be wiped by
  -- the next payment. Capped at what this bill still owes, as before.
  IF v_credit OR v_pinned THEN
    v_take := LEAST(ROUND(p_amount::numeric, 2),
                    GREATEST(0, v_total - ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2)));
    -- A settled non-credit bill (PAID, COMPLETED, a legacy cash sale) that
    -- no receipt touches: the replay never puts receipt money on it, so
    -- there is nothing to take.
    IF v_pinned
       AND UPPER(COALESCE(v_sale."paymentStatus", '')) NOT IN ('UNPAID','PARTIAL','PENDING','CREDIT')
       AND COALESCE(v_sale.receipt_paid, 0) = 0 THEN
      v_take := 0;
    END IF;
    IF v_take > 0 THEN
      -- From the op id when there is one, so the same payment always gets
      -- the same id; random otherwise, as before.
      v_pay_id := 'CP-' || p_sale_id || '-' ||
                  CASE WHEN p_op_id IS NOT NULL
                       THEN substr(md5(p_tenant_id::text || ':' || p_op_id), 1, 10)
                       ELSE substr(md5(gen_random_uuid()::text), 1, 10) END;
      IF v_credit THEN
        INSERT INTO public.client_payments
          (id, tenant_id, client_id, amount, date, payment_method, notes, recorded_by)
        VALUES
          (v_pay_id, p_tenant_id, v_sale."shopId", v_take, v_when::text,
           COALESCE(v_method, 'CASH'), 'Payment on bill ' || p_sale_id, (auth.uid())::text);
      ELSE
        INSERT INTO public.client_payments
          (id, tenant_id, client_id, amount, date, payment_method, notes, recorded_by,
           allocated_to, for_sale_id)
        VALUES
          (v_pay_id, p_tenant_id, v_sale."shopId", v_take, v_when::text,
           COALESCE(v_method, UPPER(COALESCE(v_sale."paymentMethod", 'CASH'))),
           'Payment on bill ' || p_sale_id, (auth.uid())::text,
           '[]'::jsonb, p_sale_id);
      END IF;

      UPDATE public.sales
         SET "lastPaymentDate" = v_when::text
       WHERE id = p_sale_id AND tenant_id = p_tenant_id;
    END IF;

    SELECT ROUND(COALESCE("paidAmount", 0)::numeric, 2), "paymentStatus"
      INTO v_paid, v_status
      FROM public.sales
     WHERE id = p_sale_id AND tenant_id = p_tenant_id;

    RETURN jsonb_build_object(
      'sale_id',     p_sale_id,
      'paid_amount', v_paid,
      'outstanding', v_total - v_paid,
      'status',      v_status,
      'method',      v_method,
      'recorded',    v_take,
      'payment_id',  v_pay_id
    );
  END IF;

  -- A walk-in bill (no client record), or a voided / deleted one: as before.
  v_paid  := ROUND((COALESCE(v_sale."paidAmount", 0) + p_amount)::numeric, 2);
  IF v_paid > v_total THEN
    v_paid := v_total;
  END IF;

  v_status := CASE
    WHEN v_paid >= v_total THEN 'PAID'
    WHEN v_paid > 0        THEN 'PARTIAL'
    ELSE 'UNPAID'
  END;

  PERFORM set_config('app.collection_method', COALESCE(v_method, ''), true);

  UPDATE public.sales
     SET "paidAmount"      = v_paid,
         "paymentStatus"   = v_status,
         "lastPaymentDate" = v_when::text
   WHERE id = p_sale_id AND tenant_id = p_tenant_id;

  PERFORM set_config('app.collection_method', '', true);

  UPDATE public.invoices
     SET payment_status = v_status, paid_amount = v_paid
   WHERE id = 'INV-' || p_sale_id AND tenant_id = p_tenant_id;

  RETURN jsonb_build_object(
    'sale_id',     p_sale_id,
    'paid_amount', v_paid,
    'outstanding', v_total - v_paid,
    'status',      v_status,
    'method',      v_method
  );
END;
$function$;

ALTER FUNCTION public.settle_sale_payment(text, numeric, uuid, text, date, text) VOLATILE;
REVOKE ALL ON FUNCTION public.settle_sale_payment(text, numeric, uuid, text, date, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.settle_sale_payment(text, numeric, uuid, text, date, text) TO authenticated, service_role;

-- ── audit_sale_ledger: the cash book holds a bill's own money only ──────────
CREATE OR REPLACE FUNCTION public.audit_sale_ledger(p_tenant_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(sale_id text, tenant_id uuid, sale_date text, method text, paid numeric, posted numeric, gap numeric, rows integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  -- collections_are_receipts (20270132): receipt money on a bill is posted by
  -- its client_payments row (ref PAYMENT), so it is left out here.
  SELECT s.id, s.tenant_id, s.date, UPPER(COALESCE(s."paymentMethod",'CASH')),
         (COALESCE(s."paidAmount",0) - COALESCE(s.receipt_paid,0))::numeric,
         COALESCE(l.posted,0)::numeric,
         (COALESCE(s."paidAmount",0) - COALESCE(s.receipt_paid,0) - COALESCE(l.posted,0))::numeric,
         COALESCE(l.rows,0)::int
  FROM sales s
  LEFT JOIN LATERAL (
    SELECT SUM(amount) posted, COUNT(*)::int rows
    FROM account_transactions at
    WHERE at.ref_type='SALE' AND at.ref_id=s.id AND at.tenant_id=s.tenant_id
  ) l ON TRUE
  WHERE s.deleted_at IS NULL AND s.voided_at IS NULL
    AND UPPER(COALESCE(s."paymentMethod",'CASH')) <> 'CREDIT'
    AND (p_tenant_id IS NULL OR s.tenant_id = p_tenant_id)
    -- Sales predating the trigger (2 Jul 2026) have no rows by design.
    AND s.created_at >= TIMESTAMPTZ '2026-07-02 12:00:00+00'
    AND ABS(COALESCE(s."paidAmount",0) - COALESCE(s.receipt_paid,0) - COALESCE(l.posted,0)) > 0.01;
$function$;

ALTER FUNCTION public.audit_sale_ledger(uuid) STABLE;
REVOKE ALL ON FUNCTION public.audit_sale_ledger(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.audit_sale_ledger(uuid) TO service_role;

DO $post$
DECLARE r record; v text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('public._fifo_replay_client_payments(uuid,text)', '7bab42033efc95f52485fc9e2a8316ca'),
    ('public._client_balance(uuid,text)', 'e194056a36ae81dc1c37c6165a4c8cc8'),
    ('public._trg_payments_recalc_outstanding()', '38619002aceb8d5b7e13cb3b1ca680c8'),
    ('public._trg_sales_recalc_outstanding()', 'f76b79d8856bbb8f3e7e6c8add50113a'),
    ('public.gl_post_client_payments()', '2772dd79bc406e34ba191787a1b62e40'),
    ('public.post_sale_to_ledger()', '511594f4924e1366dbd995eef2b67d1d'),
    ('public.audit_sale_ledger(uuid)', '3f9f698781d4f889a5ebe332b1747e3e'),
    ('public.settle_client_payment(text,uuid,text,numeric,date,text,text,text,text[])', '24470527b6a101158f7b3eacfe63e5e3'),
    ('public.settle_sale_payment(text,numeric,uuid,text,date,text)', 'a0b9d3573dec8267ccd2bbeebd7fdc5e')
  ) AS t(sig, want) LOOP
    v := md5(pg_get_functiondef(r.sig::regprocedure));
    IF v <> r.want THEN RAISE EXCEPTION '% is not production''s definition (md5 %, want %)', r.sig, v, r.want; END IF;
  END LOOP;
  IF (SELECT count(*) FROM pg_proc WHERE proname IN ('settle_sale_payment','settle_client_payment') AND pronamespace = 'public'::regnamespace) <> 2 THEN
    RAISE EXCEPTION 'a stale settle_* overload remains';
  END IF;
END
$post$;

NOTIFY pgrst, 'reload schema';

-- ============ 2. dev_copy_20270133_caller_may ============
CREATE OR REPLACE FUNCTION public.caller_may(p_module text, p_action text DEFAULT 'view')
RETURNS boolean
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
-- caller_may (20270133)
  -- AuthContext.hasPermission on the server.
  SELECT COALESCE((
    SELECT CASE
      WHEN u.roles @> ARRAY['GLOBAL_ADMIN']::text[] THEN true
      WHEN u.roles @> ARRAY['OWNER']::text[]        THEN true
      WHEN u.roles @> ARRAY['STAFF']::text[]        THEN
        lower(p_action) = 'view' OR lower(p_module) IN ('sales', 'clients', 'daybook')
      WHEN u.roles @> ARRAY['SALES']::text[]        THEN lower(p_module) IN ('sales', 'clients', 'daybook')
      WHEN u.roles @> ARRAY['INVENTORY']::text[]    THEN lower(p_module) IN ('inventory', 'purchases', 'suppliers')
      WHEN u.roles @> ARRAY['DRIVER']::text[]       THEN lower(p_module) IN ('vehicles', 'sales')
      ELSE u.deleted_at IS NULL
           AND COALESCE(u.status, 'ACTIVE') = 'ACTIVE'
           -- '= true' rather than ::boolean: a malformed value is a "no".
           AND COALESCE((u.permissions -> p_module ->> p_action) = 'true', false)
    END
      FROM public.users u
     WHERE u.id = (auth.uid())::text
  ), false);
$function$;

REVOKE ALL ON FUNCTION public.caller_may(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.caller_may(text, text) TO authenticated, service_role;

COMMENT ON FUNCTION public.caller_may(text, text) IS
  'Mirrors web hasPermission(module, action) for the caller (auth.uid()): role templates, else users.permissions for an active login.';

DO $post$
BEGIN
  IF md5(pg_get_functiondef('public.caller_may(text,text)'::regprocedure)) <> '35a767f8666377046392e1eea6becb58'
     OR md5(obj_description('public.caller_may(text,text)'::regprocedure, 'pg_proc')) <> '15ee9340ef406fc9344a122a7ba79eb4'
     OR (SELECT proacl::text FROM pg_proc WHERE oid = 'public.caller_may(text,text)'::regprocedure) <> '{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}' THEN
    RAISE EXCEPTION 'caller_may is not production''s definition/comment/ACL';
  END IF;
END
$post$;

NOTIFY pgrst, 'reload schema';

-- ============ 3. dev_copy_20270134_delete_sale_refusals ============
DO $guard$
BEGIN
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'delete_sale' AND pronamespace = 'public'::regnamespace) <> 1
     OR to_regprocedure('public.delete_sale(text,uuid,uuid)') IS NULL THEN
    RAISE EXCEPTION 'delete_sale is not one (text,uuid,uuid) signature on DEV';
  END IF;
END
$guard$;

CREATE OR REPLACE FUNCTION public.delete_sale(p_id text, p_tenant_id uuid, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- delete_sale_refusals (20270134)
DECLARE
  v_sale record;
  v_inv  record;
BEGIN
  IF NOT (is_global_admin() OR p_tenant_id = current_tenant_id()) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  IF COALESCE(auth.role(), '') IN ('anon', 'authenticated')
     AND NOT public.caller_may('sales', 'edit') THEN
    RAISE EXCEPTION USING
      MESSAGE = 'You do not have permission to delete bills. Ask the shop owner to give you Sales edit rights.',
      HINT    = 'BILL_DELETE_NOT_ALLOWED';
  END IF;

  SELECT id, tenant_id, deleted_at, invoice_id INTO v_sale
    FROM public.sales WHERE id = p_id AND tenant_id = p_tenant_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Sale % not found for tenant %', p_id, p_tenant_id;
  END IF;

  -- A resend after a committed delete: nothing left to do.
  IF v_sale.deleted_at IS NOT NULL THEN
    RETURN;
  END IF;

  -- A return already put its goods back; voiding would put them back again.
  IF EXISTS (SELECT 1 FROM public.sales_returns
              WHERE sale_id = p_id AND tenant_id = p_tenant_id AND deleted_at IS NULL) THEN
    RAISE EXCEPTION USING
      MESSAGE = 'This bill has a return. Undo the return first (Sales, Returns), then the bill can be deleted.',
      HINT    = 'BILL_HAS_RETURN';
  END IF;

  -- A GST tax invoice issued for this bill (convert_sale_to_invoice): the same
  -- rule edit_sale uses. The automatic invoice 'INV-' || bill is not one.
  SELECT id, invoice_number INTO v_inv
    FROM public.invoices
   WHERE tenant_id = p_tenant_id AND deleted_at IS NULL
     AND (sale_id = p_id OR id = v_sale.invoice_id)
     AND id <> 'INV-' || p_id
   ORDER BY created_at NULLS LAST
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION USING
      MESSAGE = format('This bill has GST invoice %s. Its number has to stay in your series, so the bill cannot be deleted. Fixing it needs a credit note.',
                       COALESCE(v_inv.invoice_number, v_inv.id)),
      HINT    = 'BILL_IS_GST_INVOICE';
  END IF;

  -- An e-invoice number (IRN), or one being generated, on any invoice of it.
  SELECT id, invoice_number INTO v_inv
    FROM public.invoices
   WHERE tenant_id = p_tenant_id AND deleted_at IS NULL AND sale_id = p_id
     AND (irn IS NOT NULL OR upper(COALESCE(irn_status, '')) IN ('SUCCESS', 'PENDING', 'PROCESSING'))
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION USING
      MESSAGE = format('Invoice %s has an e-invoice number (IRN), or one is being generated, so the bill cannot be deleted here. An IRN is cancelled on the GST portal within 24 hours.',
                       COALESCE(v_inv.invoice_number, v_inv.id)),
      HINT    = 'BILL_HAS_IRN';
  END IF;

  -- Full stock + outstanding reversal (idempotent: void_sale returns early if
  -- already voided).
  PERFORM public.void_sale(p_id, 'Deleted from list', p_user_id);

  -- The bill's automatic invoice goes with it, so it stops showing as a bill
  -- the client owes. Soft delete: its number is kept, never reused.
  UPDATE public.invoices
     SET deleted_at = NOW()
   WHERE sale_id = p_id AND tenant_id = p_tenant_id AND deleted_at IS NULL;

  -- Hide the sale itself. Soft delete: its bill number is kept, never reused.
  UPDATE public.sales SET deleted_at = NOW() WHERE id = p_id AND tenant_id = p_tenant_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.delete_sale(text, uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_sale(text, uuid, uuid) TO authenticated, service_role;

DO $post$
BEGIN
  IF md5(pg_get_functiondef('public.delete_sale(text,uuid,uuid)'::regprocedure)) <> '8bde9b0cfe3e8052ede3c0e4ad57fd18' THEN
    RAISE EXCEPTION 'delete_sale is not production''s pre-20270141 body (md5 %)', md5(pg_get_functiondef('public.delete_sale(text,uuid,uuid)'::regprocedure));
  END IF;
END
$post$;

NOTIFY pgrst, 'reload schema';

-- ============ 4. dev_copy_20270135_client_delete_needs_settled_account ============
DO $guard$
BEGIN
  IF position('-- collections_are_receipts (20270132)' IN
              (SELECT prosrc FROM pg_proc WHERE oid = 'public._client_balance(uuid,text)'::regprocedure)) = 0 THEN
    RAISE EXCEPTION '_client_balance is not the 20270132 body: apply 20270132_collections_are_receipts first.';
  END IF;
  IF (SELECT pg_get_triggerdef(oid) FROM pg_trigger WHERE tgname = 'trg_clients_delete_needs_settled' AND tgrelid = 'public.clients'::regclass)
     IS DISTINCT FROM 'CREATE TRIGGER trg_clients_delete_needs_settled BEFORE UPDATE OF deleted_at ON public.clients FOR EACH ROW WHEN (((old.deleted_at IS NULL) AND (new.deleted_at IS NOT NULL))) EXECUTE FUNCTION _trg_client_delete_needs_settled()' THEN
    RAISE EXCEPTION 'trg_clients_delete_needs_settled on DEV is not the production trigger';
  END IF;
END
$guard$;

CREATE OR REPLACE FUNCTION public._trg_client_delete_needs_settled()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
-- client_delete_needs_settled_account (20270135)
DECLARE
  v_bal numeric;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    RETURN NEW;
  END IF;

  IF OLD.deleted_at IS NOT NULL OR NEW.deleted_at IS NULL THEN
    RETURN NEW;
  END IF;

  v_bal := COALESCE(public._client_balance(NEW.tenant_id, NEW.id), 0);

  IF v_bal >= 0.01 THEN
    RAISE EXCEPTION USING
      MESSAGE = format('This client still owes you %s. Collect it, or settle the account, then delete. A client with money owed either way stays on your list so the amount is not lost.',
                       to_char(v_bal, 'FM999,999,999,990.00')),
      HINT    = 'CLIENT_OWES';
  ELSIF v_bal <= -0.01 THEN
    RAISE EXCEPTION USING
      MESSAGE = format('This client has %s paid in advance. Use it on a bill or pay it back, then delete. A client with money owed either way stays on your list so the amount is not lost.',
                       to_char(-v_bal, 'FM999,999,999,990.00')),
      HINT    = 'CLIENT_HAS_ADVANCE';
  END IF;

  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public._trg_client_delete_needs_settled() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public._trg_client_delete_needs_settled() TO authenticated, service_role;

DO $post$
BEGIN
  IF md5(pg_get_functiondef('public._trg_client_delete_needs_settled()'::regprocedure)) <> '2de5437061b4651a45511d7bf6006ebd' THEN
    RAISE EXCEPTION '_trg_client_delete_needs_settled is not production''s 20270135 body (md5 %)',
      md5(pg_get_functiondef('public._trg_client_delete_needs_settled()'::regprocedure));
  END IF;
END
$post$;

NOTIFY pgrst, 'reload schema';

-- ============ 5. client_delete_counts_opening_balance (20270142, strict, code as written) ============
DO $guard$
BEGIN
  IF to_regprocedure('public._trg_client_delete_needs_settled()') IS NULL THEN
    RAISE EXCEPTION '_trg_client_delete_needs_settled() does not exist: apply 20270135 first';
  END IF;
  IF md5(pg_get_functiondef('public._trg_client_delete_needs_settled()'::regprocedure))
     <> '2de5437061b4651a45511d7bf6006ebd' THEN
    RAISE EXCEPTION '_trg_client_delete_needs_settled is not the 20270135 body production has (md5 %): re-read it before applying',
      md5(pg_get_functiondef('public._trg_client_delete_needs_settled()'::regprocedure));
  END IF;
END
$guard$;

CREATE OR REPLACE FUNCTION public._trg_client_delete_needs_settled()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
-- client_delete_needs_settled_account (20270135)
-- client_delete_counts_opening_balance (20270142)
DECLARE
  v_bal  numeric;
  v_open numeric;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    RETURN NEW;
  END IF;

  IF OLD.deleted_at IS NOT NULL OR NEW.deleted_at IS NULL THEN
    RETURN NEW;
  END IF;

  -- What the Client Account screen shows (outstanding_balance is this).
  v_bal := COALESCE(public._client_balance(NEW.tenant_id, NEW.id), 0);

  -- Shown zero: an opening balance still counts. It is a fixed figure that no
  -- receipt pays down; 'credit' is money the shop holds for the client.
  IF abs(v_bal) < 0.01 THEN
    v_open := COALESCE(OLD.opening_balance, 0);
    IF lower(COALESCE(OLD.opening_balance_type, 'debit')) = 'credit' THEN
      v_open := -v_open;
    END IF;
    v_bal := ROUND(v_open, 2);
  END IF;

  IF v_bal >= 0.01 THEN
    RAISE EXCEPTION USING
      MESSAGE = format('This client still owes you %s. Collect it, or settle the account, then delete. A client with money owed either way stays on your list so the amount is not lost.',
                       to_char(v_bal, 'FM999,999,999,990.00')),
      HINT    = 'CLIENT_OWES';
  ELSIF v_bal <= -0.01 THEN
    RAISE EXCEPTION USING
      MESSAGE = format('This client has %s paid in advance. Use it on a bill or pay it back, then delete. A client with money owed either way stays on your list so the amount is not lost.',
                       to_char(-v_bal, 'FM999,999,999,990.00')),
      HINT    = 'CLIENT_HAS_ADVANCE';
  END IF;

  RETURN NEW;
END;
$function$;

-- Production has it closed to PUBLIC, anon and authenticated: keep that (a
-- trigger function needs no EXECUTE grant to fire).
REVOKE ALL ON FUNCTION public._trg_client_delete_needs_settled() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._trg_client_delete_needs_settled() TO service_role;

DO $post$
BEGIN
  IF md5((SELECT prosrc FROM pg_proc WHERE oid = 'public._trg_client_delete_needs_settled()'::regprocedure))
     <> '35dcf86b51aa9148df074f0e4976d64d' THEN
    RAISE EXCEPTION '_trg_client_delete_needs_settled body is not the tested 20270142 body';
  END IF;
END
$post$;

NOTIFY pgrst, 'reload schema';

-- ============ 6. dev_copy_20270141_close_access_holes_2_shop_check ============
DO $all$
DECLARE
  r record;
  v_oid oid;
  v_def text;
  v_old text;
  v_new text;
  v_n int;
  v_patched int := 0;
BEGIN
  IF to_regprocedure('public.settle_client_payment(text,uuid,text,numeric,date,text,text,text,text[])') IS NULL
     OR to_regprocedure('public.caller_may(text,text)') IS NULL THEN
    RAISE EXCEPTION 'apply 20270132-20270135 first';
  END IF;
  FOR r IN SELECT * FROM (VALUES
    ('_payroll_run_guard(uuid)', 'fa5837dd4952fdc1e903b3f24f2d3963', '13150466e11a0c6055f47ba756cfc80d', 'a7479f6099f7214bf73cd749f1dfe903'),
    ('complete_appointment(uuid,uuid,text,numeric,uuid,text)', '6060c031f798f2f5398cbadb5e90a71f', '5389dc4dc6918aa6664ba56cc05fbc14', 'f14d15dfafaf8dd05073688b6fbb5143'),
    ('complete_production_order(uuid,uuid)', '4ac0e447756d0b9319ba57fbd5cb5a45', '6f57bd910b4cdae15e6869403aaddf43', '835ab6551927a38d61c24e22eec93b3d'),
    ('delete_client_payment(uuid,text)', '7a82c157aa37d7edb42eab8275e16d88', '059107653dce45f127d118f7ca89f4c4', '4873634694c02d5e0395646dc544734e'),
    ('delete_supplier_payment(uuid,text)', '03a1e8fdb2ebed9f98f2cd685b8e22b4', '1119e655bd5a3ce8d04edca3dad0d17d', '0abe3b061bad0a2670691fcfafb5a804'),
    ('dispatch_vehicle_route(text,text,text,numeric,jsonb,jsonb,uuid,text,numeric,text)', 'f81cd4fe2e3710e7944df0fef1c87637', '2b1c781b7bad67627a08bb5187774a92', '9b79d8c77315bf2fec12aa6e3decb137'),
    ('edit_client_payment(uuid,text,numeric,text,date,text)', 'f38d2310e59125f65f6ae1e41f956c2f', '270f57e141aab84199e326ef4538ab54', '5a0f37606a33b6b527d4aa828d68b58a'),
    ('edit_sale(text,jsonb,numeric,text,text,numeric,text,text,uuid,uuid)', '80c008227069e392cf19671b1fc3bb6f', '2ddf44a6ce52040f8437ba91e4846174', '20abf5382d426675085e6783ad6a28e3'),
    ('get_dashboard_kpis(uuid,text)', 'db529fac058182459e895ccecd5766ed', '721ae9269d07563e56e76064f66ff6b4', '7fd143cec89a2ae9c98035d4c739661b'),
    ('get_gl_balances(uuid)', 'f32416520e44269528e9cf8225acc26c', '6da2e17942e9b4dbe7eb896d849eed11', '1d1d501e6969d3b9b237b31bf84f6848'),
    ('get_pl_ranged(uuid,date,date)', 'fdf1eb73dbbf2592f0f55717a2329afe', '9c2777f1b0b0c50724745e770324cc9c', 'e9d0b5611e9b9b0f2d1f3ba18700b1b5'),
    ('get_unpaid_sales(uuid)', '5202ac8aea6e3ee3bc36f02d4dd1790c', '0ad149b043031e2c91edd362b0befb62', '14bebb8072c5979b6941523d8448865d'),
    ('lock_van_opening_stock(text,text,uuid)', '388cf0bd9afcc09fd02605054b25b141', '31541b89cf46bfb6c0eed0f384c2db60', 'f4befe48a3160ef57782a05e203c3103'),
    ('offset_supplier_credit_note(uuid,text)', '82ce669b2dd033ebba5776bc453f6d6b', '06c85b20e64bac6180762c2a5b824346', 'd09d5cf8c3ef492e5f61b7a3e8ce6150'),
    ('phone_sync_probe(uuid,jsonb)', '3d7fba3bc8eaf9b5ab970e54d4b8f15e', 'bfe87a59bdafc8e899e405c5e8f86420', '25cf7302217462a0d25a78e904935d2d'),
    ('process_purchase_return(text,uuid,text,uuid,text,text,text,numeric,numeric,numeric,text,date,uuid)', '9b58b0ad7acd27319f4b6ac9f43cb716', '44e36f0fa3bef5b1647e7556e773c753', '14bea7c95e1100e1f764778c10dfc7aa'),
    ('process_sale(text,text,jsonb,numeric,text,text,text,uuid,uuid,text,uuid,text,text,numeric,numeric,timestamp with time zone,text,text)', 'fa9179a36a2f77048a2529fb0ce506cf', '3179a79fed7271da57ae796ee44da899', '820687826c90af29ddbcfc99c8e60e96'),
    ('process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date)', '08a55ff3c41b2714e1c6cc330eed686a', '3d396a1da525a715e4fc1ab24437ec11', '2fa8dd4f4dbaadcd9ea70f09e54bf5a7'),
    ('reconcile_vehicle_route(text,numeric,jsonb,numeric,uuid)', 'ccd8b046649224f6dac52d943709a105', '59ce165812a220502a47d3bb1e5b2600', '9741f1d71c7941c1279f9462ec6860a2'),
    ('record_platform_error(uuid,uuid,text,text,text,text,text,text,text,text)', 'c45828d771e360fac91d6f79e3965e66', '808170fb97101d96121ba43f89a8b079', '7c4c93721f45e5a7decdf559b2a68dd9'),
    ('resync_purchase_batch(text,uuid)', 'bf7ab1e301d0fec8b49b93e2257c01d1', '3856c0732062525a120ad6841be8bcbd', 'eb4f85de128f9cb3c51b55b971758cad'),
    ('reverse_sales_return(text,uuid)', '3ef757c27bc37627d10cbd1efaec249c', '767b8bf5db7f74b1556f5880ef27c895', '15db9dbb407c99414ed6b640d3470d76'),
    ('set_invoice_delivery(text,boolean,uuid)', '54a406d6b88e4bb75439924747a14c09', '56512e74371f9d7d283b180b8d416b5e', 'bf656db4b3f699c2cf68bd69492a7a7e'),
    ('set_production_order_qty(uuid,uuid,numeric)', '3d81a2e2e6e5a49fef639cb38776ebd3', '5cca97d5863f79edd3519f3a747a7eb8', '056b63e1d677f068328d8cb3be3e6673'),
    ('settle_supplier_payment(text,uuid,text,numeric,text,date,text,text)', '442d80bd03cabdb256a2bbf94e7dc0a5', '063b1e40fea6dd644b2d999450cf8822', 'c3ef96ac0efa6f862a61e9b434027b43'),
    ('submit_van_eod(text,text,uuid,jsonb)', '38136617b0d3554c54524feb6d884abf', 'c75cdff0f420f5b024ee90bb7241a6ec', '2fe050dd7c91da0ac4c75531ef4f9841'),
    ('transfer_inventory_atomic(text,uuid,uuid,numeric,uuid,text,text)', '6091bb93d8483ba536baf1278019533b', '39897d1cdc507815f43136f5fac87f1a', '6e95c50c7e61af766ccdb3bd0a1498a9'),
    ('write_off_batch(text,uuid,text)', '26e2af9af47488b7b0795ca7bb1e490d', '992959b6511fb4f625c7d396798cd912', 'db4ef1f2e9e7c91a46e77c694dfb1e55'),
    ('settle_client_payment(text,uuid,text,numeric,date,text,text,text,text[])', '24470527b6a101158f7b3eacfe63e5e3', '08a42482968c02992649e219a0a21213', 'f2c73d6a7f5debad026ec025992e126b'),
    ('settle_sale_payment(text,numeric,uuid,text,date,text)', 'a0b9d3573dec8267ccd2bbeebd7fdc5e', '4568aea7b8dddd7ddde805e46d2dda2d', '8883dcdfbc280234b7f6823244d81f44'),
    ('delete_sale(text,uuid,uuid)', '8bde9b0cfe3e8052ede3c0e4ad57fd18', 'ea1e0c20fecac9a31ab3e82a7e01171a', 'eb89498734c3cd080491d49391ee54ef')
  ) AS t(sig, before_md5, after_md5, prod_def_md5) LOOP
    v_oid := to_regprocedure('public.' || r.sig);
    IF v_oid IS NULL OR md5(pg_get_functiondef(v_oid)) <> r.before_md5 THEN
      RAISE EXCEPTION '% is missing or not the body this was written against; re-read it before applying', r.sig;
    END IF;
    v_def := pg_get_functiondef(v_oid);
    SELECT count(*) INTO v_n FROM regexp_matches(v_def,
      '[^\n]*(?:(?:<>|!=|IS DISTINCT FROM)\s*(?:public\.)?current_tenant_id\(\)|NOT\s*\([^\n]*=\s*(?:public\.)?current_tenant_id\(\))[^\n]*', 'g');
    IF v_n <> 1 THEN RAISE EXCEPTION '%: % shop-check lines, expected 1', r.sig, v_n; END IF;
    v_old := (regexp_match(v_def,
      '[^\n]*(?:(?:<>|!=|IS DISTINCT FROM)\s*(?:public\.)?current_tenant_id\(\)|NOT\s*\([^\n]*=\s*(?:public\.)?current_tenant_id\(\))[^\n]*'))[1];
    v_new := regexp_replace(regexp_replace(regexp_replace(v_old,
      '([a-z_]+\.)?([a-z_]*tenant_id) = ((public\.)?current_tenant_id\(\))', 'COALESCE(\1\2 = \3, false)'),
      '([a-z_]+\.)?([a-z_]*tenant_id) (<>|!=) ((public\.)?current_tenant_id\(\))', 'NOT COALESCE(\1\2 = \4, false)'),
      '([a-z_]+\.)?([a-z_]*tenant_id) IS DISTINCT FROM ((public\.)?current_tenant_id\(\))', 'NOT COALESCE(\1\2 = \3, false)');
    IF v_new = v_old OR (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old) <> 1 THEN
      RAISE EXCEPTION '%: shop-check line not rewritten exactly once', r.sig;
    END IF;
    EXECUTE replace(v_def, v_old, v_new);
    IF md5((SELECT prosrc FROM pg_proc WHERE oid = v_oid)) <> r.after_md5 THEN
      RAISE EXCEPTION '%: new body is not the one computed from production', r.sig;
    END IF;
    IF md5(pg_get_functiondef(v_oid)) <> r.prod_def_md5 THEN
      RAISE EXCEPTION '%: definition is not production''s current one', r.sig;
    END IF;
    v_patched := v_patched + 1;
  END LOOP;
  IF v_patched <> 31 THEN RAISE EXCEPTION 'patched % shop checks, expected 31 on DEV', v_patched; END IF;

  v_oid := to_regprocedure('public.convert_sale_to_invoice(text,uuid,text,text,text,text,text,text,integer,text,text)');
  IF v_oid IS NULL OR md5(pg_get_functiondef(v_oid)) <> 'cdd70557f2c2486962805ab40124658a' THEN
    RAISE EXCEPTION 'convert_sale_to_invoice is missing or changed since 6 Dec 2026';
  END IF;
  v_def := pg_get_functiondef(v_oid);
  v_old := E'  SELECT tenant_id INTO v_tenant_id FROM public.users WHERE id = p_user_id::text LIMIT 1;\n';
  IF (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION 'convert_sale_to_invoice: anchor not found exactly once';
  END IF;
  v_new := E'  -- The shop comes from p_user_id, so it must be the caller (or a global admin).\n'
        || E'  IF p_user_id IS DISTINCT FROM auth.uid() AND NOT public.is_global_admin() THEN\n'
        || E'    RAISE EXCEPTION ''Access denied'' USING ERRCODE = ''42501'';\n'
        || E'  END IF;\n' || v_old;
  EXECUTE replace(v_def, v_old, v_new);
  IF md5((SELECT prosrc FROM pg_proc WHERE oid = v_oid)) <> '2ce9b06d08628a2b8bb068f97f4d61d8'
     OR md5(pg_get_functiondef(v_oid)) <> 'd971c9657887d2d8a4583754739c41c6' THEN
    RAISE EXCEPTION 'convert_sale_to_invoice: new body is not production''s';
  END IF;
END
$all$;

-- Method b: adjust_inventory_atomic, production's current definition (12 args).
DROP FUNCTION public.adjust_inventory_atomic(text, uuid, numeric, text, text, uuid, text, text, text, boolean, numeric);

CREATE OR REPLACE FUNCTION public.adjust_inventory_atomic(p_product_id text, p_location_id uuid, p_amount numeric, p_reason text, p_user_id text DEFAULT 'system'::text, p_tenant_id uuid DEFAULT NULL::uuid, p_movement_type text DEFAULT NULL::text, p_reference_id text DEFAULT NULL::text, p_reference_type text DEFAULT NULL::text, p_consume_batches boolean DEFAULT false, p_unit_cost numeric DEFAULT NULL::numeric, p_op_id text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
    v_actual_location_id uuid := p_location_id;
    v_main_warehouse_id  uuid := '00000000-0000-0000-0000-000000000001';
    v_loc_type           text;
    v_vehicle_id         text;
    v_qty_after          numeric;
    v_movement_type      text;
    v_remaining          numeric;
    v_batch              record;
    v_take               numeric;
    v_cost               numeric := p_unit_cost;
    v_basis              text    := 'ESTIMATED';
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  -- Resend guard (20270105). One op id per adjustment the user made: the
  -- first call claims it, a retry or an outbox replay of the same id changes
  -- nothing. A call that fails rolls its claim back with everything else.
  -- Without p_op_id the call is applied as before.
  IF p_op_id IS NOT NULL THEN
    INSERT INTO public.processed_ops (fn, op_id, tenant_id)
    VALUES ('adjust_inventory_atomic', COALESCE(p_tenant_id::text, '') || ':' || p_op_id, p_tenant_id)
    ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN
      RETURN;
    END IF;
  END IF;

    IF v_actual_location_id IS NULL THEN
        SELECT id INTO v_actual_location_id
        FROM public.inventory_locations
        WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE'
        LIMIT 1;
        IF v_actual_location_id IS NULL THEN
            v_actual_location_id := v_main_warehouse_id;
        END IF;
    END IF;

    SELECT type, reference_id INTO v_loc_type, v_vehicle_id
    FROM public.inventory_locations
    WHERE id = v_actual_location_id;

    INSERT INTO public.inventory_balances (product_id, location_id, quantity, tenant_id)
    VALUES (p_product_id, v_actual_location_id, p_amount, p_tenant_id)
    ON CONFLICT (product_id, location_id)
    DO UPDATE SET
        quantity   = GREATEST(0, public.inventory_balances.quantity + EXCLUDED.quantity),
        updated_at = NOW()
    RETURNING quantity INTO v_qty_after;

    INSERT INTO public.movement_log (id, product_id, type, quantity, reason, user_id, tenant_id, date)
    VALUES (
        'LOG-' || floor(extract(epoch from now())) || '-' || substr(md5(random()::text), 1, 5),
        p_product_id,
        CASE WHEN p_amount >= 0 THEN 'IN' ELSE 'OUT' END,
        ABS(p_amount), p_reason, p_user_id, p_tenant_id, NOW()
    );

    -- Resolve a cost when the caller did not supply one.
    --
    -- Gated on p_consume_batches, which is the existing marker for "this is a
    -- real inventory correction, keep the batch books in step". Only the two
    -- manual-adjustment call sites set it. Every transfer — van load, van
    -- unload, dispatch, recipe deduction, rollbacks — leaves it false, and
    -- those must NOT mint batches: their stock already has batches sitting at
    -- the warehouse that were never consumed when it moved, so creating more on
    -- the way back would double-count inventory value. Van unload alone is
    -- 3,322 units on the affected products.
    IF p_consume_batches AND p_amount > 0 AND v_cost IS NULL THEN
        SELECT r.unit_cost, r.basis INTO v_cost, v_basis
        FROM public.resolve_adjustment_cost(p_tenant_id, p_product_id, CURRENT_DATE) r;
    ELSIF v_cost IS NOT NULL THEN
        -- Typed by hand at the till: accurate or not, no bill supports it.
        v_basis := 'ESTIMATED';
    END IF;

    IF p_amount > 0 AND v_cost IS NOT NULL AND v_cost > 0 THEN
        INSERT INTO public.product_batches
            (product_id, tenant_id, unit_cost, qty_received, qty_remaining, received_date,
             note, origin, cost_basis)
        VALUES
            (p_product_id, p_tenant_id, ROUND(v_cost, 4), p_amount, p_amount, CURRENT_DATE,
             COALESCE(NULLIF(p_reason, ''), 'Manual stock add'), 'ADJUSTMENT', v_basis);
        PERFORM public.recompute_product_cost(p_tenant_id, p_product_id);
    END IF;

    IF p_consume_batches AND p_amount < 0 THEN
        v_remaining := ABS(p_amount);
        FOR v_batch IN
            SELECT id, qty_remaining FROM public.product_batches
            WHERE tenant_id = p_tenant_id AND product_id = p_product_id
              AND deleted_at IS NULL AND qty_remaining > 0
            ORDER BY expiry_date ASC NULLS LAST, received_date ASC NULLS LAST, created_at ASC
        LOOP
            EXIT WHEN v_remaining <= 0;
            v_take := LEAST(v_batch.qty_remaining, v_remaining);
            UPDATE public.product_batches
               SET qty_remaining = qty_remaining - v_take, updated_at = NOW()
             WHERE id = v_batch.id;
            v_remaining := v_remaining - v_take;
        END LOOP;
    END IF;

    IF v_loc_type = 'VEHICLE' AND v_vehicle_id IS NOT NULL THEN
        v_movement_type := COALESCE(
            p_movement_type,
            CASE
                WHEN p_reason ILIKE '%van load%' OR p_reason ILIKE '%dispatch%' THEN 'LOAD'
                WHEN p_reason ILIKE '%van sale%' OR p_reason ILIKE '%sale%'     THEN 'SALE'
                WHEN p_reason ILIKE '%return%'                                  THEN 'RETURN'
                WHEN p_reason ILIKE '%damage%'                                  THEN 'DAMAGE'
                WHEN p_reason ILIKE '%top%up%' OR p_reason ILIKE '%topup%'      THEN 'TOPUP'
                WHEN p_reason ILIKE '%unload%' OR p_reason ILIKE '%reconcile%'  THEN 'UNLOAD'
                WHEN p_amount >= 0                                              THEN 'LOAD'
                ELSE                                                             'SALE'
            END
        );

        INSERT INTO public.vehicle_stock_movements (
            tenant_id, vehicle_id, product_id, movement_type, qty_delta, qty_after,
            reference_id, reference_type, notes, recorded_by
        ) VALUES (
            p_tenant_id, v_vehicle_id, p_product_id, v_movement_type, p_amount, v_qty_after,
            p_reference_id, p_reference_type, p_reason, p_user_id
        );
    END IF;
END;
$function$;

REVOKE ALL ON FUNCTION public.adjust_inventory_atomic(text, uuid, numeric, text, text, uuid, text, text, text, boolean, numeric, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.adjust_inventory_atomic(text, uuid, numeric, text, text, uuid, text, text, text, boolean, numeric, text) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.get_account_balances(p_tenant_id uuid, p_today text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- dashboard_balance_reads (20270103)
DECLARE
  v_out jsonb;
BEGIN
  IF p_tenant_id IS NULL
     OR (NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin()) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  WITH acc AS (
    SELECT a.id, a.type, COALESCE(a.opening_balance, 0) AS opening
      FROM public.accounts a
     WHERE a.tenant_id = p_tenant_id
       AND a.deleted_at IS NULL
  ), flows AS (
    SELECT t.account_id,
           SUM(CASE WHEN t.direction = 'IN' THEN 1 ELSE -1 END * COALESCE(t.amount, 0)) AS net
      FROM public.account_transactions t
     WHERE t.tenant_id = p_tenant_id
       AND t.account_id IN (SELECT id FROM acc)
     GROUP BY t.account_id
  ), bal AS (
    SELECT acc.id, acc.type, acc.opening + COALESCE(f.net, 0) AS balance
      FROM acc LEFT JOIN flows f ON f.account_id = acc.id
  ), today_book AS (
    SELECT COALESCE(d.closing_balance, 0) AS closing
      FROM public.day_book d
     WHERE d.tenant_id = p_tenant_id
       AND d.deleted_at IS NULL
       AND d.date::text = p_today
     ORDER BY (d.location_id IS NULL) DESC, d.location_id
     LIMIT 1
  )
  SELECT jsonb_build_object(
    'account_count', (SELECT count(*) FROM acc),
    'source', CASE WHEN EXISTS (SELECT 1 FROM acc) THEN 'accounts'
                   WHEN EXISTS (SELECT 1 FROM today_book) THEN 'day_book'
                   ELSE 'none' END,
    'cash_balance', CASE WHEN EXISTS (SELECT 1 FROM acc)
                         THEN COALESCE((SELECT sum(balance) FROM bal WHERE type IS DISTINCT FROM 'LOAN'), 0)
                         ELSE COALESCE((SELECT closing FROM today_book), 0) END,
    'accounts', COALESCE((SELECT jsonb_agg(jsonb_build_object('id', id, 'type', type, 'balance', balance) ORDER BY id)
                            FROM bal), '[]'::jsonb)
  ) INTO v_out;
  RETURN v_out;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_account_balances(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_account_balances(uuid, text) TO authenticated, service_role;
COMMENT ON FUNCTION public.get_account_balances(uuid, text) IS 'Dashboard Cash balance: opening + IN - everything else per live account, summed over non-LOAN accounts; today''s day book closing when the shop has no accounts. Mirrors useAccounts.balances + Dashboard currentCashBalance.';

CREATE OR REPLACE FUNCTION public.get_supplier_owed(p_tenant_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- dashboard_balance_reads (20270103)
DECLARE
  v_out jsonb;
BEGIN
  IF p_tenant_id IS NULL
     OR (NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin()) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  WITH sup AS (
    SELECT s.id, s.name
      FROM public.suppliers s
     WHERE s.tenant_id = p_tenant_id
       AND s.deleted_at IS NULL
  ), pur AS (
    SELECT p.id, NULLIF(p.bill_id, '') AS bill_id, p.supplier_id, p.supplier_name,
           COALESCE(p.total_amount, 0) AS total,
           COALESCE(p.paid_amount, 0)  AS paid,
           COALESCE(p.created_at, CASE
             WHEN p.date ~ '^\d{4}-\d{2}-\d{2}$' THEN (p.date || 'T00:00:00Z')::timestamptz
             WHEN p.date ~ '^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}(:?\d{2})?)$' THEN p.date::timestamptz
             WHEN p.date ~ '^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2}(\.\d+)?)?$' THEN (p.date::timestamp AT TIME ZONE 'Asia/Kolkata')
           END) AS at,
           COALESCE(NULLIF(p.supplier_id, ''), p.supplier_name, '') || '|'
             || COALESCE(p.date, '') || '|' || upper(COALESCE(p.payment_type, '')) AS legacy_key
      FROM public.purchases p
     WHERE p.tenant_id = p_tenant_id
       AND p.deleted_at IS NULL
  ), lines AS (
    SELECT s.id AS sid, pur.*
      FROM sup s
      JOIN pur ON pur.supplier_id = s.id OR pur.supplier_name IS NOT DISTINCT FROM s.name
  ), legacy_marked AS (
    SELECT l.*,
           CASE WHEN l.at - lag(l.at) OVER w > interval '10 minutes' THEN 1 ELSE 0 END AS breaks
      FROM lines l
     WHERE l.bill_id IS NULL
    WINDOW w AS (PARTITION BY l.sid, l.legacy_key ORDER BY l.at)
  ), billed AS (
    SELECT sid, id, total, paid, 'B:' || bill_id AS bill
      FROM lines WHERE bill_id IS NOT NULL
    UNION ALL
    SELECT sid, id, total, paid,
           'L:' || legacy_key || '#' || sum(breaks) OVER (PARTITION BY sid, legacy_key ORDER BY at
                                                         ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS bill
      FROM legacy_marked
  ), pay AS (
    SELECT s.id AS sid, sp.purchase_id, COALESCE(sp.amount, 0) AS amount
      FROM sup s
      JOIN public.supplier_payments sp
        ON sp.tenant_id = p_tenant_id
       AND sp.deleted_at IS NULL
       AND (sp.supplier_id = s.id OR sp.supplier_name IS NOT DISTINCT FROM s.name)
  ), linked AS (
    SELECT b.sid, b.bill, sum(pay.amount) AS linked_sum
      FROM billed b
      JOIN pay ON pay.sid = b.sid AND pay.purchase_id = b.id
     GROUP BY b.sid, b.bill
  ), bills AS (
    SELECT b.sid, b.bill, sum(b.total) AS total, sum(b.paid) AS paid
      FROM billed b
     GROUP BY b.sid, b.bill
  ), per_bill AS (
    SELECT bl.sid,
           bl.total AS debit,
           CASE WHEN bl.paid - COALESCE(lk.linked_sum, 0) > 0.01
                THEN bl.paid - COALESCE(lk.linked_sum, 0) ELSE 0 END
             + COALESCE(lk.linked_sum, 0) AS credit
      FROM bills bl
      LEFT JOIN linked lk ON lk.sid = bl.sid AND lk.bill = bl.bill
  ), on_account AS (
    SELECT sid, sum(amount) AS credit
      FROM pay WHERE COALESCE(purchase_id, '') = ''
     GROUP BY sid
  ), returns AS (
    SELECT s.id AS sid, sum(COALESCE(r.total_amount, 0)) AS credit
      FROM sup s
      JOIN public.purchase_returns r
        ON r.tenant_id = p_tenant_id
       AND r.deleted_at IS NULL
       AND (r.supplier_id = s.id OR r.supplier_name IS NOT DISTINCT FROM s.name)
     GROUP BY s.id
  ), closing AS (
    SELECT s.id, s.name,
           COALESCE((SELECT sum(debit - credit) FROM per_bill pb WHERE pb.sid = s.id), 0)
             - COALESCE((SELECT credit FROM on_account oa WHERE oa.sid = s.id), 0)
             - COALESCE((SELECT credit FROM returns rt WHERE rt.sid = s.id), 0) AS closing
      FROM sup s
  ), owed AS (
    SELECT id, name, GREATEST(closing, 0) AS owed, GREATEST(-closing, 0) AS advance
      FROM closing
  )
  SELECT jsonb_build_object(
    'total',   COALESCE((SELECT sum(owed) FROM owed), 0),
    'advance', COALESCE((SELECT sum(advance) FROM owed), 0),
    'count',   (SELECT count(*) FROM owed WHERE owed > 0.01),
    'owing',   COALESCE((SELECT jsonb_agg(jsonb_build_object('id', id, 'name', name, 'owed', owed) ORDER BY owed DESC, name)
                           FROM owed WHERE owed > 0.01), '[]'::jsonb)
  ) INTO v_out;
  RETURN v_out;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_supplier_owed(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_supplier_owed(uuid) TO authenticated, service_role;
COMMENT ON FUNCTION public.get_supplier_owed(uuid) IS 'Dashboard You owe: each live supplier''s ledger closing balance (lib/supplierOwed + lib/bills rules), summed where above 0, with the suppliers owed largest first.';

DO $post$
DECLARE v_bad text; r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('public.adjust_inventory_atomic(text,uuid,numeric,text,text,uuid,text,text,text,boolean,numeric,text)', '98780061afe81269bf783c91ad66120c'),
    ('public.get_account_balances(uuid,text)', 'b6d7f8e40f9800c65457423e38906df9'),
    ('public.get_supplier_owed(uuid)', 'e0662b61d132fa0a327ee3e383abc6d3')
  ) AS t(sig, want) LOOP
    IF md5(pg_get_functiondef(r.sig::regprocedure)) <> r.want
       OR (SELECT proacl::text FROM pg_proc WHERE oid = r.sig::regprocedure) <> '{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}' THEN
      RAISE EXCEPTION '% is not production''s definition/ACL', r.sig;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'adjust_inventory_atomic' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'a stale adjust_inventory_atomic overload remains';
  END IF;

  SELECT string_agg(p.proname, ', ') INTO v_bad
    FROM (SELECT proname, regexp_replace(prosrc,
                   'COALESCE\(([a-z_]+\.)?[a-z_]*tenant_id = (public\.)?current_tenant_id\(\), false\)',
                   'SHOP_OK', 'g') AS prosrc
            FROM pg_proc WHERE pronamespace = 'public'::regnamespace) p
   WHERE p.proname NOT IN ('edit_purchase', 'edit_purchase_bill', 'edit_supplier_payment', 'issue_invoice_number',
                           'process_purchase', 'reconcile_purchase_money', 'settle_purchase_payment', 'delete_purchase')
     AND (p.prosrc ~ '(<>|!=)\s*(public\.)?current_tenant_id\(\)'
          OR p.prosrc ~ 'NOT\s*\([^\n]*[a-z_]tenant_id = (public\.)?current_tenant_id\(\)'
          OR (p.prosrc ~ 'IS DISTINCT FROM\s*(public\.)?current_tenant_id\(\)'
              AND p.proname NOT IN ('_staff_advance_guard', 'advance_order_status', 'bulk_add_products',
                                    'dispatch_sale', 'unvoid_sale', 'void_sale')));
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION 'shop checks that let a no-shop caller through remain in: %', v_bad;
  END IF;

  IF EXISTS (SELECT 1 FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace
              AND p.proname IN ('process_sale', 'process_purchase', 'edit_sale', 'settle_client_payment',
                                'settle_sale_payment', 'delete_sale', 'delete_purchase', 'convert_sale_to_invoice',
                                'complete_appointment', 'adjust_inventory_atomic')
              AND NOT has_function_privilege('authenticated', p.oid, 'EXECUTE')) THEN
    RAISE EXCEPTION 'a signed-in function lost EXECUTE';
  END IF;
END
$post$;

NOTIFY pgrst, 'reload schema';

-- ============ 7. dev_copy_20270146_close_access_holes_3_six_shop_checks ============
DO $all$
DECLARE
  r record;
  v_oid oid;
  v_def text;
  v_new text;
  v_patched int := 0;
  c_pat constant text := '([a-z_]+\.)?([a-z_]*tenant_id) IS DISTINCT FROM ((public\.)?current_tenant_id\(\))';
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('_staff_advance_guard(uuid)', 'b222a231cbdbe8193260909bec158ec2', '0daab6d53054daba5c7c0e0a75dbea0f', 'f290ae3fa027609f66ae4878b55a04a2'),
    ('advance_order_status(uuid,text,uuid,text,text,text)', 'c2425e3f433931e32429e36cf77d1ff6', '3c1389423fa282131bc96840c8c8fe62', 'ba0848db4b72d7e830850b64f71a8b6c'),
    ('bulk_add_products(uuid,text,jsonb)', '1d8118deae189e65b61702c07b67e924', '7c3da9e38d996eae6df3a283b83c5237', '262f9fa6e46b7944c78fb5abd61a12f6'),
    ('dispatch_sale(text,uuid)', '0f22ffb1df1a30c451f183f9e734ca5b', '16b6b6576abaf6f27c837ba30ac60393', 'ecbf0cd1241741e0ea89c687d5cff00a'),
    ('unvoid_sale(text,numeric,uuid)', '2d5f73e2e5a17273c7d33084ab179a4d', 'c3ce56b33d37d9b3b9396802d8a9e982', 'd127eab83a74497209cea9b456aa06f1')
  ) AS t(sig, before_md5, after_md5, prod_def_md5) LOOP
    v_oid := to_regprocedure('public.' || r.sig);
    IF v_oid IS NULL OR md5(pg_get_functiondef(v_oid)) <> r.before_md5 THEN
      RAISE EXCEPTION '% is missing or not the body this was written against; re-read it before applying', r.sig;
    END IF;
    v_def := pg_get_functiondef(v_oid);
    IF (SELECT count(*) FROM regexp_matches(v_def, c_pat, 'g')) <> 1 THEN
      RAISE EXCEPTION '%: shop check not found exactly once', r.sig;
    END IF;
    v_new := regexp_replace(v_def, c_pat, 'NOT COALESCE(\1\2 = \3, false)');
    EXECUTE v_new;
    IF md5((SELECT prosrc FROM pg_proc WHERE oid = v_oid)) <> r.after_md5 THEN
      RAISE EXCEPTION '%: new body is not the one computed from production', r.sig;
    END IF;
    IF md5(pg_get_functiondef(v_oid)) <> r.prod_def_md5 THEN
      RAISE EXCEPTION '%: definition is not production''s current one', r.sig;
    END IF;
    v_patched := v_patched + 1;
  END LOOP;
  IF v_patched <> 5 THEN RAISE EXCEPTION 'patched % shop checks, expected 5 on DEV', v_patched; END IF;
END
$all$;

CREATE OR REPLACE FUNCTION public.void_sale(p_id text, p_reason text DEFAULT NULL::text, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- void_unvoid_own_location_and_shop (20270113)
-- sale_lines_never_silently_missing (20270116)
DECLARE v_sale RECORD; v_consumption RECORD; item RECORD; v_location UUID;
BEGIN
  SELECT * INTO v_sale FROM public.sales WHERE id = p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Sale % not found', p_id; END IF;
  -- A signed-in or anonymous caller may void only a bill of their own shop
  -- (platform admins excepted); anyone with the app's public key could call
  -- this before (20270113). auth.role() is NULL for the owner and for calls
  -- with no request (jobs, the SQL editor), which are unaffected. Same guard
  -- as PR 258's void_sale, so the two agree whichever lands first.
  IF COALESCE(auth.role(), '') IN ('anon', 'authenticated')
     AND NOT COALESCE(v_sale.tenant_id = public.current_tenant_id(), false)
     AND NOT COALESCE(public.is_global_admin(), false) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF v_sale.voided_at IS NOT NULL THEN RETURN; END IF;

  -- The location the sale took its stock from (process_sale stores it); the
  -- oldest warehouse only for a sale saved without one, as before (20270113).
  v_location := v_sale.location_id;
  IF v_location IS NULL THEN
    SELECT id INTO v_location FROM public.inventory_locations
     WHERE tenant_id = v_sale.tenant_id AND type = 'WAREHOUSE'
     ORDER BY created_at ASC NULLS LAST LIMIT 1;
  END IF;

  FOR v_consumption IN SELECT * FROM public.sale_batch_consumption WHERE sale_id = p_id LOOP
    UPDATE public.product_batches
       SET qty_remaining = qty_remaining + v_consumption.qty_taken, updated_at = NOW()
     WHERE id = v_consumption.batch_id;
  END LOOP;
  DELETE FROM public.sale_batch_consumption WHERE sale_id = p_id;

  -- Phase 5a: lines from sale_items, not the blob. product_name is the
  -- snapshot taken when the bill was issued, so the movement log records the
  -- name the customer saw even if the product has since been renamed.
  FOR item IN
    SELECT si.product_id AS pid, COALESCE(si.quantity, 0) AS qty, si.product_name AS name, si.line_no::bigint AS ord
      FROM public.sale_items si
     WHERE si.sale_id = p_id AND si.deleted_at IS NULL
    UNION ALL
    -- A sale whose line rows were never written (write_sale_lines failed and
    -- logged it): its items JSON, which process_sale moved the stock by.
    SELECT x.id, COALESCE(x.quantity, 0), x.name, x.ord
      FROM ROWS FROM (jsonb_to_recordset(CASE WHEN jsonb_typeof(v_sale.items) = 'array' THEN v_sale.items ELSE '[]'::jsonb END)
                        AS (id TEXT, quantity NUMERIC, name TEXT))
           WITH ORDINALITY AS x(id, quantity, name, ord)
     WHERE COALESCE(x.quantity, 0) > 0
       AND NOT EXISTS (SELECT 1 FROM public.sale_items s2 WHERE s2.sale_id = p_id AND s2.deleted_at IS NULL)
     ORDER BY ord
  LOOP
    -- A line whose product no longer exists carries product_id NULL. It skips
    -- the inventory write -- there is no balance to adjust -- but still
    -- records the movement, which is the audit trail that matters.
    IF v_location IS NOT NULL AND item.pid IS NOT NULL THEN
      UPDATE public.inventory_balances SET quantity = quantity + item.qty, updated_at = NOW()
       WHERE location_id = v_location AND product_id = item.pid AND tenant_id = v_sale.tenant_id;
    END IF;
    INSERT INTO public.movement_log (id, date, product_id, product_name, type, quantity, reason, user_id, tenant_id)
    VALUES (gen_random_uuid()::text, to_char(NOW(), 'YYYY-MM-DD'), item.pid, item.name, 'IN', item.qty,
            'Void sale: ' || p_id || COALESCE(' (' || p_reason || ')', ''),
            COALESCE(p_user_id::text, v_sale."bookedBy"), v_sale.tenant_id);
  END LOOP;

  IF UPPER(COALESCE(v_sale."paymentMethod",'')) = 'CREDIT' AND v_sale."shopId" IS NOT NULL THEN
    UPDATE public.clients
       SET outstanding_balance = GREATEST(0, COALESCE(outstanding_balance,0) - COALESCE(v_sale."totalAmount",0))
     WHERE id = v_sale."shopId" AND tenant_id = v_sale.tenant_id;
  END IF;

  UPDATE public.appointments
     SET sale_id = NULL, status = 'BOOKED'
   WHERE sale_id = p_id AND tenant_id = v_sale.tenant_id;

  UPDATE public.sales
     SET voided_at = NOW(),
         void_reason = p_reason,
         "paymentStatus" = 'VOIDED',
         status = 'VOIDED'
   WHERE id = p_id;
END;
$function$;

DO $post$
DECLARE v_bad text;
BEGIN
  IF md5(pg_get_functiondef('public.void_sale(text,text,uuid)'::regprocedure)) <> '122cd14ae4d8e8d98e9cacf1d807650e'
     OR (SELECT proacl::text FROM pg_proc WHERE oid = 'public.void_sale(text,text,uuid)'::regprocedure) <> '{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}' THEN
    RAISE EXCEPTION 'void_sale is not production''s definition/ACL';
  END IF;
  SELECT string_agg(p.proname, ', ') INTO v_bad
    FROM (SELECT proname, regexp_replace(prosrc,
                   'COALESCE\(([a-z_]+\.)?[a-z_]*tenant_id = (public\.)?current_tenant_id\(\), false\)',
                   'SHOP_OK', 'g') AS prosrc
            FROM pg_proc WHERE pronamespace = 'public'::regnamespace) p
   WHERE p.proname NOT IN ('edit_purchase', 'edit_purchase_bill', 'edit_supplier_payment', 'issue_invoice_number',
                           'process_purchase', 'reconcile_purchase_money', 'settle_purchase_payment', 'delete_purchase')
     AND (p.prosrc ~ '(<>|!=)\s*(public\.)?current_tenant_id\(\)'
      OR p.prosrc ~ 'NOT\s*\([^\n]*[a-z_]tenant_id = (public\.)?current_tenant_id\(\)'
      OR p.prosrc ~ 'IS DISTINCT FROM\s*(public\.)?current_tenant_id\(\)');
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION 'shop checks of an open shape remain in: %', v_bad;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace
              AND p.proname IN ('advance_order_status', 'bulk_add_products', 'dispatch_sale', 'unvoid_sale', 'void_sale')
              AND NOT has_function_privilege('authenticated', p.oid, 'EXECUTE')) THEN
    RAISE EXCEPTION 'a signed-in function lost EXECUTE';
  END IF;
END
$post$;

NOTIFY pgrst, 'reload schema';
