-- Undo of 20270303: a new purchase line joins the newest bill again, whatever its number.
-- Bills saved meanwhile keep their bill_id.
DO $patch$
DECLARE
  v_fn text := 'public.purchases_assign_bill_id()';
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(v_fn)) IS DISTINCT FROM 'b50fb5f4746275fd4552d1a8b3352d09' THEN
    RAISE EXCEPTION 'undo of 20270303: purchases_assign_bill_id is not the body 20270303 leaves; nothing changed';
  END IF;
  EXECUTE $def$
CREATE OR REPLACE FUNCTION public.purchases_assign_bill_id()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_bill text;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  IF NEW.bill_id IS NOT NULL THEN
    RETURN NEW;
  END IF;

  SELECT p.bill_id INTO v_bill
  FROM public.purchases p
  WHERE p.tenant_id = NEW.tenant_id
    AND p.deleted_at IS NULL
    AND p.bill_id IS NOT NULL
    AND p.supplier_id IS NOT DISTINCT FROM NEW.supplier_id
    AND p.date = NEW.date
    AND UPPER(COALESCE(p.payment_type,'')) = UPPER(COALESCE(NEW.payment_type,''))
    AND p.created_at >= COALESCE(NEW.created_at, now()) - interval '10 minutes'
  ORDER BY p.created_at DESC
  LIMIT 1;

  -- No open burst to join: this row starts its own bill and names it.
  NEW.bill_id := COALESCE(v_bill, NEW.id);
  RETURN NEW;
END $function$
$def$;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(v_fn)) IS DISTINCT FROM '6010e3939d567e2959c1b59d456f10c4' THEN
    RAISE EXCEPTION 'undo of 20270303: purchases_assign_bill_id did not come out as expected; nothing changed';
  END IF;
END
$patch$;
