-- ============================================================================
-- Cash return and refund, part 2 of 4: a refund reaches the cash book, the
-- books (GL) and the customer's balance
-- ============================================================================
--
-- Three triggers on client_refunds, each standing aside during a shop restore
-- (is_restoring()), as every money trigger does:
--
--   post_client_refund_to_ledger  cash book: one account_transactions row,
--       direction OUT, ref_type CLIENT_REFUND, ref_id = the refund id, on the
--       account the method names (CASH / UPI / BANK, else the shop's default,
--       else provisioned), exactly as post_client_payment_to_ledger chooses
--       for a receipt; or the account the refund names. Soft delete removes
--       the row. A replayed insert writes nothing twice.
--   gl_post_client_refunds -> gl_post_client_refund_row   books:
--       named customer: journal CLIENT_REFUND, Dr 1100 Receivables / Cr 1000
--       Cash and bank, on the refund's date (the mirror of a receipt).
--       Walk-in (client_id NULL): NO journal. The walk-in return's own journal
--       (gl_post_sales_return_row) already credits 1000 for the full value, so
--       a second line would take the cash out twice. The cash-book row is what
--       was missing.
--       Soft delete drops the journal. No sale journal is touched (GL rule:
--       payments never rewrite sale journals).
--   _trg_client_refunds_recalc_outstanding   re-sums the customer's stored
--       balance from _client_balance (old and new customer).
--
-- _client_balance (same signature, same STABLE / SECURITY DEFINER / search
-- path; patched by anchor on the 20270132 body) adds the live refunds of the
-- customer: money handed back is credit used up, so the balance moves back
-- toward zero. It counts even if the bill behind the return is later voided
-- (that void is refused while the refund lives, 20270189). So the stored
-- clients.outstanding_balance, audit_outstanding_drift and _client_balance
-- keep agreeing: every change to client_refunds re-sums the customer here.
--
-- Profit and cost of goods are not touched: a refund is neither revenue nor
-- cost. The P&L, GST readers and the stock / batch / COGS logic are unchanged.
-- ============================================================================

CREATE FUNCTION public.post_client_refund_to_ledger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- client_refund_postings (20270187); account choice as post_client_payment_to_ledger (20270109)
DECLARE
  v_method text := UPPER(COALESCE(NEW.method, 'CASH'));
  v_want   text;
  v_acc    record;
  v_client text;
  v_found  boolean := false;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF NEW.deleted_at IS NOT NULL THEN
      DELETE FROM public.account_transactions
       WHERE ref_type = 'CLIENT_REFUND' AND ref_id = NEW.id AND tenant_id = NEW.tenant_id;
      RETURN NEW;
    END IF;
    IF COALESCE(OLD.amount, 0) = COALESCE(NEW.amount, 0)
       AND OLD.method IS NOT DISTINCT FROM NEW.method
       AND OLD.account_id IS NOT DISTINCT FROM NEW.account_id
       AND OLD.date IS NOT DISTINCT FROM NEW.date
       AND OLD.deleted_at IS NULL THEN
      RETURN NEW;
    END IF;
    DELETE FROM public.account_transactions
     WHERE ref_type = 'CLIENT_REFUND' AND ref_id = NEW.id AND tenant_id = NEW.tenant_id;
  END IF;

  IF NEW.deleted_at IS NOT NULL OR COALESCE(NEW.amount, 0) <= 0 THEN RETURN NEW; END IF;

  -- A replayed insert writes nothing twice.
  IF EXISTS (SELECT 1 FROM public.account_transactions
              WHERE ref_type = 'CLIENT_REFUND' AND ref_id = NEW.id AND tenant_id = NEW.tenant_id) THEN
    RETURN NEW;
  END IF;

  IF NEW.account_id IS NOT NULL THEN
    SELECT * INTO v_acc FROM public.accounts
     WHERE id = NEW.account_id AND tenant_id = NEW.tenant_id AND deleted_at IS NULL;
    v_found := FOUND;
  END IF;
  IF NOT v_found THEN
    v_want := CASE v_method WHEN 'CASH' THEN 'CASH' WHEN 'UPI' THEN 'UPI' ELSE 'BANK' END;
    SELECT * INTO v_acc FROM public.accounts
     WHERE tenant_id = NEW.tenant_id AND deleted_at IS NULL AND type = v_want
     ORDER BY is_default DESC, created_at ASC LIMIT 1;
    v_found := FOUND;
    IF NOT v_found THEN
      SELECT * INTO v_acc FROM public.accounts
       WHERE tenant_id = NEW.tenant_id AND deleted_at IS NULL AND type <> 'LOAN'
       ORDER BY is_default DESC, created_at ASC LIMIT 1;
      v_found := FOUND;
    END IF;
    IF NOT v_found THEN
      SELECT * INTO v_acc FROM public.ledger_account_provision(NEW.tenant_id, v_want, 'post_client_refund_to_ledger');
    END IF;
  END IF;

  IF NEW.client_id IS NOT NULL THEN
    SELECT name INTO v_client FROM public.clients WHERE id = NEW.client_id;
  END IF;

  INSERT INTO public.account_transactions
    (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note)
  VALUES (
    'ATX-' || substr(md5(NEW.id || clock_timestamp()::text), 1, 12),
    NEW.tenant_id,
    COALESCE(v_acc.linked_bank_account_id, v_acc.id),
    COALESCE(NEW.date, CURRENT_DATE),
    'OUT', NEW.amount, v_method, 'CLIENT_REFUND', NEW.id,
    'Refund · ' || CASE WHEN NEW.client_id IS NULL THEN 'Walk-in' ELSE COALESCE(v_client, 'Client') END
  );
  RETURN NEW;
