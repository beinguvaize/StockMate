CREATE OR REPLACE FUNCTION public.purchases_set_amount_owed()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;
  -- Derived from the saved tax every time: a value a client sends is ignored.
  NEW.amount_owed := public.purchase_amount_owed(
    NEW.total_amount, NEW.taxable_amount, NEW.tax_rate,
    NEW.cgst_amount, NEW.sgst_amount, NEW.igst_amount);
  RETURN NEW;
END
$function$
