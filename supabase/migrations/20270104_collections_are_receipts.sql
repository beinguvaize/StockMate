-- Every collection is one editable receipt
-- ============================================================================
--
-- The owner's decision: "Make every collection an editable receipt."
--
-- Before (production catalog, read 2 Dec 2026):
--
--   settle_client_payment (Collect payment, Record payment on the client,
--   Cash Collection, the phone's collection screens, queued desktop ops) first
--   raised "paidAmount" on the client's unpaid NON-credit bills, oldest first
--   (post_sale_to_ledger then posted that rise as a "Collection on sale" row,
--   ref SALE), and wrote a client_payments receipt only for what was left. The
--   statement showed the first part as "Sale #... collected later" rows that
--   have no menu, and one payment as two rows. settle_sale_payment (Record
--   payment on one bill) did the same on a non-credit bill.
--
-- After:
--
--   * A collection is ONE client_payments row for the full amount received.
--     It carries allocated_to (jsonb, [{sale_id, amount}, ...]): the bills
--     its money is on, written by the replay only. allocated_to IS NULL marks
--     a receipt recorded before this change ("old receipt"); it keeps the
--     old meaning exactly (it pays CREDIT bills only), so no past figure moves.
--   * sales.receipt_paid: the part of a bill's "paidAmount" that new receipts
--     put there. The rest of "paidAmount" (money at the counter, old
--     collections) is the bill's own and is never touched.
--   * _fifo_replay_client_payments allocates, in this order:
--       1. old receipts over the client's live CREDIT bills, oldest first --
--          exactly what it did before;
--       2. each new receipt (oldest receipt first: date, created_at, id) over
--          the bill it names (for_sale_id: one-bill Record payment), then over
--          every live bill of the client, credit or not, oldest first, up to
--          what each still owes. What is left is an advance.
--     It writes paidAmount / paymentStatus / receipt_paid (and the invoice)
--     only on bills that change, and allocated_to only on receipts whose
--     spread changed. A voided or deleted bill gives its receipt money back.
--     Edit and delete of a receipt need nothing new: the UPDATE fires the
--     replay, which re-spreads every new receipt oldest first.
--   * post_sale_to_ledger posts only paidAmount - receipt_paid, so the cash
--     book and the GL get a new collection once, from its receipt (ref
--     PAYMENT, Dr 1000 / Cr 1100), never again as a sale collection.
--     Edits of a bill repost the bill's own money only.
--   * _client_balance: the advance is the pool minus what the replay put on
--     credit bills (as before) minus what new receipts put on non-credit
--     bills. With no new receipts every term is what it was.
--   * settle_client_payment: same signature, same idempotency guard. Writes
--     one receipt for p_amount; answers the same keys. cash_sale_portion is 0
--     and payment_row_amount is p_amount, so an installed phone that adds the
--     two still reads "all of it recorded". New keys: payment_id, on_bills.
--   * settle_sale_payment: a live non-credit bill of a real client becomes a
--     new receipt pinned to that bill (capped at what the bill owes).
--     Walk-in bills and every other case: unchanged.
--   * _trg_sales_recalc_outstanding: a non-credit bill change re-runs the
--     replay when the client holds new receipts or the bill carries receipt
--     money; otherwise unchanged.
--   * _trg_payments_recalc_outstanding and gl_post_client_payments stand
--     aside for the replay's own allocated_to writes (app.fifo_replay = on).
--   * audit_sale_ledger compares the cash book with paidAmount - receipt_paid.
--
-- Not changed: edit_client_payment, delete_client_payment (they update the
-- row; the trigger replays), process_sale, post_client_payment_to_ledger
-- (an allocated_to-only update changes no money and it already returns).
-- No historical row is rewritten: the new columns start NULL / 0.
--
-- Restore: every trigger touched keeps its is_restoring() guard first. The
-- restore copies rows column by column (jsonb_populate_record), so the new
-- columns travel with new backups and default correctly for older ones.
--
-- Signatures unchanged, no new overload. Grants restated, PUBLIC and anon
-- revoked. Volatility kept (_client_balance and audit_sale_ledger STABLE,
-- the rest VOLATILE).
--
-- Guards: each replaced body must be the one read on 2 Dec 2026 (prod; dev
-- where it differs) or already carry this migration's marker.

DO $guard$
DECLARE
  r record;
  v_def text;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      ('public._fifo_replay_client_payments(uuid,text)',                       ARRAY['5e51015a29b6bb9bdd5fc9aba0e3deee']),
      ('public._client_balance(uuid,text)',                                    ARRAY['3bb2e8ee08550bec8a0aa021dbabffd7']),
      ('public._trg_payments_recalc_outstanding()',                            ARRAY['8e36a5c5626985b83d9d8f5fc65d13df']),
      ('public._trg_sales_recalc_outstanding()',                               ARRAY['3e0d902e3a47176ee97c2140a30ef128']),
      ('public.gl_post_client_payments()',                                     ARRAY['ef5fabbc990c04d75e1fd1583e7326d9']),
      ('public.post_sale_to_ledger()',                                         ARRAY['ac0680581abb8c946171ea48e5daff62']),
      ('public.settle_client_payment(text,uuid,text,numeric,date,text,text,text)', ARRAY['1177efbf6644a3fb85ac90ecbe5d3ef0']),
      ('public.settle_sale_payment(text,numeric,uuid,text,date)',              ARRAY['8f70aed05569e114e8bd0fa16b738015']),
      ('public.audit_sale_ledger(uuid)',                                       ARRAY['9c82e4625a82fa44b85ec3cda3dfb80c','9569ca549f5c63e32613e75b00d85ac7'])
    ) AS v(sig, md5s)
  LOOP
    v_def := pg_get_functiondef(r.sig::regprocedure);
    IF NOT (md5(v_def) = ANY (r.md5s))
       AND position('collections_are_receipts' IN v_def) = 0 THEN
      RAISE EXCEPTION '% is not the body this migration was written against (md5 %). Aborting.',
        r.sig, md5(v_def);
    END IF;
  END LOOP;
