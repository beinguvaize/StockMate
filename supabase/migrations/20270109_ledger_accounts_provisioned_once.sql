-- A shop with no accounts: every posting of money in creates the default account
-- ============================================================================
--
-- The fault (captured production text):
--   * post_sale_to_ledger (md5 ac0680581abb8c946171ea48e5daff62), a new paid sale:
--     no account -> creates 'ACC-' || UPPER(substr(md5(tenant || type), 1, 10))
--     ("Cash" / "UPI" / "Bank", the shop's default if it has no live account
--     at all, opening balance 0) and posts to it (fixture money-05);
--   * the same trigger, a later collection on a sale (settle_sale_payment,
--     settle_client_payment on a cash/UPI/bank bill): no account -> RAISES,
--     so the payment is refused;
--   * post_client_payment_to_ledger (md5 8faa15b7aa2ba6b377baeca3c2921e2e):
--     no account -> RETURNS, the receipt is saved and the cash book never
--     sees the money.
--
-- The fix: all three create the default account exactly as the sale does,
-- through one function holding that block, moved unchanged out of
-- post_sale_to_ledger (its new-sale path behaves byte for byte as before;
-- money-05 still passes). The account lookups before it are unchanged: an
-- existing account of the wanted type, else any non-LOAN account, is still
-- used first. Only the dead ends change.
--
-- Money going out: post_supplier_payment_to_ledger (md5
-- f075d0c28443342c474ea5b9b8a382c9) returned silently too; it now
-- provisions the same way. post_purchase_to_ledger has the same dead end; it is
-- fixed in 20270110, because 20270108 rewrites that function first.
--
-- The provisioning also stops handing back a deleted account (see the
-- function's header): that changes the sale path only for a shop whose
-- auto-created account was deleted and which has no other live account.
-- Aborts unless every live body is the captured one.

DO $chk$
DECLARE
  v1 text; v2 text;
BEGIN
  SELECT md5(pg_get_functiondef('public.post_sale_to_ledger()'::regprocedure)) INTO v1;
  SELECT md5(pg_get_functiondef('public.post_client_payment_to_ledger()'::regprocedure)) INTO v2;
  IF v1 IS DISTINCT FROM 'ac0680581abb8c946171ea48e5daff62' OR v2 IS DISTINCT FROM '8faa15b7aa2ba6b377baeca3c2921e2e'
     OR md5(pg_get_functiondef('public.post_supplier_payment_to_ledger()'::regprocedure)) IS DISTINCT FROM 'f075d0c28443342c474ea5b9b8a382c9' THEN
    RAISE EXCEPTION 'post_sale_to_ledger (md5 %), post_client_payment_to_ledger (md5 %) or post_supplier_payment_to_ledger is not the captured definition', v1, v2;
  END IF;
  IF to_regprocedure('public.ledger_account_provision(uuid,text,text)') IS NOT NULL THEN
    RAISE EXCEPTION 'ledger_account_provision already exists: check what defined it';
  END IF;
END
$chk$;

CREATE FUNCTION public.ledger_account_provision(p_tenant_id uuid, p_want text, p_caller text)
 RETURNS public.accounts
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
-- For a shop where no live account of the wanted type and no non-LOAN account
-- exists: create the default account of that type and return it. Taken from
-- post_sale_to_ledger (captured md5 ac0680581abb8c946171ea48e5daff62) so the
-- sale, collection, receipt and payment postings provision the same way, with
-- one change: it never hands back a DELETED account.
--
-- The sale trigger looked the generated id up without a deleted_at filter, so
-- a shop that had deleted its auto-created account (and has no other live
-- one) had every new sale posted to the deleted account: the money is in
-- account_transactions but in no live balance. Undeleting it would undo the
-- owner's delete and bring its old entries back into the balances, so a new
-- live account is made instead under the next free id (base, base-2, ...),
-- still derived from the shop and type, so two tills provisioning at once get
-- the same row. Every other shop is unaffected: a live account is still found
-- by the lookups before this is called, and the base id is used as before.
DECLARE
  v_acc    public.accounts;
  v_first  boolean;
  v_base   text;
  v_new_id text;
  n        int := 1;
BEGIN
  SELECT NOT EXISTS (SELECT 1 FROM accounts
                      WHERE tenant_id = p_tenant_id AND deleted_at IS NULL)
    INTO v_first;
  v_base := 'ACC-' || UPPER(substr(md5(p_tenant_id::text || p_want), 1, 10));
  LOOP
    v_new_id := CASE WHEN n = 1 THEN v_base ELSE v_base || '-' || n END;
    INSERT INTO accounts (id, tenant_id, name, type, opening_balance, is_default, created_at)
    VALUES (v_new_id, p_tenant_id,
            CASE p_want WHEN 'CASH' THEN 'Cash' WHEN 'UPI' THEN 'UPI' ELSE 'Bank' END,
            p_want, 0, COALESCE(v_first, false), NOW())
    ON CONFLICT (id) DO NOTHING;
    SELECT * INTO v_acc FROM accounts
     WHERE id = v_new_id AND tenant_id = p_tenant_id AND deleted_at IS NULL;
    EXIT WHEN v_acc.id IS NOT NULL;
    n := n + 1;
    IF n > 20 THEN
      RAISE EXCEPTION '%: no account for tenant % and could not create one (%)',
        p_caller, p_tenant_id, p_want;
    END IF;
  END LOOP;
  RETURN v_acc;
END
$function$;
REVOKE ALL ON FUNCTION public.ledger_account_provision(uuid,text,text) FROM PUBLIC;
DO $r$
DECLARE r text;
BEGIN
  FOREACH r IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
      EXECUTE format('REVOKE ALL ON FUNCTION public.ledger_account_provision(uuid,text,text) FROM %I', r);
    END IF;
  END LOOP;
END
$r$;

CREATE OR REPLACE FUNCTION public.post_sale_to_ledger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- ledger_accounts_provisioned_once (20270109)
DECLARE
  v_method   text    := UPPER(COALESCE(NEW."paymentMethod", 'CASH'));
  v_want     text;
  v_acc      record;
  v_amount   numeric := COALESCE(NEW."paidAmount", 0);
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

    v_delta  := v_amount - COALESCE(OLD."paidAmount", 0);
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
$function$;

CREATE OR REPLACE FUNCTION public.post_supplier_payment_to_ledger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- ledger_accounts_provisioned_once (20270109)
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
       WHERE ref_type='SUPPLIER_PAYMENT' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id;
      RETURN NEW;
    END IF;
    IF COALESCE(OLD.amount,0) = v_amount
       AND UPPER(COALESCE(OLD.payment_method,'CASH')) = v_method
       AND OLD.date IS NOT DISTINCT FROM NEW.date THEN
      RETURN NEW;
    END IF;
    DELETE FROM account_transactions
     WHERE ref_type='SUPPLIER_PAYMENT' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id;
  END IF;

  IF v_amount <= 0 OR NEW.deleted_at IS NOT NULL THEN RETURN NEW; END IF;

  IF EXISTS (SELECT 1 FROM account_transactions
             WHERE ref_type='SUPPLIER_PAYMENT' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id) THEN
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
    -- to return here and the payment never left the cash book.
    SELECT * INTO v_acc FROM public.ledger_account_provision(NEW.tenant_id, v_want, 'post_supplier_payment_to_ledger');
  END IF;

  INSERT INTO account_transactions
    (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note)
  VALUES (
    'ATX-' || substr(md5(NEW.id || now()::text), 1, 12),
    NEW.tenant_id,
    COALESCE(v_acc.linked_bank_account_id, v_acc.id),
    COALESCE(NEW.date, CURRENT_DATE),
    'OUT', v_amount, v_method, 'SUPPLIER_PAYMENT', NEW.id,
    COALESCE(NEW.note, 'Paid ' || COALESCE(NEW.supplier_name, 'supplier'))
  );
  RETURN NEW;
END $function$;
