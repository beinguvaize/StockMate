CREATE OR REPLACE FUNCTION public.tg_day_book_stays_closed()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF OLD.is_closed AND OLD.deleted_at IS NULL AND current_user IN ('authenticated', 'anon')
     AND COALESCE(current_setting('app.restoring', true), '') <> 'on' THEN
    RAISE EXCEPTION 'This day is already closed. Nothing was changed.' USING HINT = 'DAY_CLOSED';
  END IF;
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END;
$function$