END
$guard$;

-- ── columns ─────────────────────────────────────────────────────────────────
ALTER TABLE public.client_payments ADD COLUMN IF NOT EXISTS allocated_to jsonb;
ALTER TABLE public.client_payments ADD COLUMN IF NOT EXISTS for_sale_id  text;
ALTER TABLE public.sales           ADD COLUMN IF NOT EXISTS receipt_paid numeric NOT NULL DEFAULT 0;

COMMENT ON COLUMN public.client_payments.allocated_to IS
  'Bills this receipt''s money is on, [{sale_id, amount}], written only by _fifo_replay_client_payments. NULL = a receipt recorded before 20270104 (pays credit bills only).';
COMMENT ON COLUMN public.client_payments.for_sale_id IS
  'The bill a one-bill Record payment was made against; the replay fills it first.';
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
-- credit_part_payment_is_a_payment (20270101)
-- collections_are_receipts (20270104)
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
    SELECT id, amount, for_sale_id, allocated_to
      FROM public.client_payments
     WHERE tenant_id = p_tenant_id AND client_id = p_client_id
       AND deleted_at IS NULL AND allocated_to IS NOT NULL
     ORDER BY date ASC, created_at ASC, id ASC
  LOOP
    v_left  := GREATEST(0, ROUND(COALESCE(pay.amount, 0)::numeric, 2));
    v_alloc := '[]'::jsonb;

    IF pay.for_sale_id IS NOT NULL THEN
      i := array_position(v_ids, pay.for_sale_id);
      IF i IS NOT NULL THEN
        v_take := LEAST(v_left, v_total[i] - v_base[i] - v_new[i]);
        IF v_take > 0 THEN
          v_new[i] := v_new[i] + v_take;
          v_left   := v_left - v_take;
          v_alloc  := v_alloc || jsonb_build_object('sale_id', v_ids[i], 'amount', v_take);
        END IF;
      END IF;
    END IF;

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

    UPDATE public.invoices
       SET paid_amount = v_target, payment_status = v_tstatus
     WHERE id = 'INV-' || v_ids[i] AND tenant_id = p_tenant_id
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
-- return_credit_in_client_balance (20270102)
-- collections_are_receipts (20270104)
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

  -- What new receipts put on non-credit bills (0 before 20270104).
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
-- collections_are_receipts (20270104)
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
REVOKE ALL ON FUNCTION public._trg_payments_recalc_outstanding() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public._trg_payments_recalc_outstanding() TO authenticated, service_role;

