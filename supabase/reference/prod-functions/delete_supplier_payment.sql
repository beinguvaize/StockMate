CREATE OR REPLACE FUNCTION public.delete_supplier_payment(p_tenant_id uuid, p_payment_id text)
 RETURNS numeric
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_self    record;
  v_root    text;
  v_root_at timestamptz;
  v_cur_at  timestamptz;
  v_parent  text;
  v_par     record;
  v_total   numeric := 0;
  r         record;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  -- The exact row the button was on.
  SELECT id, supplier_id, created_at INTO v_self
    FROM public.supplier_payments
   WHERE tenant_id = p_tenant_id AND id = p_payment_id AND deleted_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Payment % not found, or already deleted', p_payment_id;
  END IF;

  v_root    := v_self.id;
  v_cur_at  := v_self.created_at;

  -- Step 1: '-APPn' -> the advance it was taken from (any state: a fully used
  -- advance is soft-deleted, its allocations are not).
  IF v_root ~ '-APP[0-9]+$' THEN
    v_parent := regexp_replace(v_root, '-APP[0-9]+$', '');
    SELECT id, created_at INTO v_par FROM public.supplier_payments
     WHERE tenant_id = p_tenant_id AND id = v_parent AND supplier_id = v_self.supplier_id;
    IF FOUND THEN
      v_root   := v_par.id;
      v_cur_at := v_par.created_at;
    END IF;
  END IF;

  -- Step 2: '-N' -> the first row of the same settle_supplier_payment call.
  IF v_root ~ '-[0-9]+$' THEN
    v_parent := regexp_replace(v_root, '-[0-9]+$', '');
    SELECT id, created_at INTO v_par FROM public.supplier_payments
     WHERE tenant_id = p_tenant_id AND id = v_parent AND supplier_id = v_self.supplier_id;
    IF FOUND AND v_par.created_at IS NOT DISTINCT FROM v_cur_at THEN
      v_root := v_par.id;
    END IF;
  END IF;

  SELECT created_at INTO v_root_at FROM public.supplier_payments
   WHERE tenant_id = p_tenant_id AND id = v_root;

  FOR r IN
    SELECT sp.id, sp.amount, sp.supplier_id, sp.purchase_id
      FROM public.supplier_payments sp
     WHERE sp.tenant_id = p_tenant_id
       AND sp.deleted_at IS NULL
       AND sp.supplier_id = v_self.supplier_id
       AND (
             sp.id = v_root
          OR sp.id = v_self.id
          OR ( left(sp.id, length(v_root) + 1) = v_root || '-'
               AND (
                     -- root-N: a slice of the same statement
                     ( substr(sp.id, length(v_root) + 2) ~ '^[0-9]+$'
                       AND sp.created_at IS NOT DISTINCT FROM v_root_at )
                     -- root-APPn: allocation of the root as an advance
                  OR substr(sp.id, length(v_root) + 2) ~ '^APP[0-9]+$'
                     -- root-N-APPn: allocation of a proven slice
                  OR ( substr(sp.id, length(v_root) + 2) ~ '^[0-9]+-APP[0-9]+$'
                       AND EXISTS (
                         SELECT 1 FROM public.supplier_payments s2
                          WHERE s2.tenant_id = p_tenant_id
                            AND s2.id = regexp_replace(sp.id, '-APP[0-9]+$', '')
                            AND s2.supplier_id = v_self.supplier_id
                            AND s2.created_at IS NOT DISTINCT FROM v_root_at ) )
                   ) )
           )
     FOR UPDATE
  LOOP
    UPDATE public.supplier_payments SET deleted_at = now()
     WHERE id = r.id AND tenant_id = p_tenant_id;

    IF r.purchase_id IS NOT NULL THEN
      UPDATE public.purchases
         SET paid_amount = GREATEST(0, COALESCE(paid_amount, 0) - r.amount),
             updated_at  = now()
       WHERE id = r.purchase_id AND tenant_id = p_tenant_id;
    END IF;

    UPDATE public.suppliers
       SET balance = COALESCE(balance, 0) + r.amount, updated_at = now()
     WHERE id = r.supplier_id AND tenant_id = p_tenant_id;

    v_total := v_total + r.amount;
  END LOOP;

  IF v_total = 0 THEN
    RAISE EXCEPTION 'Payment % not found, or already deleted', p_payment_id;
  END IF;

  RETURN v_total;
END $function$
