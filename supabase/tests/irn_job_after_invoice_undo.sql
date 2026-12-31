-- Undo of 20270289_irn_job_after_invoice.sql: the body and the one trigger as they were, exactly.
-- No row is changed. Run twice, the second run changes nothing.
SET LOCAL lock_timeout = '10s';

DO $guard$
DECLARE
  v_md5    text;
  v_before constant text := 'CREATE TRIGGER trg_invoices_auto_irn BEFORE INSERT ON public.invoices FOR EACH ROW EXECUTE FUNCTION tg_auto_enqueue_irn()';
  v_after  constant text := 'CREATE TRIGGER trg_invoices_irn_job AFTER INSERT ON public.invoices FOR EACH ROW EXECUTE FUNCTION tg_auto_enqueue_irn()';
BEGIN
  SELECT md5(prosrc) INTO v_md5 FROM pg_proc WHERE oid = to_regprocedure('public.tg_auto_enqueue_irn()');
  IF v_md5 IS NULL OR v_md5 NOT IN ('2a5a21bffa09be0c043f426e14846121', 'c1246b35db3311e08645fee4d75645ed') THEN
    RAISE EXCEPTION 'tg_auto_enqueue_irn is not the body this was written for (%); nothing changed', v_md5;
  END IF;
  IF (SELECT array_agg(pg_get_triggerdef(oid) ORDER BY tgname) FROM pg_trigger WHERE tgfoid = 'public.tg_auto_enqueue_irn()'::regprocedure AND NOT tgisinternal)
     IS DISTINCT FROM (CASE v_md5 WHEN '2a5a21bffa09be0c043f426e14846121' THEN ARRAY[v_before] ELSE ARRAY[v_before, v_after] END) THEN
    RAISE EXCEPTION 'the triggers that call tg_auto_enqueue_irn are not the ones this was written for; nothing changed';
  END IF;
END
$guard$;

DROP TRIGGER IF EXISTS trg_invoices_irn_job ON public.invoices;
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
END; $function$;

NOTIFY pgrst, 'reload schema';