-- ── the GL trigger: an allocated_to write by the replay is not a new posting ─
CREATE OR REPLACE FUNCTION public.gl_post_client_payments()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- collections_are_receipts (20270104)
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
REVOKE ALL ON FUNCTION public.gl_post_client_payments() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.gl_post_client_payments() TO authenticated, service_role;

-- ── the sales trigger: receipt money on a non-credit bill re-allocates ──────
CREATE OR REPLACE FUNCTION public._trg_sales_recalc_outstanding()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- credit_part_payment_is_a_payment (20270101)
-- collections_are_receipts (20270104)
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
REVOKE ALL ON FUNCTION public._trg_sales_recalc_outstanding() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public._trg_sales_recalc_outstanding() TO authenticated, service_role;

-- ── post_sale_to_ledger: a bill posts its own money, never a receipt's ─────
-- Asserted string replacement: two lines, each must occur exactly once.
DO $psl$
DECLARE
  v_def  text := pg_get_functiondef('public.post_sale_to_ledger()'::regprocedure);
  v_new  text;
  a1     text := E'  v_amount   numeric := COALESCE(NEW."paidAmount", 0);\n';
  b1     text := E'  v_amount   numeric := COALESCE(NEW."paidAmount", 0) - COALESCE(NEW.receipt_paid, 0);\n';
  a2     text := E'    v_delta  := v_amount - COALESCE(OLD."paidAmount", 0);\n';
  b2     text := E'    -- collections_are_receipts (20270104): receipt money on the bill is\n'
              || E'    -- posted by its client_payments row, so only the bill''s own money counts.\n'
              || E'    v_delta  := v_amount - (COALESCE(OLD."paidAmount", 0) - COALESCE(OLD.receipt_paid, 0));\n';
  n      int;
BEGIN
  IF position('collections_are_receipts' IN v_def) > 0 THEN
    RAISE NOTICE 'post_sale_to_ledger already carries this change; left as it is.';
  ELSE
    n := (length(v_def) - length(replace(v_def, a1, ''))) / length(a1);
    IF n <> 1 THEN RAISE EXCEPTION 'post_sale_to_ledger: anchor 1 found % times. Aborting.', n; END IF;
    n := (length(v_def) - length(replace(v_def, a2, ''))) / length(a2);
    IF n <> 1 THEN RAISE EXCEPTION 'post_sale_to_ledger: anchor 2 found % times. Aborting.', n; END IF;
    v_new := replace(replace(v_def, a1, b1), a2, b2);
    EXECUTE v_new;
  END IF;
END
$psl$;

ALTER FUNCTION public.post_sale_to_ledger() VOLATILE;
REVOKE ALL ON FUNCTION public.post_sale_to_ledger() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_sale_to_ledger() TO authenticated, service_role;

