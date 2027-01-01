CREATE OR REPLACE FUNCTION public.day_book_stamp(p_tenant_id uuid, p_date date, p_location_id uuid DEFAULT '00000000-0000-0000-0000-000000000000'::uuid, p_opened boolean DEFAULT NULL::boolean)
 RETURNS text
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_loc  uuid := COALESCE(p_location_id, '00000000-0000-0000-0000-000000000000');
  v_to   text := to_char(p_date, 'YYYY-MM-DD');
  v_from text := v_to;
  v_open boolean := COALESCE(p_opened, EXISTS (SELECT 1 FROM public.day_book
        WHERE tenant_id = p_tenant_id AND date = to_char(p_date, 'YYYY-MM-DD') AND location_id = v_loc AND deleted_at IS NULL));
  v_last public.day_book;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = '42501';
  END IF;
  IF NOT v_open THEN
    SELECT * INTO v_last FROM public.day_book
     WHERE tenant_id = p_tenant_id AND location_id = v_loc AND date < v_to AND is_closed AND deleted_at IS NULL
     ORDER BY date DESC LIMIT 1;
    v_from := COALESCE(to_char(v_last.date::date + 1, 'YYYY-MM-DD'), v_to);
  END IF;
  RETURN (SELECT md5(string_agg(x, E'\n' ORDER BY x COLLATE "C")) FROM (
    SELECT CASE WHEN v_open
             THEN (SELECT jsonb_build_array('opened', trim_scale(opening_balance), trim_scale(physical_cash))::text FROM public.day_book
                    WHERE tenant_id = p_tenant_id AND date = v_to AND location_id = v_loc)
             ELSE jsonb_build_array('not opened', v_last.date, trim_scale(v_last.closing_balance), trim_scale(v_last.physical_cash))::text END
    UNION ALL
    SELECT jsonb_build_array('sale', id, date, trim_scale("totalAmount"), trim_scale("paidAmount"), "paymentMethod", "paymentStatus", location_id)::text
      FROM public.sales WHERE tenant_id = p_tenant_id AND date BETWEEN v_from AND v_to AND deleted_at IS NULL
    UNION ALL
    SELECT jsonb_build_array('expense', id, date, trim_scale(amount), payment_method, location_id)::text
      FROM public.expenses WHERE tenant_id = p_tenant_id AND date BETWEEN v_from AND v_to AND deleted_at IS NULL
    UNION ALL
    SELECT jsonb_build_array('purchase', id, date, trim_scale(total_amount), payment_type)::text
      FROM public.purchases WHERE tenant_id = p_tenant_id AND date BETWEEN v_from AND v_to AND deleted_at IS NULL
    UNION ALL
    SELECT jsonb_build_array('client payment', id, date, trim_scale(amount), payment_method)::text
      FROM public.client_payments WHERE tenant_id = p_tenant_id AND date BETWEEN v_from AND v_to AND deleted_at IS NULL
    UNION ALL
    SELECT jsonb_build_array('supplier payment', id, date, trim_scale(amount), payment_method)::text
      FROM public.supplier_payments WHERE tenant_id = p_tenant_id AND date BETWEEN v_from::date AND p_date AND deleted_at IS NULL
    UNION ALL
    SELECT jsonb_build_array('cash book', id, date, direction, trim_scale(amount), mode, ref_type, ref_id, note, location_id)::text
      FROM public.account_transactions WHERE tenant_id = p_tenant_id AND date BETWEEN v_from::date AND p_date AND ref_type IN ('SALE', 'CLIENT_REFUND')
    UNION ALL
    -- what was paid at the counter for a purchase; the same money posted again is no change
    SELECT jsonb_build_array('purchase money', date, direction, trim_scale(amount), mode, ref_id)::text
      FROM public.account_transactions WHERE tenant_id = p_tenant_id AND date BETWEEN v_from::date AND p_date AND ref_type = 'PURCHASE'
    UNION ALL
    -- the drawer's own account only: a transfer between two banks is not in the day's cash
    SELECT jsonb_build_array('other cash', id, date, direction, trim_scale(amount), mode, ref_type, account_id)::text
      FROM public.account_transactions WHERE tenant_id = p_tenant_id AND date BETWEEN v_from::date AND p_date
       AND ref_type IN ('TRANSFER', 'LOAN_EMI', 'MANUAL', 'STAFF_ADVANCE') AND account_id = public.day_book_drawer(p_tenant_id)
    UNION ALL
    SELECT jsonb_build_array('late', trim_scale(COALESCE(public.day_book_late_cash(p_tenant_id, p_date, v_loc, v_open), 0)))::text
  ) y(x));
END;
$function$
