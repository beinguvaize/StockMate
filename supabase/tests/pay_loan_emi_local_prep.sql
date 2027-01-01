-- For pay_loan_emi_local.sh only: what the local copy (scripts/rules-db/replay.sh)
-- lacks around an expense. The three bodies are production's as recorded in
-- 20270271 (md5 b93b80d3..., 9b263a96..., e17dcad3...); the script checks that.
SET client_min_messages = warning;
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
END $function$;
CREATE OR REPLACE FUNCTION public.gl_post_expenses()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_src record; v_tenant_id uuid; v_ref_id text;
  v_amount numeric; v_cat text; v_desc text;
  v_journal_id uuid; v_debit_code text; v_date date;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  v_src := COALESCE(NEW, OLD);
  v_tenant_id := v_src.tenant_id;
  v_ref_id := v_src.id::text;
  PERFORM public.gl_drop_source_journal(v_tenant_id, 'EXPENSE', v_ref_id);
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;

  v_amount := COALESCE(NEW.amount, 0);
  IF v_amount = 0 OR NEW.deleted_at IS NOT NULL THEN RETURN NEW; END IF;

  v_cat := COALESCE(NEW.category, '');
  v_desc := COALESCE(NEW.note, 'Expense');

  BEGIN
    v_date := COALESCE(NEW.date::date, CURRENT_DATE);
  EXCEPTION WHEN OTHERS THEN
    v_date := CURRENT_DATE;
  END;

  v_debit_code := CASE WHEN upper(v_cat) LIKE '%PAYROLL%' THEN '5100' ELSE '5200' END;

  INSERT INTO public.gl_journals (tenant_id, date, reference_type, reference_id, description)
  VALUES (v_tenant_id, v_date, 'EXPENSE', v_ref_id, v_desc) RETURNING id INTO v_journal_id;

  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
  VALUES (v_tenant_id, v_journal_id, public.gl_account_id(v_tenant_id, v_debit_code), v_amount);
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
  VALUES (v_tenant_id, v_journal_id, public.gl_account_id(v_tenant_id,
    -- staff advance: recovered / written-off advances credit 1300, not cash.
    CASE upper(COALESCE(NEW.payment_method, ''))
      WHEN 'ADVANCE' THEN '1300'
      -- stock write-off: an ADJUSTMENT expense credits 1200 Inventory, not cash.
      WHEN 'ADJUSTMENT' THEN '1200'
      ELSE '1000' END), v_amount);
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.seed_tenant_chart_of_accounts()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
    INSERT INTO gl_accounts (tenant_id, code, name, type, category, normal_balance) VALUES
        (NEW.id, '1000', 'Cash & Bank', 'ASSET', 'Current Assets', 'DEBIT'),
        (NEW.id, '1100', 'Accounts Receivable', 'ASSET', 'Current Assets', 'DEBIT'),
        (NEW.id, '1200', 'Inventory', 'ASSET', 'Current Assets', 'DEBIT'),
        (NEW.id, '1250', 'Input GST Receivable', 'ASSET', 'Current Assets', 'DEBIT'),
        (NEW.id, '1300', 'Staff Advances', 'ASSET', 'Current Assets', 'DEBIT'),
        (NEW.id, '1500', 'Fixed Assets (Vehicles)', 'ASSET', 'Non-Current Assets', 'DEBIT'),
        (NEW.id, '2000', 'Accounts Payable', 'LIABILITY', 'Current Liabilities', 'CREDIT'),
        (NEW.id, '2100', 'Accrued Payroll', 'LIABILITY', 'Current Liabilities', 'CREDIT'),
        (NEW.id, '2200', 'Tax Payable (GST)', 'LIABILITY', 'Current Liabilities', 'CREDIT'),
        (NEW.id, '3000', 'Owner Equity', 'EQUITY', 'Equity', 'CREDIT'),
        (NEW.id, '3100', 'Retained Earnings', 'EQUITY', 'Equity', 'CREDIT'),
        (NEW.id, '4000', 'Sales Revenue', 'REVENUE', 'Operating Revenue', 'CREDIT'),
        (NEW.id, '5000', 'Cost of Goods Sold', 'EXPENSE', 'Operating Expenses', 'DEBIT'),
        (NEW.id, '5100', 'Payroll Expense', 'EXPENSE', 'Operating Expenses', 'DEBIT'),
        (NEW.id, '5200', 'Operating Expenses', 'EXPENSE', 'Operating Expenses', 'DEBIT'),
        (NEW.id, '5300', 'Fleet & Logistics', 'EXPENSE', 'Operating Expenses', 'DEBIT');
    RETURN NEW;
END;
$function$;
DROP TRIGGER IF EXISTS trg_expenses_post_ledger ON expenses;
CREATE TRIGGER trg_expenses_post_ledger AFTER INSERT OR UPDATE ON expenses FOR EACH ROW EXECUTE FUNCTION post_expense_to_ledger();
DROP TRIGGER IF EXISTS trg_gl_expenses ON expenses;
CREATE TRIGGER trg_gl_expenses AFTER INSERT OR UPDATE OR DELETE ON expenses FOR EACH ROW EXECUTE FUNCTION gl_post_expenses();
DROP TRIGGER IF EXISTS trg_seed_chart_of_accounts ON tenants;
CREATE TRIGGER trg_seed_chart_of_accounts AFTER INSERT ON tenants FOR EACH ROW EXECUTE FUNCTION seed_tenant_chart_of_accounts();
ALTER TABLE tenants ADD COLUMN IF NOT EXISTS slug text;
DROP TRIGGER IF EXISTS trg_soft_delete ON expenses;
CREATE TRIGGER trg_soft_delete BEFORE DELETE ON expenses FOR EACH ROW EXECUTE FUNCTION soft_delete_row();
