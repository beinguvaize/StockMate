CREATE OR REPLACE FUNCTION public.post_purchase_to_ledger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_type   text    := UPPER(COALESCE(NEW.payment_type, 'CASH'));
  v_credit boolean := v_type IN ('CREDIT', 'UDHAAR', 'POST-CAPITAL');
  v_owed   numeric := COALESCE(NEW.amount_owed, NEW.total_amount, 0);
  v_amount numeric;
  v_want   text;
  v_acc    record;
  v_name   text;
  v_acc_id text;
  v_strict boolean;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  -- Deleting a bill withdraws the money it recorded when it was entered or
  -- switched to paid-now: its own -PAY / -REST payment rows (their triggers
  -- remove their OUT and journal). Later payments are the user's own records
  -- and stay. The supplier balance is left as a delete has always left it.
  IF TG_OP = 'UPDATE' AND NEW.deleted_at IS NOT NULL AND OLD.deleted_at IS NULL THEN
    UPDATE public.supplier_payments
       SET deleted_at = now(), updated_at = now()
     WHERE tenant_id = NEW.tenant_id AND purchase_id = NEW.id AND deleted_at IS NULL
       AND (id = NEW.id || '-PAY' OR id LIKE NEW.id || '-REST%');
  END IF;

  -- What this line pays from cash itself: everything owed, less what supplier
  -- payments against it carry (purchase_cash_at_bill).
  v_amount := public.purchase_cash_at_bill(NEW.tenant_id, NEW.id, v_owed);

  -- Legacy bill-grain posting anywhere in this bill: do not touch the bill.
  -- A row equal to its line's at-bill cash is line-grain, not legacy.
  IF NEW.bill_id IS NOT NULL AND EXISTS (
    SELECT 1
      FROM account_transactions at
      JOIN purchases sib ON sib.id = at.ref_id
     WHERE at.ref_type = 'PURCHASE'
       AND at.tenant_id = NEW.tenant_id
       AND sib.bill_id  = NEW.bill_id
       AND abs(at.amount - CASE WHEN TG_OP = 'UPDATE' AND sib.id = NEW.id
                                THEN COALESCE(OLD.amount_owed, OLD.total_amount, 0)
                                ELSE COALESCE(sib.amount_owed, sib.total_amount, 0) END) > 0.01
       AND abs(at.amount - public.purchase_cash_at_bill(sib.tenant_id, sib.id,
                CASE WHEN TG_OP = 'UPDATE' AND sib.id = NEW.id
                     THEN COALESCE(OLD.amount_owed, OLD.total_amount, 0)
                     ELSE COALESCE(sib.amount_owed, sib.total_amount, 0) END)) > 0.01
  ) THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    -- Nothing money-relevant moved: leave the ledger untouched.
    IF NEW.deleted_at IS NULL
       AND COALESCE(OLD.amount_owed, OLD.total_amount, 0) = v_owed
       AND UPPER(COALESCE(OLD.payment_type, 'CASH')) = v_type
       AND OLD.date IS NOT DISTINCT FROM NEW.date
       AND OLD.paid_account_id IS NOT DISTINCT FROM NEW.paid_account_id THEN
      RETURN NEW;
    END IF;
    -- Otherwise restate from scratch. Deleting first is what makes a
    -- CASH -> CREDIT switch withdraw the money movement rather than leave a
    -- stale OUT behind.
    DELETE FROM account_transactions
     WHERE ref_type = 'PURCHASE' AND ref_id = NEW.id AND tenant_id = NEW.tenant_id;
  END IF;

  IF v_credit OR v_amount <= 0 OR NEW.deleted_at IS NOT NULL THEN
    RETURN NEW;
  END IF;

  -- Idempotence: never post the same line twice.
  IF EXISTS (SELECT 1 FROM account_transactions
              WHERE ref_type = 'PURCHASE' AND ref_id = NEW.id AND tenant_id = NEW.tenant_id) THEN
    RETURN NEW;
  END IF;

  -- The account: the one the bill names (paid_account_id, 20261209), else
  -- the shop's default for the way it is paid -- the same rule as before,
  -- now in purchase_paid_account. A newly named account is checked strictly
  -- (refused in plain words); one named earlier that no longer fits (the bill
  -- was switched from cash to bank, or the account was deleted since) gives
  -- way to the default rather than block the edit.
  v_strict := TG_OP = 'INSERT';
  IF TG_OP = 'UPDATE' THEN
    v_strict := NEW.paid_account_id IS DISTINCT FROM OLD.paid_account_id;
  END IF;
  v_acc_id := public.purchase_paid_account(NEW.tenant_id, v_type, NEW.paid_account_id, v_strict);
  IF v_acc_id IS NULL THEN RETURN NEW; END IF;

  SELECT name INTO v_name FROM suppliers WHERE id = NEW.supplier_id;

  INSERT INTO account_transactions
    (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note)
  VALUES (
    'ATX-' || substr(md5(NEW.id || clock_timestamp()::text), 1, 12),
    NEW.tenant_id,
    -- A UPI account can be a face on a real bank account; the money lands
    -- there (purchase_paid_account resolves it).
    v_acc_id,
    COALESCE(NEW.date::date, CURRENT_DATE),
    'OUT', v_amount, v_type, 'PURCHASE', NEW.id,
    'Purchase · ' || COALESCE(v_name, 'supplier')
  );
  RETURN NEW;
END $function$
