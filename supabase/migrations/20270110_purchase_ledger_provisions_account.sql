-- A shop with no accounts: a purchase's money out creates the default account
-- ============================================================================
--
-- Apply AFTER 20270108 (which rewrites post_purchase_to_ledger) and 20270109
-- (which creates ledger_account_provision). Same fault and fix as 20270109
-- for the purchase posting: with no live account of the wanted type and no
-- live non-LOAN account it returned without posting, so the money paid for a
-- purchase never left the cash book. It now creates the default account the
-- same way as every other posting.
--
-- Aborts unless the live body is exactly what 20270108 produces (md5
-- 0cb36cdf7e5bc39f1f9cd479c56809dd, computed on the local copy) and the
-- helper exists.

DO $chk$
BEGIN
  IF md5(pg_get_functiondef('public.post_purchase_to_ledger()'::regprocedure)) IS DISTINCT FROM '0cb36cdf7e5bc39f1f9cd479c56809dd' THEN
    RAISE EXCEPTION 'post_purchase_to_ledger is not the 20270108 definition: apply 20270108 first, or re-derive';
  END IF;
  IF to_regprocedure('public.ledger_account_provision(uuid,text,text)') IS NULL THEN
    RAISE EXCEPTION 'ledger_account_provision is missing: apply 20270109 first';
  END IF;
END
$chk$;

CREATE OR REPLACE FUNCTION public.post_purchase_to_ledger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- purchase_posts_what_was_paid (20270108)
-- purchase_ledger_provisions_account (20270110)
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
  IF v_acc IS NULL THEN
    -- No account at all: create the default one, as a sale does. This used
    -- to return here and the money never left the cash book.
    SELECT * INTO v_acc FROM public.ledger_account_provision(NEW.tenant_id, v_want, 'post_purchase_to_ledger');
  END IF;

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
