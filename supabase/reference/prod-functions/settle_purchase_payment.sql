CREATE OR REPLACE FUNCTION public.settle_purchase_payment(p_id text, p_tenant_id uuid, p_supplier_id text, p_purchase_id text, p_amount numeric, p_method text DEFAULT 'CASH'::text, p_date date DEFAULT CURRENT_DATE, p_reference_no text DEFAULT NULL::text, p_note text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_name text;
  v_total numeric;
  v_paid  numeric;
begin
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  if p_amount is null or p_amount <= 0 then raise exception 'amount must be positive'; end if;

  -- Lock the supplier first: everything below moves its balance, and holding
  -- this makes two settlements for the same supplier take turns.
  select name into v_name from public.suppliers
   where id = p_supplier_id and tenant_id = p_tenant_id
   for update;

  if p_purchase_id is not null then
    select total_amount, coalesce(paid_amount,0) into v_total, v_paid
      from public.purchases
     where id = p_purchase_id and tenant_id = p_tenant_id and deleted_at is null
     for update;

    if v_total is null then
      raise exception 'Bill % not found, or already deleted', p_purchase_id;
    end if;

    -- Read under the lock, so a second device cannot have slipped a payment in
    -- between the screen showing the due figure and this running.
    if p_amount > (v_total - v_paid) + 0.005 then
      raise exception
        'That is more than this bill still owes: % due, % offered. Record the extra as an on-account payment instead.',
        round(v_total - v_paid, 2), round(p_amount, 2);
    end if;
  end if;

  insert into public.supplier_payments
    (id, tenant_id, supplier_id, supplier_name, amount, payment_method, date, reference_no, note, purchase_id)
  values (p_id, p_tenant_id, p_supplier_id, v_name, p_amount, p_method, p_date, p_reference_no, p_note, p_purchase_id);

  if p_purchase_id is not null then
    update public.purchases set paid_amount = coalesce(paid_amount,0) + p_amount, updated_at = now()
     where id = p_purchase_id and tenant_id = p_tenant_id;
  end if;

  update public.suppliers set balance = greatest(0, coalesce(balance,0) - p_amount), updated_at = now()
   where id = p_supplier_id and tenant_id = p_tenant_id;
end $function$
