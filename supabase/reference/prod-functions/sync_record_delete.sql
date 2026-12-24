CREATE OR REPLACE FUNCTION public.sync_record_delete()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  -- A restore puts back exactly what was saved; the phone learns of it from
  -- restore_jobs and reloads in full, so its wipe records nothing.
  IF public.is_restoring() THEN RETURN OLD; END IF;
  IF OLD.tenant_id IS NOT NULL THEN
    INSERT INTO public._sync_tombstones (tenant_id, tbl, row_id)
    VALUES (OLD.tenant_id, TG_TABLE_NAME, OLD.id::text);
  END IF;
  -- Occasional sweep, so the table never needs a job of its own.
  IF random() < 0.01 THEN
    DELETE FROM public._sync_tombstones WHERE deleted_at < now() - interval '14 days';
  END IF;
  RETURN OLD;
END
$function$
