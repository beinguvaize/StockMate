CREATE OR REPLACE FUNCTION public.post_client_payment_to_ledger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- ledger_accounts_provisioned_once (20270109)
DECLARE
  v_method  text := UPPER(COALESCE(NEW.payment_method, 'CASH'));
  v_want    text;
  v_acc     record;
  v_amount  numeric := COALESCE(NEW.amount, 0);
  v_client  text;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    -- Soft delete → remove the ledger entry.
    IF NEW.deleted_at IS NOT NULL THEN
      DELETE FROM account_transactions
       WHERE ref_type='PAYMENT' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id;
      RETURN NEW;
    END IF;
    -- Nothing money-relevant changed → leave the entry alone.
    IF COALESCE(OLD.amount,0) = v_amount
       AND UPPER(COALESCE(OLD.payment_method,'CASH')) = v_method
       AND COALESCE(OLD.date,'') = COALESCE(NEW.date,'') THEN
      RETURN NEW;
    END IF;
    -- Amount/method/date changed → drop the stale entry and repost below.
    DELETE FROM account_transactions
     WHERE ref_type='PAYMENT' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id;
  END IF;

  IF v_amount <= 0 THEN RETURN NEW; END IF;

  -- Idempotency for INSERT replays (offline outbox retries).
  IF EXISTS (SELECT 1 FROM account_transactions
             WHERE ref_type='PAYMENT' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id) THEN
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
  IF v_acc IS NULL THEN
    -- No account at all: create the default one, as a sale does. This used
    -- to return here and the receipt never reached the cash book.
    SELECT * INTO v_acc FROM public.ledger_account_provision(NEW.tenant_id, v_want, 'post_client_payment_to_ledger');
  END IF;

  SELECT name INTO v_client FROM clients WHERE id = NEW.client_id;

  INSERT INTO account_transactions
    (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note)
  VALUES (
    'ATX-' || substr(md5(NEW.id || now()::text), 1, 12),
    NEW.tenant_id,
    COALESCE(v_acc.linked_bank_account_id, v_acc.id),
    COALESCE(NEW.date::date, CURRENT_DATE),
    'IN', v_amount, v_method, 'PAYMENT', NEW.id,
    'Receipt · ' || COALESCE(v_client, 'Client') || CASE WHEN TG_OP='UPDATE' THEN ' (edited)' ELSE '' END
  );
  RETURN NEW;
END;
$function$
