-- Money paid on a credit bill is a client payment
-- ============================================================================
--
-- The fault (production catalog, read 30 Nov 2026):
--
--   _fifo_replay_client_payments(tenant, client) is the one allocator for a
--   client's credit bills. It puts every live CREDIT sale of the client back
--   to paidAmount 0 / UNPAID and refills them oldest first from the pool =
--   the client's live client_payments rows. The client_payments trigger runs
--   it on every payment change.
--
--   Two writers put money on a credit bill WITHOUT a client_payments row:
--     * process_sale, a CREDIT sale with p_paid_amount > 0 (part paid at the
--       counter) wrote sales."paidAmount" directly;
--     * settle_sale_payment ("Record payment" on one bill) did the same.
--   The next payment from that client ran the replay, which did not know
--   about that money and wiped it. post_sale_to_ledger posts nothing for a
--   CREDIT sale, so the cash never reached the cash book either.
--
--   Separately, a new credit sale for a client holding an advance stayed
--   UNPAID until the next payment: the sales trigger only re-summed the
--   balance (_recalc_outstanding_for_client), it never allocated.
--
-- The fix:
--
--   1. process_sale -- a CREDIT sale for a real client with a paid part now
--      records that part as a client_payments row, id 'CP-' || sale id
--      (ON CONFLICT DO NOTHING: an offline resend of the same sale cannot
--      double it; the sale's own replay guard returns earlier anyway), dated
--      the sale's date, method CASH (process_sale has no parameter for the
--      method of the part paid on a credit bill, and neither app sends one).
--      The payment's triggers post the cash book and the GL receipt and run
--      the replay, so the bill ends with what the replay allocates. The sale
--      row is still inserted with the paid part first, so the credit limit
--      check and everything before the replay are unchanged. A CREDIT sale
--      with no client, or a client id that is not in clients, is untouched.
--      Edited by asserted string replacement only (dev's body is behind
--      production's; the anchor exists once in both).
--
--   2. settle_sale_payment -- on a live CREDIT sale with a real client the
--      money becomes a client_payments row (capped, as before, at what this
--      bill still owes) and the answer is read back after the replay. Same
--      signature, same keys, plus 'recorded' and 'payment_id'. With FIFO the
--      money can land on an older bill of the same client; the client's total
--      is right either way. Every other sale: the old path, unchanged.
--
--   3. _trg_sales_recalc_outstanding -- inserting, deleting, voiding or
--      un-voiding a CREDIT sale, or changing its total, client, method, date
--      or created_at, now runs the replay for the client (and the old client
--      when it moved), so an advance is applied at once. Anything else runs
--      the old recalc. Recursion: the replay sets the transaction-local flag
--      app.fifo_replay = 'on' around its own writes and this trigger returns
--      at once while it is set (the replay re-sums the balance itself at the
--      end). A GUC set inside a sub-transaction that fails is rolled back with
--      it, so the flag cannot leak.
--
--   4. _fifo_replay_client_payments -- the same allocation, but it computes
--      each bill's target first and writes only the bills (and invoices) whose
--      paid amount or status actually changes, instead of rewriting every
--      credit bill of the client twice. With (3) the replay runs on every
--      credit sale, so this keeps the per-sale cost at the rows that move.
--      Order gains id as a final tie-break so equal timestamps are stable.
--      Invoices of voided credit bills are still reset to 0 / UNPAID, as the
--      old reset did. A "shopId" that is not a client of the shop (it can
--      hold no payments: client_payments.client_id references clients) is
--      only re-summed, so (3) cannot zero a paid amount on such a bill.
--
-- GL / cash book (read 30 Nov 2026): a client_payments row posts one
-- account_transactions row (post_client_payment_to_ledger, ref_type PAYMENT)
-- and one PAYMENT journal, Dr 1000 / Cr 1100 (gl_post_client_payments).
-- gl_post_sale_receipts only posts ref_type SALE. The replay's paidAmount /
-- paymentStatus writes on a CREDIT sale post nothing: gl_post_sales returns
-- early when only those change, post_sale_to_ledger posts nothing for CREDIT.
--
-- Restore: every trigger touched keeps its is_restoring() guard first.
--
-- Signatures unchanged, no new overload. Grants restated as production has
-- them, with PUBLIC and anon revoked.
--
-- Guards: each replaced body must be the one read on 30 Nov 2026 or already
-- carry this migration's marker; anything else aborts the whole migration.
--   _fifo_replay_client_payments   cc5d88cbda55db0e2070489577ab0eb3 (prod = dev)
--   _trg_sales_recalc_outstanding  93e932a2f24287993b585e59392486f8 (prod)
--                                  cfa8e461c495eb1b8596b0653f5f56c9 (dev, comment only)
--   settle_sale_payment            66433d8f58be460e309555ace5a71c9a (prod = dev)
--   process_sale                   anchor must occur exactly once
--   edit_client_payment            372c9edad1bf4c09409c7220213df7df (prod; section 5)
--   delete_client_payment          1f39a632017af66eeb53eb4403139c23 (prod; section 5)

DO $guard$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      ('public._fifo_replay_client_payments(uuid,text)',          ARRAY['cc5d88cbda55db0e2070489577ab0eb3']),
      ('public._trg_sales_recalc_outstanding()',                  ARRAY['93e932a2f24287993b585e59392486f8','cfa8e461c495eb1b8596b0653f5f56c9']),
      ('public.settle_sale_payment(text,numeric,uuid,text,date)', ARRAY['66433d8f58be460e309555ace5a71c9a'])
    ) AS v(sig, md5s)
  LOOP
    IF NOT (md5(pg_get_functiondef(r.sig::regprocedure)) = ANY (r.md5s))
       AND position('credit_part_payment_is_a_payment' IN pg_get_functiondef(r.sig::regprocedure)) = 0 THEN
      RAISE EXCEPTION '% is not the body this migration was written against (md5 %). Aborting.',
        r.sig, md5(pg_get_functiondef(r.sig::regprocedure));
    END IF;
  END LOOP;
