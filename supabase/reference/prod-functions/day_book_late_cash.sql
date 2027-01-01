CREATE OR REPLACE FUNCTION public.day_book_late_cash(p_tenant_id uuid, p_date date, p_location_id uuid DEFAULT '00000000-0000-0000-0000-000000000000'::uuid, p_opened boolean DEFAULT NULL::boolean)
 RETURNS numeric
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_loc uuid := COALESCE(p_location_id, '00000000-0000-0000-0000-000000000000');
  v_day public.day_book;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO v_day FROM public.day_book
   WHERE tenant_id = p_tenant_id AND location_id = v_loc AND date = to_char(p_date, 'YYYY-MM-DD') AND deleted_at IS NULL;
  IF v_day.is_closed THEN
    RETURN v_day.late_cash;
  END IF;
  IF COALESCE(p_opened, v_day.id IS NOT NULL) THEN
    RETURN CASE WHEN v_day.cash_book_opening = v_day.opening_balance THEN
      round(public.day_book_cash_total(p_tenant_id, NULL, p_date - 1, v_loc, v_day.cash_book_account_id) - v_day.cash_book_before, 2) END;
  END IF;
  -- nobody opened it: it starts from the last closed day
  SELECT * INTO v_day FROM public.day_book
   WHERE tenant_id = p_tenant_id AND location_id = v_loc AND date < to_char(p_date, 'YYYY-MM-DD') AND is_closed AND deleted_at IS NULL
   ORDER BY date DESC LIMIT 1;
  RETURN CASE WHEN v_day.cash_book_total IS NOT NULL THEN
    round(public.day_book_cash_total(p_tenant_id, NULL, v_day.date::date, v_loc, v_day.cash_book_account_id) - v_day.cash_book_total, 2) END;
END;
$function$
