CREATE OR REPLACE FUNCTION public.gl_post_purchases()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- purchase_posts_what_was_paid (20270108)
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;
  IF TG_OP = 'DELETE' THEN
    PERFORM public.gl_drop_source_journal(OLD.tenant_id, 'PURCHASE', OLD.id::text);
    RETURN OLD;
  END IF;
  IF TG_OP = 'UPDATE'
     AND NEW.total_amount IS NOT DISTINCT FROM OLD.total_amount
     AND NEW.date         IS NOT DISTINCT FROM OLD.date
     AND NEW.payment_type IS NOT DISTINCT FROM OLD.payment_type
     -- 20270165: the tax decides how much goes to Input GST Receivable, so
     -- GST added to a bill whose total stays the same re-posts it.
     AND NEW.cgst_amount  IS NOT DISTINCT FROM OLD.cgst_amount
     AND NEW.sgst_amount  IS NOT DISTINCT FROM OLD.sgst_amount
     AND NEW.igst_amount  IS NOT DISTINCT FROM OLD.igst_amount
     AND NEW.itc_eligible IS NOT DISTINCT FROM OLD.itc_eligible
     AND NEW.prices_include_gst IS NOT DISTINCT FROM OLD.prices_include_gst
     AND (NEW.deleted_at IS NULL) = (OLD.deleted_at IS NULL)
     -- paid_amount counts, but only when the Cash credit would change (see
     -- post_purchase_to_ledger): a payment against the line changes nothing.
     AND (NEW.paid_amount IS NOT DISTINCT FROM OLD.paid_amount
          OR NEW.deleted_at IS NOT NULL
          OR abs(COALESCE((SELECT SUM(l.credit)
                             FROM public.gl_lines l
                             JOIN public.gl_journals j ON j.id = l.journal_id
                            WHERE j.tenant_id = NEW.tenant_id AND j.reference_type = 'PURCHASE'
                              AND j.reference_id = NEW.id::text
                              AND l.account_id = public.gl_account_id(NEW.tenant_id, '1000')), 0)
                 - public.purchase_paid_at_counter(NEW.tenant_id, NEW.id, NEW.total_amount, NEW.paid_amount, NEW.payment_type)) <= 0.005)
  THEN
    RETURN NEW;
  END IF;
  PERFORM public.gl_post_purchase_row(NEW);
  RETURN NEW;
END
$function$