END
$guard$;

-- ── 4. the replay: same allocation, writes only what changes ──────────────
CREATE OR REPLACE FUNCTION public._fifo_replay_client_payments(p_tenant_id uuid, p_client_id text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
-- credit_part_payment_is_a_payment (20270101)
DECLARE
  sale_rec     RECORD;
  v_pool       NUMERIC;
  v_alloc      NUMERIC;
  v_new_status TEXT;
  v_prev_flag  TEXT := COALESCE(current_setting('app.fifo_replay', true), '');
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

  -- The sales trigger stands aside for the replay's own writes.
  PERFORM set_config('app.fifo_replay', 'on', true);

  -- Pool = sum of all active (non-deleted) payments for this client.
  SELECT COALESCE(SUM(amount), 0) INTO v_pool
  FROM public.client_payments
  WHERE tenant_id = p_tenant_id
    AND client_id = p_client_id
    AND deleted_at IS NULL;

  -- FIFO across the oldest credit sales first. Every live credit sale gets a
  -- target (what the old reset-then-refill left on it); only a bill whose
  -- paid amount or status differs from its target is written.
  FOR sale_rec IN
    SELECT id, "totalAmount", "paidAmount", "paymentStatus"
    FROM public.sales
    WHERE tenant_id = p_tenant_id
      AND "shopId"  = p_client_id
      AND "paymentMethod" = 'CREDIT'
      AND deleted_at IS NULL
      AND voided_at  IS NULL
    ORDER BY date ASC, created_at ASC, id ASC
  LOOP
    IF v_pool > 0 THEN
      v_alloc      := LEAST(v_pool, sale_rec."totalAmount");
      v_new_status := CASE WHEN v_alloc >= sale_rec."totalAmount" THEN 'PAID' ELSE 'PARTIAL' END;
      v_pool       := v_pool - v_alloc;
    ELSE
      v_alloc      := 0;
      v_new_status := 'UNPAID';
    END IF;

    IF sale_rec."paidAmount" IS DISTINCT FROM v_alloc
       OR sale_rec."paymentStatus" IS DISTINCT FROM v_new_status THEN
      UPDATE public.sales
      SET "paidAmount" = v_alloc, "paymentStatus" = v_new_status
      WHERE id = sale_rec.id AND tenant_id = p_tenant_id;
    END IF;

    UPDATE public.invoices
    SET paid_amount = v_alloc, payment_status = v_new_status
    WHERE id = 'INV-' || sale_rec.id AND tenant_id = p_tenant_id
      AND (paid_amount IS DISTINCT FROM v_alloc OR payment_status IS DISTINCT FROM v_new_status);
  END LOOP;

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

REVOKE ALL ON FUNCTION public._fifo_replay_client_payments(uuid,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._fifo_replay_client_payments(uuid,text) TO service_role;

-- ── 3. the sales trigger: a credit sale change re-allocates ──────────────
CREATE OR REPLACE FUNCTION public._trg_sales_recalc_outstanding()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- credit_part_payment_is_a_payment (20270101)
DECLARE
  v_replay boolean := false;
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
    IF NEW."paymentMethod" = 'CREDIT' AND NEW."shopId" IS NOT NULL THEN
      PERFORM public._fifo_replay_client_payments(NEW.tenant_id, NEW."shopId");
    ELSE
      PERFORM public._recalc_outstanding_for_client(NEW.tenant_id, NEW."shopId");
    END IF;
  ELSIF TG_OP = 'DELETE' THEN
    IF OLD."paymentMethod" = 'CREDIT' AND OLD."shopId" IS NOT NULL THEN
      PERFORM public._fifo_replay_client_payments(OLD.tenant_id, OLD."shopId");
    ELSE
      PERFORM public._recalc_outstanding_for_client(OLD.tenant_id, OLD."shopId");
    END IF;
  ELSE
    v_replay := (OLD."paymentMethod" = 'CREDIT' OR NEW."paymentMethod" = 'CREDIT')
      AND (   OLD."totalAmount"   IS DISTINCT FROM NEW."totalAmount"
           OR OLD."shopId"        IS DISTINCT FROM NEW."shopId"
           OR OLD."paymentMethod" IS DISTINCT FROM NEW."paymentMethod"
           OR OLD.date            IS DISTINCT FROM NEW.date
           OR OLD.created_at      IS DISTINCT FROM NEW.created_at
           OR (OLD.deleted_at IS NULL) <> (NEW.deleted_at IS NULL)
           OR (OLD.voided_at  IS NULL) <> (NEW.voided_at  IS NULL));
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

REVOKE ALL ON FUNCTION public._trg_sales_recalc_outstanding() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public._trg_sales_recalc_outstanding() TO authenticated, service_role;

-- ── 2. settle_sale_payment: on a credit bill the money is a payment ─────────
CREATE OR REPLACE FUNCTION public.settle_sale_payment(p_sale_id text, p_amount numeric, p_tenant_id uuid, p_method text DEFAULT NULL::text, p_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- credit_part_payment_is_a_payment (20270101)
DECLARE
  v_sale   record;
  v_total  numeric;
  v_paid   numeric;
  v_status text;
  v_method text := NULLIF(UPPER(TRIM(COALESCE(p_method, ''))), '');
  v_when   date := COALESCE(p_date, (now() AT TIME ZONE 'Asia/Kolkata')::date);
  v_take   numeric := 0;
  v_pay_id text;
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

  -- A live credit bill of a real client: the money is a client payment. The
  -- replay its trigger runs is the only writer of a credit bill's paid amount
  -- (oldest bill first), so a direct write here would be wiped by the next
  -- payment. Capped at what this bill still owes, as before.
  IF v_sale."paymentMethod" = 'CREDIT'
     AND v_sale."shopId" IS NOT NULL
     AND v_sale.deleted_at IS NULL
     AND v_sale.voided_at IS NULL
     AND EXISTS (SELECT 1 FROM public.clients c
                  WHERE c.id = v_sale."shopId" AND c.tenant_id = p_tenant_id) THEN
    v_take := LEAST(ROUND(p_amount::numeric, 2),
                    GREATEST(0, v_total - ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2)));
    IF v_take > 0 THEN
      v_pay_id := 'CP-' || p_sale_id || '-' || substr(md5(gen_random_uuid()::text), 1, 10);
      INSERT INTO public.client_payments
        (id, tenant_id, client_id, amount, date, payment_method, notes, recorded_by)
      VALUES
        (v_pay_id, p_tenant_id, v_sale."shopId", v_take, v_when::text,
         COALESCE(v_method, 'CASH'), 'Payment on bill ' || p_sale_id, (auth.uid())::text);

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

REVOKE ALL ON FUNCTION public.settle_sale_payment(text,numeric,uuid,text,date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.settle_sale_payment(text,numeric,uuid,text,date) TO authenticated, service_role;

-- ── 1. process_sale: asserted string replacement of the live body ──────────
DO $ps$
DECLARE
  v_oid    oid;
  v_n      int;
  v_def    text;
  v_new    text;
  v_anchor text := E'    ON CONFLICT (id) DO NOTHING;\n  END IF;\nEND;\n$function$';
  v_hits   int;
  v_add    text := E'    ON CONFLICT (id) DO NOTHING;\n  END IF;\n'
    || E'\n'
    || E'  -- credit_part_payment_is_a_payment (20270101)\n'
    || E'  -- Money paid on a credit bill is a client payment. The replay that its\n'
    || E'  -- trigger runs owns a credit bill''s paid amount (oldest bill first); a\n'
    || E'  -- paidAmount written only on the sale was wiped by the next payment and\n'
    || E'  -- never reached the cash book. The id follows the sale, so a resend of\n'
    || E'  -- the same sale cannot record it twice. CASH: no parameter carries the\n'
    || E'  -- method of a part paid on a credit bill. The run with no payment also\n'
    || E'  -- applies any advance and brings the invoice written above in line.\n'
    || E'  IF p_payment_method = ''CREDIT'' AND p_shop_id IS NOT NULL\n'
    || E'     AND EXISTS (SELECT 1 FROM public.clients\n'
    || E'                  WHERE id = p_shop_id AND tenant_id = v_tenant_id) THEN\n'
    || E'    IF v_paid > 0 THEN\n'
    || E'      INSERT INTO public.client_payments\n'
    || E'        (id, tenant_id, client_id, amount, date, payment_method, notes, recorded_by)\n'
    || E'      VALUES\n'
    || E'        (''CP-'' || p_id, v_tenant_id, p_shop_id, v_paid,\n'
    || E'         COALESCE(NULLIF(p_date, ''''), to_char(now() AT TIME ZONE ''Asia/Kolkata'', ''YYYY-MM-DD'')),\n'
    || E'         ''CASH'', ''Paid on bill '' || p_id, p_user_id::text)\n'
    || E'      ON CONFLICT (id) DO NOTHING;\n'
    || E'    END IF;\n'
    || E'    IF v_paid <= 0 OR NOT FOUND THEN\n'
    || E'      PERFORM public._fifo_replay_client_payments(v_tenant_id, p_shop_id);\n'
    || E'    END IF;\n'
    || E'  END IF;\n'
    || E'END;\n$function$';
BEGIN
  SELECT count(*), min(p.oid) INTO v_n, v_oid
    FROM pg_proc p
   WHERE p.proname = 'process_sale' AND p.pronamespace = 'public'::regnamespace;
  IF v_n <> 1 THEN
    RAISE EXCEPTION 'process_sale: expected exactly one function, found %. Aborting.', v_n;
  END IF;

  v_def := pg_get_functiondef(v_oid);

  IF position('credit_part_payment_is_a_payment' IN v_def) > 0 THEN
    RAISE NOTICE 'process_sale already carries this change; left as it is.';
  ELSE
    v_hits := (length(v_def) - length(replace(v_def, v_anchor, ''))) / length(v_anchor);
    IF v_hits <> 1 THEN
      RAISE EXCEPTION 'process_sale: anchor found % times (expected exactly 1). Aborting.', v_hits;
    END IF;
    v_new := replace(v_def, v_anchor, v_add);
    EXECUTE v_new;
  END IF;

  EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon', v_oid::regprocedure);
  EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated, service_role', v_oid::regprocedure);
END
$ps$;

-- ── 5. edit / delete a receipt: the trigger's replay is the only allocator ──
-- Both used to run their own allocation loop AFTER the client_payments
-- trigger had already run the replay. That loop included voided credit bills
-- and wrote their status, so editing a receipt could put money on a voided
-- bill (status VOIDED -> PARTIAL) and take it off a live one (test, 30 Nov
-- 2026: void a 100 bill with 30 paid, edit the receipt to 40 -> the voided
-- bill 40 PARTIAL, the live 50 bill 0 UNPAID). The loop and the trailing
-- re-sum go; the UPDATE of client_payments fires the replay, which allocates
-- and re-sums. Same signatures, same answers.
--   edit_client_payment    372c9edad1bf4c09409c7220213df7df (prod; copied to dev)
--   delete_client_payment  1f39a632017af66eeb53eb4403139c23 (prod; copied to dev)
DO $guard2$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      ('public.edit_client_payment(uuid,text,numeric,text,date,text)', '372c9edad1bf4c09409c7220213df7df'),
      ('public.delete_client_payment(uuid,text)',                      '1f39a632017af66eeb53eb4403139c23')
    ) AS v(sig, want)
  LOOP
    IF md5(pg_get_functiondef(r.sig::regprocedure)) <> r.want
       AND position('credit_part_payment_is_a_payment' IN pg_get_functiondef(r.sig::regprocedure)) = 0 THEN
      RAISE EXCEPTION '% is not the body this migration was written against (md5 %). Aborting.',
        r.sig, md5(pg_get_functiondef(r.sig::regprocedure));
    END IF;
  END LOOP;
END
$guard2$;

CREATE OR REPLACE FUNCTION public.delete_client_payment(p_tenant_id uuid, p_payment_id text)
 RETURNS numeric
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- credit_part_payment_is_a_payment (20270101)
DECLARE
  v_amount numeric;
  v_client text;
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  SELECT amount, client_id INTO v_amount, v_client
  FROM public.client_payments
  WHERE id = p_payment_id AND tenant_id = p_tenant_id AND deleted_at IS NULL
  FOR UPDATE;

  IF v_amount IS NULL THEN
    RAISE EXCEPTION 'Receipt % not found, or already deleted', p_payment_id;
  END IF;

  -- The client_payments triggers drop the cash-book row and the journal and
  -- run the replay, which re-allocates the client's credit bills and re-sums.
  UPDATE public.client_payments
     SET deleted_at = now()
   WHERE id = p_payment_id AND tenant_id = p_tenant_id;

  RETURN v_amount;
END $function$;

CREATE OR REPLACE FUNCTION public.edit_client_payment(p_tenant_id uuid, p_payment_id text, p_amount numeric, p_method text DEFAULT NULL::text, p_date date DEFAULT NULL::date, p_notes text DEFAULT NULL::text)
 RETURNS numeric
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- credit_part_payment_is_a_payment (20270101)
DECLARE
  v_client text;
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'Amount must be positive';
  END IF;

  SELECT client_id INTO v_client
  FROM public.client_payments
  WHERE tenant_id = p_tenant_id AND id = p_payment_id AND deleted_at IS NULL
  FOR UPDATE;

  IF v_client IS NULL THEN
    RAISE EXCEPTION 'Receipt % not found, or already deleted', p_payment_id;
  END IF;

  -- The client_payments triggers repost the cash-book row and the journal
  -- and run the replay, which re-allocates the client's credit bills.
  UPDATE public.client_payments
     SET amount         = p_amount,
         payment_method = COALESCE(p_method, payment_method),
         date           = COALESCE(p_date::text, date),
         notes          = COALESCE(p_notes, notes),
         updated_at     = now()
   WHERE id = p_payment_id AND tenant_id = p_tenant_id;

  RETURN p_amount;
END $function$;

REVOKE ALL ON FUNCTION public.delete_client_payment(uuid,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_client_payment(uuid,text) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.edit_client_payment(uuid,text,numeric,text,date,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.edit_client_payment(uuid,text,numeric,text,date,text) TO authenticated, service_role;