END;
$function$;

CREATE FUNCTION public.gl_post_client_refund_row(r public.client_refunds)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- client_refund_postings (20270187)
DECLARE
  v_journal_id uuid;
BEGIN
  PERFORM public.gl_drop_source_journal(r.tenant_id, 'CLIENT_REFUND', r.id::text);
  -- Walk-in: the return's journal already credited Cash (1000) in full.
  IF r.deleted_at IS NOT NULL OR COALESCE(r.amount, 0) = 0
     OR r.client_id IS NULL OR r.client_id = '' THEN
    RETURN;
  END IF;
  INSERT INTO public.gl_journals (tenant_id, date, reference_type, reference_id, description)
  VALUES (r.tenant_id, COALESCE(r.date, r.created_at::date, CURRENT_DATE),
          'CLIENT_REFUND', r.id::text, 'Refund paid to client')
  RETURNING id INTO v_journal_id;
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
  VALUES (r.tenant_id, v_journal_id, public.gl_account_id(r.tenant_id, '1100'), r.amount);
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
  VALUES (r.tenant_id, v_journal_id, public.gl_account_id(r.tenant_id, '1000'), r.amount);
END
$function$;

CREATE FUNCTION public.gl_post_client_refunds()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- client_refund_postings (20270187)
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;
  IF TG_OP = 'DELETE' THEN
    PERFORM public.gl_drop_source_journal(OLD.tenant_id, 'CLIENT_REFUND', OLD.id::text);
    RETURN OLD;
  END IF;
  IF TG_OP = 'UPDATE'
     AND COALESCE(OLD.amount, 0) = COALESCE(NEW.amount, 0)
     AND OLD.client_id IS NOT DISTINCT FROM NEW.client_id
     AND OLD.date IS NOT DISTINCT FROM NEW.date
     AND (OLD.deleted_at IS NULL) = (NEW.deleted_at IS NULL) THEN
    RETURN NEW;
  END IF;
  PERFORM public.gl_post_client_refund_row(NEW);
  RETURN NEW;
END
$function$;

