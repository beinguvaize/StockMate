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
$function$
