CREATE OR REPLACE FUNCTION public.post_expense_to_ledger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_method text := UPPER(COALESCE(NEW.payment_method, 'CASH'));
  v_want   text;
  v_acc    record;
  v_amount numeric := COALESCE(NEW.amount, 0);
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF NEW.deleted_at IS NOT NULL THEN
      DELETE FROM account_transactions
       WHERE ref_type='EXPENSE' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id;
      RETURN NEW;
    END IF;
    IF COALESCE(OLD.amount,0) = v_amount
       AND UPPER(COALESCE(OLD.payment_method,'CASH')) = v_method
       AND OLD.date IS NOT DISTINCT FROM NEW.date THEN
      RETURN NEW;
    END IF;
    DELETE FROM account_transactions
     WHERE ref_type='EXPENSE' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id;
  END IF;

  -- staff advance: a recovered or written-off advance moves no cash.
  -- The money left the till when the advance was given.
  IF v_method = 'ADVANCE' THEN RETURN NEW; END IF;
  -- stock write-off: an ADJUSTMENT expense is stock lost, not money paid.
  IF v_method = 'ADJUSTMENT' THEN RETURN NEW; END IF;

  IF v_amount <= 0 THEN RETURN NEW; END IF;

  IF EXISTS (SELECT 1 FROM account_transactions
             WHERE ref_type='EXPENSE' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id) THEN
    RETURN NEW;
  END IF;

  v_want := CASE v_method WHEN 'CASH' THEN 'CASH'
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

  INSERT INTO account_transactions
    (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note)
  VALUES (
    'ATX-' || substr(md5(NEW.id || now()::text), 1, 12),
    NEW.tenant_id,
    COALESCE(v_acc.linked_bank_account_id, v_acc.id),
    COALESCE(NULLIF(NEW.date, '')::date, CURRENT_DATE),
    'OUT', v_amount, v_method, 'EXPENSE', NEW.id,
    COALESCE(NEW.note, NEW.category, 'Expense')
  );
  RETURN NEW;
END $function$
