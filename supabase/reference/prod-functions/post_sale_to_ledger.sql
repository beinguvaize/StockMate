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
END $function$
