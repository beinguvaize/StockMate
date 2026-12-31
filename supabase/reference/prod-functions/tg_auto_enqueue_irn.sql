CREATE OR REPLACE FUNCTION public.tg_auto_enqueue_irn()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_auto boolean; v_job_id text;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  IF NEW.irn IS NOT NULL OR NEW.irn_status='SUCCESS' THEN RETURN NEW; END IF;
  SELECT COALESCE(auto_irn_enabled, false) INTO v_auto
    FROM public.business_profile WHERE tenant_id=NEW.tenant_id LIMIT 1;
  IF NOT COALESCE(v_auto, false) THEN RETURN NEW; END IF;
  v_job_id := 'IRN-' || REPLACE(gen_random_uuid()::text,'-','');
  INSERT INTO public.e_invoice_irn (id, tenant_id, invoice_id, status, next_attempt_at, request_payload)
  VALUES (v_job_id, NEW.tenant_id, NEW.id, 'PENDING', now(),
    jsonb_build_object('invoice_id', NEW.id, 'invoice_number', NEW.invoice_number,
      'invoice_date', NEW.invoice_date, 'grand_total', NEW.grand_total,
      'taxable_amount', NEW.taxable_amount, 'items', NEW.items,
      'client_id', NEW.client_id, 'client_name', NEW.client_name))
  ON CONFLICT DO NOTHING;
  NEW.irn_status := 'PENDING';
  RETURN NEW;
END; $function$
