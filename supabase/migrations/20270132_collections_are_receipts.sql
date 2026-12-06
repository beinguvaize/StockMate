-- Every collection is one editable receipt
-- ============================================================================
--
-- Reworked 6 Dec 2026 (was 20270104_collections_are_receipts, written against
-- production as it was on 2 Dec). Re-derived from production as of 6 Dec:
--   * settle_sale_payment is the 6-argument function of 20270104
--     (p_op_id, resend guard). It is replaced IN PLACE (same 6 arguments, no
--     new overload); the resend guard is kept and also covers the new
--     pinned receipt: with an op id its id is derived from the op id, and a
--     resend answers with the first call's receipt.
--   * post_sale_to_ledger is the 20270109 body (accounts provisioned once).
--     The same two lines change as before; everything 20270109 added stays.
--   * sales.receipt_paid is nullable (DEFAULT 0, NULL reads as 0): the shop
--     restore inserts every column from the file, and a backup taken before
--     this migration has no receipt_paid key, so NOT NULL would have made
--     every older backup unrestorable.
--   * The other seven bodies are unchanged on production since 2 Dec (md5s
--     below were re-read on 6 Dec).
--   * Added on the owner's decision of 6 Dec, "Collect payment with bills
--     ticked": settle_client_payment(..., p_bills text[]) puts the receipt on
--     the ticked bills first, in order (client_payments.for_bills), so no app
--     writes a bill's or an invoice's paid amount any more. The replay now
--     also writes a bill's live GST invoice, not only 'INV-' || bill, so the
--     sale + invoice pair carry the same paid amount.
-- Nothing here touches process_sale, edit_sale, void_sale, unvoid_sale,
-- bill numbers, device_id or the cash-book tombstones: a bill's receipt money
-- is given back by the replay when it is voided or deleted, as before.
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
-- Signatures: settle_client_payment gains p_bills text[] DEFAULT NULL (the
-- 8-argument signature is dropped, its grants copied); every other signature
-- is unchanged. Grants: the trigger functions keep production's ACL
-- untouched; the callable ones are restated exactly as production has them. Volatility kept (_client_balance and audit_sale_ledger STABLE,
-- the rest VOLATILE).
--
-- Guards: each replaced body must be the one production holds on 6 Dec 2026
-- (md5 of pg_get_functiondef, listed in the guard below), or nothing runs.

DO $guard$
DECLARE
  r record;
  v_def text;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      -- md5(pg_get_functiondef(...)) read from production, 6 Dec 2026
      ('public._fifo_replay_client_payments(uuid,text)',                            '5e51015a29b6bb9bdd5fc9aba0e3deee'),
      ('public._client_balance(uuid,text)',                                         '3bb2e8ee08550bec8a0aa021dbabffd7'),
      ('public._trg_payments_recalc_outstanding()',                                 '8e36a5c5626985b83d9d8f5fc65d13df'),
      ('public._trg_sales_recalc_outstanding()',                                    '3e0d902e3a47176ee97c2140a30ef128'),
      ('public.gl_post_client_payments()',                                          'ef5fabbc990c04d75e1fd1583e7326d9'),
      ('public.post_sale_to_ledger()',                                              'd180002878651863b8ee9627669ef312'),
      ('public.settle_client_payment(text,uuid,text,numeric,date,text,text,text)',  '1177efbf6644a3fb85ac90ecbe5d3ef0'),
      ('public.settle_sale_payment(text,numeric,uuid,text,date,text)',              'e5235f32201c3624ae076e0393e16ba3'),
      ('public.audit_sale_ledger(uuid)',                                            '9c82e4625a82fa44b85ec3cda3dfb80c')
    ) AS v(sig, want)
  LOOP
    IF to_regprocedure(r.sig) IS NULL THEN
      RAISE EXCEPTION '% does not exist. Aborting.', r.sig;
    END IF;
    v_def := pg_get_functiondef(r.sig::regprocedure);
    IF md5(v_def) <> r.want THEN
      RAISE EXCEPTION '% is not the body this migration was written against (md5 %, want %). Aborting.',
        r.sig, md5(v_def), r.want;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'settle_sale_payment'
        AND pronamespace = 'public'::regnamespace) <> 1
     OR (SELECT count(*) FROM pg_proc WHERE proname = 'settle_client_payment'
        AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'settle_sale_payment or settle_client_payment has more than one signature: resolve that first';
  END IF;
  -- settle_client_payment changes signature: its grants must be the ones copied below.
  IF (SELECT proacl::text FROM pg_proc WHERE oid = 'public.settle_client_payment(text,uuid,text,numeric,date,text,text,text)'::regprocedure)
     IS DISTINCT FROM '{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}'
     OR (SELECT pg_get_userbyid(proowner) FROM pg_proc WHERE oid = 'public.settle_client_payment(text,uuid,text,numeric,date,text,text,text)'::regprocedure) <> 'postgres' THEN
    RAISE EXCEPTION 'settle_client_payment grants or owner are not the ones read on production: re-read and update the copy';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
              AND ((table_name = 'sales' AND column_name = 'receipt_paid')
                OR (table_name = 'client_payments' AND column_name IN ('allocated_to', 'for_sale_id', 'for_bills')))) THEN
    RAISE EXCEPTION 'a column this migration adds already exists: it has run, or something else added it';
  END IF;
END
$guard$;

-- ── columns ─────────────────────────────────────────────────────────────────
-- All nullable: a backup taken before this migration restores them as NULL
-- (no receipt money, an old receipt), which is exactly what those rows were.
ALTER TABLE public.client_payments ADD COLUMN allocated_to jsonb;
ALTER TABLE public.client_payments ADD COLUMN for_sale_id  text;
ALTER TABLE public.client_payments ADD COLUMN for_bills    text[];
ALTER TABLE public.sales           ADD COLUMN receipt_paid numeric DEFAULT 0;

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

NOTIFY pgrst, 'reload schema';
