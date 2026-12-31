CREATE OR REPLACE FUNCTION public.settle_supplier_payment(p_id text, p_tenant_id uuid, p_supplier_id text, p_amount numeric, p_method text DEFAULT 'CASH'::text, p_date date DEFAULT CURRENT_DATE, p_reference_no text DEFAULT NULL::text, p_note text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_name text;
  v_remaining numeric := p_amount;
  v_apply numeric;
  v_due numeric;
  v_n int := 0;
  v_row_id text;
  r record;
begin
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  -- replay guard: a retry or outbox replay resends the same p_id. The first
  -- call pays; any repeat returns what it returned (nothing) and writes nothing.
  IF EXISTS (SELECT 1 FROM public.supplier_payments
              WHERE id = p_id AND tenant_id = p_tenant_id) THEN
    RETURN;
  END IF;
  INSERT INTO public.processed_ops (fn, op_id, tenant_id)
  VALUES ('settle_supplier_payment', p_tenant_id::text || ':' || p_id, p_tenant_id)
  ON CONFLICT DO NOTHING;
  IF NOT FOUND THEN
    RETURN;
  END IF;

  if p_amount is null or p_amount <= 0 then raise exception 'amount must be positive'; end if;

  -- Lock the supplier before anything reads their bills. Without this, two
  -- settlements read the same paid_amount and both allocate to the same bills.
  select name into v_name from public.suppliers
   where id = p_supplier_id and tenant_id = p_tenant_id
   for update;

  -- Spend what is already on account first. Without this a supplier could hold
  -- an unused advance while their newer bills sat open, which is exactly how
  -- [supplier name and amount redacted in this copy] became stranded.
  perform public.apply_supplier_advances(p_tenant_id, p_supplier_id);

  -- Deliberately NOT clamped at zero: a payment beyond what is owed is an
  -- advance, and clamping destroyed one worth [amount redacted in this copy].
  update public.suppliers
     set balance = coalesce(balance,0) - p_amount, updated_at = now()
   where id = p_supplier_id and tenant_id = p_tenant_id;

  -- FIFO: allocate to oldest unpaid credit purchases (one payment row per order)
  for r in
    select id, total_amount, coalesce(paid_amount,0) as paid
      from public.purchases
     where supplier_id = p_supplier_id and tenant_id = p_tenant_id and deleted_at is null
       and upper(coalesce(payment_type,'')) in ('CREDIT','UDHAAR','POST-CAPITAL')
       and (total_amount - coalesce(paid_amount,0)) > 0.005
     order by date asc, created_at asc
     for update
  loop
    exit when v_remaining <= 0.005;
    v_due   := r.total_amount - r.paid;
    v_apply := least(v_remaining, v_due);
    v_row_id := case when v_n = 0 then p_id else p_id || '-' || v_n end;
    insert into public.supplier_payments
      (id, tenant_id, supplier_id, supplier_name, amount, payment_method, date, reference_no, note, purchase_id)
    values (v_row_id, p_tenant_id, p_supplier_id, v_name, v_apply, p_method, p_date, p_reference_no, p_note, r.id);
    update public.purchases set paid_amount = coalesce(paid_amount,0) + v_apply, updated_at = now()
      where id = r.id and tenant_id = p_tenant_id;
    v_remaining := v_remaining - v_apply;
    v_n := v_n + 1;
  end loop;

  -- leftover (advance, or no open credit orders) -> single on-account row
  if v_remaining > 0.005 then
    v_row_id := case when v_n = 0 then p_id else p_id || '-' || v_n end;
    insert into public.supplier_payments
      (id, tenant_id, supplier_id, supplier_name, amount, payment_method, date, reference_no, note, purchase_id)
    values (v_row_id, p_tenant_id, p_supplier_id, v_name, v_remaining, p_method, p_date, p_reference_no, p_note, null);
  end if;
end $function$