CREATE FUNCTION public._trg_client_refunds_recalc_outstanding()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- client_refund_postings (20270187); same shape as _trg_sales_returns_recalc_outstanding
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT'
     OR (TG_OP = 'UPDATE' AND (
              OLD.client_id IS DISTINCT FROM NEW.client_id
           OR OLD.amount    IS DISTINCT FROM NEW.amount
           OR (OLD.deleted_at IS NULL) <> (NEW.deleted_at IS NULL))) THEN
    PERFORM public._recalc_outstanding_for_client(NEW.tenant_id, NULLIF(NEW.client_id, ''));
  END IF;

  IF TG_OP = 'DELETE'
     OR (TG_OP = 'UPDATE' AND OLD.client_id IS DISTINCT FROM NEW.client_id) THEN
    PERFORM public._recalc_outstanding_for_client(OLD.tenant_id, NULLIF(OLD.client_id, ''));
  END IF;

  RETURN NULL;
END;
$function$;

REVOKE ALL ON FUNCTION public.post_client_refund_to_ledger() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.gl_post_client_refunds() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._trg_client_refunds_recalc_outstanding() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.gl_post_client_refund_row(public.client_refunds) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.gl_post_client_refund_row(public.client_refunds) TO service_role;

CREATE TRIGGER trg_client_refunds_post_ledger AFTER INSERT OR UPDATE ON public.client_refunds
  FOR EACH ROW EXECUTE FUNCTION public.post_client_refund_to_ledger();
CREATE TRIGGER trg_gl_client_refunds AFTER INSERT OR DELETE OR UPDATE ON public.client_refunds
  FOR EACH ROW EXECUTE FUNCTION public.gl_post_client_refunds();
CREATE TRIGGER trg_client_refunds_outstanding AFTER INSERT OR DELETE OR UPDATE ON public.client_refunds
  FOR EACH ROW EXECUTE FUNCTION public._trg_client_refunds_recalc_outstanding();

-- ── _client_balance + live refunds ──────────────────────────────────────────
DO $patch$
DECLARE
  v_sig text := 'public._client_balance(uuid,text)';
  v_def text;
  a text[][] := ARRAY[
    [E'  v_returns numeric;\nBEGIN',
     E'  v_returns numeric;\n  v_refunds numeric;\nBEGIN'],
    [E'  RETURN ROUND(v_owed - GREATEST(0, v_pool - v_alloc - v_ralloc) - v_returns, 2);',
     E'  -- client_refund_postings (20270187): money paid back to the customer\n'
     || E'  -- (Cash / UPI / Bank) uses up their credit, so it moves the balance back\n'
     || E'  -- toward zero. Live refunds only; a deleted refund gives the credit back.\n'
     || E'  SELECT COALESCE(SUM(COALESCE(f.amount, 0)), 0)\n'
     || E'    INTO v_refunds\n'
     || E'  FROM public.client_refunds f\n'
     || E'  WHERE f.tenant_id = p_tenant_id\n'
     || E'    AND f.client_id = p_client_id\n'
     || E'    AND f.deleted_at IS NULL;\n\n'
     || E'  RETURN ROUND(v_owed - GREATEST(0, v_pool - v_alloc - v_ralloc) - v_returns + v_refunds, 2);']];
  i int;
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) <> '42366ab84e7b03c599fbd7262da1c516' THEN
    RAISE EXCEPTION '_client_balance is not the 20270132 body; re-anchor 20270187';
  END IF;
  v_def := pg_get_functiondef(v_sig::regprocedure);
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_def) - length(replace(v_def, a[i][1], ''))) / length(a[i][1]) <> 1 THEN
      RAISE EXCEPTION '_client_balance anchor % not found exactly once', i;
    END IF;
    v_def := replace(v_def, a[i][1], a[i][2]);
  END LOOP;
  EXECUTE v_def;
END $patch$;

DO $chk$
DECLARE r record;
BEGIN
  SELECT provolatile, prosecdef, proconfig INTO r FROM pg_proc WHERE oid = 'public._client_balance(uuid,text)'::regprocedure;
  IF r.provolatile <> 's' OR NOT r.prosecdef OR r.proconfig IS DISTINCT FROM ARRAY['search_path=public'] THEN
    RAISE EXCEPTION '_client_balance lost STABLE / SECURITY DEFINER / search_path';
  END IF;
  IF has_function_privilege('authenticated', 'public._client_balance(uuid,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public._client_balance(uuid,text)', 'EXECUTE') THEN
    RAISE EXCEPTION '_client_balance became callable by clients';
  END IF;
END $chk$;