-- ── settle_client_payment: one receipt for the whole amount ─────────────────
CREATE OR REPLACE FUNCTION public.settle_client_payment(p_id text, p_tenant_id uuid, p_client_id text, p_amount numeric, p_date date, p_method text DEFAULT 'CASH'::text, p_notes text DEFAULT NULL::text, p_recorded_by text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- collections_are_receipts (20270104)
DECLARE
  v_alloc     jsonb;
  v_allocated numeric := 0;
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  IF UPPER(COALESCE(p_method, '')) IN ('CREDIT', 'CREDIT_SALE', 'UDHAAR') THEN
    RAISE EXCEPTION 'Choose how the money was paid (Cash, UPI or Bank). "%" is not a payment method.', p_method
      USING ERRCODE = '22023';
  END IF;

  -- A resend of the same op id (desktop outbox, phone queue) is answered as a
  -- duplicate and records nothing.
  INSERT INTO public.processed_ops (fn, op_id, tenant_id)
  VALUES ('settle_client_payment', p_id, p_tenant_id)
  ON CONFLICT DO NOTHING;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('duplicate', true, 'allocated', 0, 'unallocated', 0, 'cash_sale_portion', 0, 'payment_row_amount', 0);
  END IF;

  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'amount must be positive';
  END IF;

  -- One receipt for everything received. Its triggers post the cash book and
  -- the journal once, and the replay spreads it over the client's open bills,
  -- oldest first (allocated_to); what is left is an advance.
  INSERT INTO public.client_payments
    (id, tenant_id, client_id, amount, date, payment_method, notes, recorded_by, allocated_to)
  VALUES
    (p_id, p_tenant_id, p_client_id, p_amount, p_date, p_method, p_notes, p_recorded_by, '[]'::jsonb)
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

ALTER FUNCTION public.settle_client_payment(text, uuid, text, numeric, date, text, text, text) VOLATILE;
REVOKE ALL ON FUNCTION public.settle_client_payment(text, uuid, text, numeric, date, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.settle_client_payment(text, uuid, text, numeric, date, text, text, text) TO authenticated, service_role;

-- ── settle_sale_payment: a client's non-credit bill gets a pinned receipt ───
CREATE OR REPLACE FUNCTION public.settle_sale_payment(p_sale_id text, p_amount numeric, p_tenant_id uuid, p_method text DEFAULT NULL::text, p_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- credit_part_payment_is_a_payment (20270101)
-- collections_are_receipts (20270104)
DECLARE
  v_sale   record;
  v_total  numeric;
  v_paid   numeric;
  v_status text;
  v_method text := NULLIF(UPPER(TRIM(COALESCE(p_method, ''))), '');
  v_when   date := COALESCE(p_date, (now() AT TIME ZONE 'Asia/Kolkata')::date);
  v_take   numeric := 0;
  v_pay_id text;
  v_client boolean;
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

  SELECT * INTO v_sale
    FROM public.sales
   WHERE id = p_sale_id AND tenant_id = p_tenant_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Sale % not found for tenant %', p_sale_id, p_tenant_id;
  END IF;

  v_total := ROUND(COALESCE(v_sale."totalAmount", 0)::numeric, 2);
  v_client := v_sale."shopId" IS NOT NULL
     AND v_sale.deleted_at IS NULL
     AND v_sale.voided_at IS NULL
     AND EXISTS (SELECT 1 FROM public.clients c
                  WHERE c.id = v_sale."shopId" AND c.tenant_id = p_tenant_id);

  -- A live bill of a real client: the money is a client receipt. Capped, as
  -- before, at what this bill still owes.
  --   CREDIT bill: an old-style receipt (credit bills, oldest first), as
  --   20270101 made it.
  --   Any other bill: a receipt pinned to this bill (for_sale_id); the
  --   replay puts it on this bill first.
  IF v_client THEN
    v_take := LEAST(ROUND(p_amount::numeric, 2),
                    GREATEST(0, v_total - ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2)));
    IF v_sale."paymentMethod" IS DISTINCT FROM 'CREDIT'
       AND UPPER(COALESCE(v_sale."paymentStatus", '')) NOT IN ('UNPAID','PARTIAL','PENDING','CREDIT')
       AND COALESCE(v_sale.receipt_paid, 0) = 0 THEN
      v_take := 0;  -- a settled bill: nothing to take
    END IF;
    IF v_take > 0 THEN
      v_pay_id := 'CP-' || p_sale_id || '-' || substr(md5(gen_random_uuid()::text), 1, 10);
      IF v_sale."paymentMethod" = 'CREDIT' THEN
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

ALTER FUNCTION public.settle_sale_payment(text, numeric, uuid, text, date) VOLATILE;
REVOKE ALL ON FUNCTION public.settle_sale_payment(text,numeric,uuid,text,date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.settle_sale_payment(text,numeric,uuid,text,date) TO authenticated, service_role;

-- ── audit_sale_ledger: the cash book holds a bill's own money only ──────────
CREATE OR REPLACE FUNCTION public.audit_sale_ledger(p_tenant_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(sale_id text, tenant_id uuid, sale_date text, method text, paid numeric, posted numeric, gap numeric, rows integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  -- collections_are_receipts (20270104): receipt money on a bill is posted by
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
