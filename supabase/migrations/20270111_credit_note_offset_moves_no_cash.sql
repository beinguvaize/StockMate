-- A credit-note offset moves no money: no cash book entry, no Cash in the GL
-- ============================================================================
--
-- Fault 20 (captured production text). offset_supplier_credit_note settles
-- a supplier's open credit bills with a purchase return's value: one
-- supplier_payments row per bill, payment_method 'CREDIT_NOTE', linked to the
-- bill. No money changes hands, but:
--   * post_supplier_payment_to_ledger has no case for it and posts the row
--     as cash OUT (it wants a BANK account, else any live non-LOAN one);
--   * gl_post_supplier_payment_row (md5 69e4b015216f86553172c73d0dd7b583)
--     posts it as a payment: Dr 2000 Payables / Cr 1000 Cash.
--
-- The GL treatment, from the captured text: a purchase return
-- (process_purchase_return) posts nothing to the GL when it is made
-- (purchase_returns has no GL trigger); it lowers suppliers.balance and takes
-- the goods out of stock. The offset is therefore the only GL event for a
-- return, and the right entry for it is "we owe the supplier less because the
-- goods went back": Dr 2000 Payables, Cr 1200 Inventory, the same accounts a
-- purchase posts in the other direction (Dr 1200 / Cr 2000). Cash is not
-- touched. (A return that is never offset still reaches no GL account; that
-- is outside this fix.)
--
-- The change:
--   * post_supplier_payment_to_ledger posts nothing for a CREDIT_NOTE row;
--     when such a row is next written (edited or deleted), an entry an older
--     version wrote for it is removed;
--   * gl_post_supplier_payment_row credits 1200 instead of 1000 for a
--     CREDIT_NOTE row. Its trigger re-posts the journal on every write of the
--     row, so an old offset's journal is corrected when the row is next
--     written. Existing rows are NOT rewritten by this migration.
--
-- Apply AFTER 20270109, which rewrites post_supplier_payment_to_ledger
-- (guarded on the body 20270109 produces locally). Nothing calls these
-- functions directly; no signature changes.

DO $chk$
BEGIN
  IF md5(pg_get_functiondef('public.post_supplier_payment_to_ledger()'::regprocedure)) IS DISTINCT FROM 'b7c8d7d2a9d1fb3a5d43e59bb8bd4ee9' THEN
    RAISE EXCEPTION 'post_supplier_payment_to_ledger is not the 20270109 definition: apply 20270109 first, or re-derive';
  END IF;
  IF md5(pg_get_functiondef('public.gl_post_supplier_payment_row(public.supplier_payments)'::regprocedure)) IS DISTINCT FROM '69e4b015216f86553172c73d0dd7b583' THEN
    RAISE EXCEPTION 'gl_post_supplier_payment_row is not the captured definition: re-capture and re-test before applying';
  END IF;
END
$chk$;

CREATE OR REPLACE FUNCTION public.post_supplier_payment_to_ledger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- ledger_accounts_provisioned_once (20270109)
-- credit_note_offset_moves_no_cash (20270111)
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

  -- A credit-note offset (offset_supplier_credit_note) settles a bill with
  -- goods sent back, not money: nothing leaves the cash book. An entry an
  -- older version wrote for it is removed when the row is next written.
  IF UPPER(COALESCE(NEW.payment_method, '')) = 'CREDIT_NOTE' THEN
    IF TG_OP = 'UPDATE' THEN
      DELETE FROM account_transactions
       WHERE ref_type='SUPPLIER_PAYMENT' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id;
    END IF;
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

CREATE OR REPLACE FUNCTION public.gl_post_supplier_payment_row(p supplier_payments)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- credit_note_offset_moves_no_cash (20270111)
DECLARE
  v_journal_id uuid;
BEGIN
  PERFORM public.gl_drop_source_journal(p.tenant_id, 'SUPPLIER_PAYMENT', p.id::text);
  IF p.deleted_at IS NOT NULL OR COALESCE(p.amount, 0) = 0 THEN
    RETURN;
  END IF;
  INSERT INTO public.gl_journals (tenant_id, date, reference_type, reference_id, description)
  VALUES (p.tenant_id, COALESCE(p.date, p.created_at::date, CURRENT_DATE),
          'SUPPLIER_PAYMENT', p.id::text, 'Supplier payment')
  RETURNING id INTO v_journal_id;
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
  VALUES (p.tenant_id, v_journal_id, public.gl_account_id(p.tenant_id, '2000'), p.amount);
  -- A credit-note offset pays the bill with goods sent back: the payable goes
  -- down against Inventory, not Cash.
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
  VALUES (p.tenant_id, v_journal_id,
          public.gl_account_id(p.tenant_id,
            CASE WHEN UPPER(COALESCE(p.payment_method, '')) = 'CREDIT_NOTE' THEN '1200' ELSE '1000' END),
          p.amount);
END
$function$;
