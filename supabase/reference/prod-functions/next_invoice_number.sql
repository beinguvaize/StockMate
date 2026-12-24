CREATE OR REPLACE FUNCTION public.next_invoice_number(p_tenant_id uuid, p_series text DEFAULT 'DEFAULT'::text, p_fy text DEFAULT NULL::text)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_fy   text;
  v_next bigint;
BEGIN
  v_fy := COALESCE(p_fy, public.current_indian_fy());
  INSERT INTO public.invoice_counters (tenant_id, series, fy, last_number)
  VALUES (p_tenant_id, p_series, v_fy, 0)
  ON CONFLICT (tenant_id, series, fy) DO NOTHING;
  UPDATE public.invoice_counters
     SET last_number = last_number + 1,
         updated_at  = now()
   WHERE tenant_id = p_tenant_id AND series = p_series AND fy = v_fy
  RETURNING last_number INTO v_next;
  RETURN v_next;
END;
$function$
