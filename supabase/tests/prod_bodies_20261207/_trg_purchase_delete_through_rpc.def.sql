CREATE OR REPLACE FUNCTION public._trg_purchase_delete_through_rpc()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
-- purchase_delete_only_through_delete_purchase (20270152)
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  -- Inside delete_purchase / edit_purchase_bill (SECURITY DEFINER) this is
  -- their owner; for the service role, cron and migrations it is not an API
  -- role either. Only a bare table write from an app is refused.
  IF current_user::text NOT IN ('anon', 'authenticated') THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  RAISE EXCEPTION USING
    MESSAGE = 'Update the app to delete a purchase. (Support code SRV-03)',
    DETAIL  = 'This version of the app deletes a purchase without taking its stock and the supplier''s balance back. The updated app does both.',
    HINT    = 'APP_UPDATE_REQUIRED';
END;
$function$
