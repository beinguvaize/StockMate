-- A purchase takes out of the cash book and the GL what was paid for it
-- ============================================================================
--
-- Replaces 20270106 (never applied; on hold), which fixed only part (a).
--
-- The faults (captured production text):
--   (a) post_purchase_to_ledger (md5 7b6f947e9ae10865892594a60a46e715) posts
--       total_amount OUT for a non-credit line however little was paid: a
--       CASH line of 100 with 40 paid loses 100 from the cash book, and the
--       60 paid later posts again (160 for a bill of 100).
--   (b) a CREDIT line with money paid down (paid_amount > 0: how web and
--       phone save every part-paid purchase) posts nothing: the 40 that left
--       the till never reaches the cash book.
--   (c) gl_post_purchase_row (md5 e0506d6b5b1f45fa71a62aad597401aa) credits the
--       whole total to Cash (non-credit) or to Payables (credit), so the GL
--       is wrong in the same two cases and disagrees with the cash book.
--
-- The rule:
--   At the purchase, the cash book and the GL record the money actually paid
--   for the line at the counter: purchase_paid_at_counter() = paid_amount
--   (when NULL: the total for a non-credit line, 0 for a credit line, which is
--   what process_purchase stores when it is not told), capped at the total,
--   less the live supplier_payments rows booked against that line (each of
--   those posts its own cash OUT and its own Dr Payables / Cr Cash). The cash
--   book posts that figure OUT (cash, for a credit line's money down); the GL
--   posts Dr Inventory total, Cr Cash that figure, Cr Payables the rest. The
--   rest leaves the cash book and Payables once, when a supplier payment
--   records it. A fully paid non-credit line and an unpaid credit line post
--   exactly what they posted before. paid_amount, suppliers.balance and
--   get_supplier_owed are not touched, so what the supplier is owed does not
--   change. An edit (total, type or date) or a delete restates with the same
--   figure, so a payment made in between is never counted twice.
--
-- Why not the sale side's pattern (20270101 writes the money down on a
-- credit bill as a client_payments row)? There, the payment replay
-- rewrites every credit bill's paidAmount from the payment rows, so money
-- not held in a row is wiped. Nothing rewrites purchases.paid_amount
-- wholesale (settle_supplier_payment and apply_supplier_advances add to it,
-- each with a linked row), and the cash book already posts purchase money
-- per line from this trigger. Posting the money down from the same trigger
-- keeps one path, adds no rows the payment screens, delete_supplier_payment
-- and edit_supplier_payment would then have to understand, and makes a
-- deleted or edited line take its money down with it.
--
-- Edits (read from production 2026-12-06): reconcile_purchase_money, which
-- edit_purchase and edit_purchase_bill call AFTER updating the row, writes
-- paid_amount without a payment row on a CASH/CREDIT switch (0, or the total)
-- and leaves it alone when a paid-in-full cash line's total changes. So:
--   * both postings now also restate when paid_amount moves, but only when
--     the figure they hold would change (a payment against the line moves
--     paid_amount and its linked row together, so it changes nothing);
--   * reconcile_purchase_money keeps a non-credit line that was paid in full
--     paid in full when its total changes (before, the trigger posted the new
--     total from total_amount; now it posts what is paid, so paid must move).
-- Every other writer of paid_amount was read and adds or removes a linked
-- supplier_payments row of the same amount: settle_purchase_payment,
-- settle_supplier_payment, apply_supplier_advances,
-- offset_supplier_credit_note, delete_supplier_payment (and
-- edit_supplier_payment through it). process_purchase_return does not touch
-- paid_amount.
--
-- Not changed: process_purchase, stock, cost, the restore guards,
-- gl_is_credit_purchase, attributes and grants. Two faults found while
-- reading are recorded, not fixed (see the report): a credit-note offset
-- row posts cash OUT, and an edit sent with an account posts the change a
-- second time as PURCHASE_EDIT.
-- Aborts unless every live body is the captured one.

DO $chk$
DECLARE
  v1 text; v2 text; v3 text; v4 text;
