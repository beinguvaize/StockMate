CREATE OR REPLACE FUNCTION public._recalc_outstanding_for_client(p_tenant_id uuid, p_client_id text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- return_credit_in_client_balance (20270102)
-- The balance is public._client_balance: bills owed, less payments not yet
-- on a credit bill (an advance shows below zero), less live return credit.
BEGIN
  IF p_client_id IS NULL OR p_tenant_id IS NULL THEN RETURN; END IF;

  -- sums_after_the_wait (20270277): the customer first, on its own. The UPDATE below locks the same
  -- row, but adds up the bills as they were before it waited for another call on this customer.
  PERFORM 1 FROM public.clients WHERE id = p_client_id AND tenant_id = p_tenant_id FOR NO KEY UPDATE;
  UPDATE public.clients
    SET outstanding_balance = public._client_balance(p_tenant_id, p_client_id)
    WHERE id = p_client_id AND tenant_id = p_tenant_id;
END;
$function$