BEGIN
  SELECT md5(pg_get_functiondef('public.post_purchase_to_ledger()'::regprocedure)) INTO v1;
  SELECT md5(pg_get_functiondef('public.gl_post_purchase_row(public.purchases)'::regprocedure)) INTO v2;
  SELECT md5(pg_get_functiondef('public.gl_post_purchases()'::regprocedure)) INTO v3;
  SELECT md5(pg_get_functiondef('public.reconcile_purchase_money(text,uuid,numeric,text,text,text)'::regprocedure)) INTO v4;
  IF v1 IS DISTINCT FROM '7b6f947e9ae10865892594a60a46e715' OR v2 IS DISTINCT FROM 'e0506d6b5b1f45fa71a62aad597401aa'
     OR v3 IS DISTINCT FROM '6c57ea120871375d6a41db73c38690ad' OR v4 IS DISTINCT FROM 'e95f2b373c115c714645db0c1b0faded' THEN
    RAISE EXCEPTION 'a purchase posting body is not the captured definition (md5s % / % / % / %): re-capture and re-test before applying', v1, v2, v3, v4;
  END IF;
  IF to_regprocedure('public.purchase_paid_at_counter(uuid,text,numeric,numeric,text)') IS NOT NULL THEN
    RAISE EXCEPTION 'purchase_paid_at_counter already exists: check what defined it';
  END IF;
END
$chk$;

-- One definition of "paid at the counter", used by both postings.
CREATE FUNCTION public.purchase_paid_at_counter(p_tenant_id uuid, p_purchase_id text, p_total numeric, p_paid numeric, p_payment_type text)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $function$
  SELECT GREATEST(0,
           LEAST(COALESCE(p_total, 0),
                 COALESCE(p_paid,
                          CASE WHEN UPPER(COALESCE(p_payment_type, 'CASH')) IN ('CREDIT', 'UDHAAR', 'POST-CAPITAL')
                               THEN 0 ELSE COALESCE(p_total, 0) END))
           - COALESCE((SELECT SUM(sp.amount) FROM public.supplier_payments sp
                        WHERE sp.tenant_id = p_tenant_id AND sp.purchase_id = p_purchase_id
                          AND sp.deleted_at IS NULL), 0))
$function$;
-- Internal: only the SECURITY DEFINER postings call it.
REVOKE ALL ON FUNCTION public.purchase_paid_at_counter(uuid,text,numeric,numeric,text) FROM PUBLIC;
DO $r$
DECLARE r text;
BEGIN
  FOREACH r IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
      EXECUTE format('REVOKE ALL ON FUNCTION public.purchase_paid_at_counter(uuid,text,numeric,numeric,text) FROM %I', r);
    END IF;
  END LOOP;
END
$r$;

CREATE OR REPLACE FUNCTION public.post_purchase_to_ledger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- purchase_posts_what_was_paid (20270108)
DECLARE
  v_type   text    := UPPER(COALESCE(NEW.payment_type, 'CASH'));
  v_credit boolean := v_type IN ('CREDIT', 'UDHAAR', 'POST-CAPITAL');
  v_total  numeric := COALESCE(NEW.total_amount, 0);
  -- What left the till for this line when it was bought (set below).
  v_amount numeric;
  -- Account type and mode: a credit line's money down has no method of its
  -- own (neither app sends one), so it is cash, as on the sale side (20270101).
  v_post   text;
  v_want   text;
  v_acc    record;
  v_name   text;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  v_amount := public.purchase_paid_at_counter(NEW.tenant_id, NEW.id, NEW.total_amount, NEW.paid_amount, NEW.payment_type);
  v_post   := CASE WHEN v_credit THEN 'CASH' ELSE v_type END;

  -- Legacy bill-grain posting anywhere in this bill: do not touch the bill.
  IF NEW.bill_id IS NOT NULL AND EXISTS (
    SELECT 1
      FROM account_transactions at
      JOIN purchases sib ON sib.id = at.ref_id
     WHERE at.ref_type = 'PURCHASE'
       AND at.tenant_id = NEW.tenant_id
       AND sib.bill_id  = NEW.bill_id
       AND abs(at.amount - CASE WHEN TG_OP = 'UPDATE' AND sib.id = NEW.id
                                THEN COALESCE(OLD.total_amount, 0)
                                ELSE COALESCE(sib.total_amount, 0) END) > 0.01
       -- An entry this trigger wrote carries its line's total (before
       -- 20270108) or what its line paid at the counter (since).
       AND abs(at.amount - CASE WHEN TG_OP = 'UPDATE' AND sib.id = NEW.id
             THEN public.purchase_paid_at_counter(OLD.tenant_id, OLD.id, OLD.total_amount, OLD.paid_amount, OLD.payment_type)
             ELSE public.purchase_paid_at_counter(sib.tenant_id, sib.id, sib.total_amount, sib.paid_amount, sib.payment_type) END) > 0.01
  ) THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    -- Nothing money-relevant moved: leave the ledger untouched. paid_amount
    -- counts since 20270108 (an edit's CASH/CREDIT switch and a paid-in-full
    -- line's new total move it without a payment row), but only when the
    -- figure posted would actually change: a payment booked against the line
    -- raises paid_amount and adds its linked row together, which leaves the
    -- line's own figure as it was.
    IF NEW.deleted_at IS NULL
       AND COALESCE(OLD.total_amount, 0) = v_total
       AND UPPER(COALESCE(OLD.payment_type, 'CASH')) = v_type
       AND OLD.date IS NOT DISTINCT FROM NEW.date
       AND (NEW.paid_amount IS NOT DISTINCT FROM OLD.paid_amount
            OR abs(COALESCE((SELECT SUM(amount) FROM account_transactions
                              WHERE ref_type = 'PURCHASE' AND ref_id = NEW.id AND tenant_id = NEW.tenant_id), 0)
                   - v_amount) <= 0.005) THEN
      RETURN NEW;
    END IF;
    -- Otherwise restate from scratch. Deleting first is what makes a
    -- CASH -> CREDIT switch withdraw the money movement rather than leave a
    -- stale OUT behind.
    DELETE FROM account_transactions
     WHERE ref_type = 'PURCHASE' AND ref_id = NEW.id AND tenant_id = NEW.tenant_id;
  END IF;

  -- A credit line posts only the money paid down on it, if any.
  IF v_amount <= 0 OR NEW.deleted_at IS NOT NULL THEN
    RETURN NEW;
  END IF;

  -- Idempotence: never post the same line twice.
  IF EXISTS (SELECT 1 FROM account_transactions
              WHERE ref_type = 'PURCHASE' AND ref_id = NEW.id AND tenant_id = NEW.tenant_id) THEN
    RETURN NEW;
  END IF;

  v_want := CASE v_post WHEN 'CASH' THEN 'CASH'
                        WHEN 'UPI'  THEN 'UPI'
                        ELSE 'BANK' END;

  SELECT * INTO v_acc FROM accounts
   WHERE tenant_id = NEW.tenant_id AND deleted_at IS NULL AND type = v_want
   ORDER BY is_default DESC, created_at ASC LIMIT 1;
  IF v_acc IS NULL THEN
    SELECT * INTO v_acc FROM accounts
     WHERE tenant_id = NEW.tenant_id AND deleted_at IS NULL AND type <> 'LOAN'
     ORDER BY is_default DESC, created_at ASC LIMIT 1;
  END IF;
  IF v_acc IS NULL THEN RETURN NEW; END IF;

  SELECT name INTO v_name FROM suppliers WHERE id = NEW.supplier_id;

  INSERT INTO account_transactions
    (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note)
  VALUES (
    'ATX-' || substr(md5(NEW.id || clock_timestamp()::text), 1, 12),
    NEW.tenant_id,
    -- A UPI account can be a face on a real bank account; the money lands there.
    COALESCE(v_acc.linked_bank_account_id, v_acc.id),
    COALESCE(NEW.date::date, CURRENT_DATE),
    'OUT', v_amount, v_post, 'PURCHASE', NEW.id,
    'Purchase · ' || COALESCE(v_name, 'supplier')
  );
  RETURN NEW;
END $function$;

CREATE OR REPLACE FUNCTION public.gl_post_purchase_row(p purchases)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- purchase_posts_what_was_paid (20270108)
DECLARE
  v_total numeric := COALESCE(p.total_amount, 0);
  v_journal_id uuid;
  v_paid numeric;
BEGIN
  PERFORM public.gl_drop_source_journal(p.tenant_id, 'PURCHASE', p.id::text);
  IF p.deleted_at IS NOT NULL OR v_total = 0 THEN
    RETURN;
  END IF;
  INSERT INTO public.gl_journals (tenant_id, date, reference_type, reference_id, description)
  VALUES (p.tenant_id, public.gl_txn_date(p.date, COALESCE(p.created_at::date, CURRENT_DATE)),
          'PURCHASE', p.id::text, 'Stock purchase')
  RETURNING id INTO v_journal_id;
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
  VALUES (p.tenant_id, v_journal_id, public.gl_account_id(p.tenant_id, '1200'), v_total);
  IF v_total < 0 THEN
    -- A negative line: as before, one credit line.
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (p.tenant_id, v_journal_id,
            public.gl_account_id(p.tenant_id, CASE WHEN public.gl_is_credit_purchase(p.payment_type) THEN '2000' ELSE '1000' END),
            v_total);
    RETURN;
  END IF;
  -- Cash for what was paid at the counter (the same figure the cash book
  -- posts), Payables for the rest. Later payments post Dr 2000 / Cr 1000 on
  -- their own journal (gl_post_supplier_payment_row).
  v_paid := public.purchase_paid_at_counter(p.tenant_id, p.id, p.total_amount, p.paid_amount, p.payment_type);
  IF v_paid > 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (p.tenant_id, v_journal_id, public.gl_account_id(p.tenant_id, '1000'), v_paid);
  END IF;
  IF v_total - v_paid > 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (p.tenant_id, v_journal_id, public.gl_account_id(p.tenant_id, '2000'), v_total - v_paid);
  END IF;
END
$function$;

CREATE OR REPLACE FUNCTION public.gl_post_purchases()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- purchase_posts_what_was_paid (20270108)
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;
  IF TG_OP = 'DELETE' THEN
    PERFORM public.gl_drop_source_journal(OLD.tenant_id, 'PURCHASE', OLD.id::text);
    RETURN OLD;
  END IF;
  IF TG_OP = 'UPDATE'
     AND NEW.total_amount IS NOT DISTINCT FROM OLD.total_amount
     AND NEW.date         IS NOT DISTINCT FROM OLD.date
     AND NEW.payment_type IS NOT DISTINCT FROM OLD.payment_type
     AND (NEW.deleted_at IS NULL) = (OLD.deleted_at IS NULL)
     -- paid_amount counts, but only when the Cash credit would change (see
     -- post_purchase_to_ledger): a payment against the line changes nothing.
     AND (NEW.paid_amount IS NOT DISTINCT FROM OLD.paid_amount
          OR NEW.deleted_at IS NOT NULL
          OR abs(COALESCE((SELECT SUM(l.credit)
                             FROM public.gl_lines l
                             JOIN public.gl_journals j ON j.id = l.journal_id
                            WHERE j.tenant_id = NEW.tenant_id AND j.reference_type = 'PURCHASE'
                              AND j.reference_id = NEW.id::text
                              AND l.account_id = public.gl_account_id(NEW.tenant_id, '1000')), 0)
                 - public.purchase_paid_at_counter(NEW.tenant_id, NEW.id, NEW.total_amount, NEW.paid_amount, NEW.payment_type)) <= 0.005)
  THEN
    RETURN NEW;
  END IF;
  PERFORM public.gl_post_purchase_row(NEW);
  RETURN NEW;
END
$function$;

CREATE OR REPLACE FUNCTION public.reconcile_purchase_money(p_purchase_id text, p_tenant_id uuid, p_old_total numeric, p_old_payment_type text, p_old_supplier_id text, p_account_id text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- purchase_posts_what_was_paid (20270108)
DECLARE
  v_new_total    numeric;
  v_new_type     text;
  v_new_supplier text;
  v_was_credit   boolean;
  v_is_credit    boolean;
  v_paid_rows    numeric;
  v_delta        numeric;
  v_dir          text;
  v_amt          numeric;
  v_note         text;
BEGIN
  IF NOT (is_global_admin() OR p_tenant_id = current_tenant_id()) THEN
    RAISE EXCEPTION 'Not authorised for tenant %', p_tenant_id;
  END IF;

  SELECT total_amount, payment_type, supplier_id
    INTO v_new_total, v_new_type, v_new_supplier
  FROM public.purchases
  WHERE id = p_purchase_id AND tenant_id = p_tenant_id AND deleted_at IS NULL;

  IF v_new_total IS NULL THEN
    RAISE EXCEPTION 'Purchase % not found for tenant %', p_purchase_id, p_tenant_id;
  END IF;

  v_was_credit := UPPER(COALESCE(p_old_payment_type,'')) IN ('CREDIT','UDHAAR','POST-CAPITAL');
  v_is_credit  := UPPER(COALESCE(v_new_type,''))         IN ('CREDIT','UDHAAR','POST-CAPITAL');

  IF v_new_total = p_old_total
     AND v_was_credit = v_is_credit
     AND v_new_supplier IS NOT DISTINCT FROM p_old_supplier_id THEN
    RETURN;
  END IF;

  SELECT COALESCE(SUM(amount), 0) INTO v_paid_rows
  FROM public.supplier_payments
  WHERE purchase_id = p_purchase_id AND tenant_id = p_tenant_id AND deleted_at IS NULL;

  IF v_was_credit AND NOT v_is_credit AND v_paid_rows > 0.005 THEN
    RAISE EXCEPTION
      'This bill has % of payments recorded against it, so it cannot be changed to %. Delete those payments first if no money was actually handed over.',
      ROUND(v_paid_rows, 2), UPPER(COALESCE(v_new_type,'CASH'));
  END IF;

  v_note := 'Purchase ' || p_purchase_id || ' edited';

  IF NOT v_was_credit AND v_is_credit THEN
    UPDATE public.purchases SET paid_amount = 0, updated_at = now()
     WHERE id = p_purchase_id AND tenant_id = p_tenant_id;
  ELSIF v_was_credit AND NOT v_is_credit THEN
    UPDATE public.purchases SET paid_amount = v_new_total, updated_at = now()
     WHERE id = p_purchase_id AND tenant_id = p_tenant_id;
  ELSIF NOT v_was_credit AND NOT v_is_credit AND v_new_total <> p_old_total THEN
    -- A cash/UPI/bank line paid in full stays paid in full at its new total:
    -- the cash book posts what is paid (20270108), so paid must follow. A
    -- part-paid line keeps what was paid; the difference is owed.
    UPDATE public.purchases SET paid_amount = v_new_total, updated_at = now()
     WHERE id = p_purchase_id AND tenant_id = p_tenant_id
       AND COALESCE(paid_amount, p_old_total) >= p_old_total - 0.005;
  END IF;

  IF v_was_credit AND v_is_credit
     AND v_new_supplier IS NOT DISTINCT FROM p_old_supplier_id THEN
    UPDATE public.suppliers SET balance = COALESCE(balance,0) + (v_new_total - p_old_total)
     WHERE id = v_new_supplier AND tenant_id = p_tenant_id;
  ELSE
    IF v_was_credit AND p_old_supplier_id IS NOT NULL THEN
      UPDATE public.suppliers
         SET balance = COALESCE(balance,0) - GREATEST(0, p_old_total - v_paid_rows)
       WHERE id = p_old_supplier_id AND tenant_id = p_tenant_id;
    END IF;
    IF v_is_credit AND v_new_supplier IS NOT NULL THEN
      UPDATE public.suppliers
         SET balance = COALESCE(balance,0) + GREATEST(0, v_new_total - v_paid_rows)
       WHERE id = v_new_supplier AND tenant_id = p_tenant_id;
    END IF;
  END IF;

  IF p_account_id IS NOT NULL THEN
    IF NOT v_was_credit AND NOT v_is_credit THEN
      v_delta := v_new_total - p_old_total;
      v_dir   := CASE WHEN v_delta > 0 THEN 'OUT' ELSE 'IN' END;
      v_amt   := ABS(v_delta);
      v_note  := v_note || ': amount ' || p_old_total || ' -> ' || v_new_total;
    ELSIF NOT v_was_credit AND v_is_credit THEN
      v_dir  := 'IN';   v_amt := p_old_total;
      v_note := v_note || ': switched to credit, reversing cash paid';
    ELSIF v_was_credit AND NOT v_is_credit THEN
      v_dir  := 'OUT';  v_amt := v_new_total;
      v_note := v_note || ': switched from credit, recording cash paid';
    ELSE
      v_amt := 0;
    END IF;

    IF v_amt > 0 THEN
      INSERT INTO public.account_transactions
        (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note)
      VALUES
        (gen_random_uuid()::text, p_tenant_id, p_account_id, CURRENT_DATE,
         v_dir, v_amt, v_new_type, 'PURCHASE_EDIT', p_purchase_id, v_note);
    END IF;
  END IF;
END;
$function$;
