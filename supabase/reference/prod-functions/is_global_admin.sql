CREATE OR REPLACE FUNCTION public.is_global_admin()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT EXISTS (
    SELECT 1 FROM public.users
     WHERE id = (auth.uid())::text AND deleted_at IS NULL AND upper(regexp_replace(coalesce(status, ''), '\s', '', 'g')) <> 'INACTIVE' /* off login (20270212) */
       AND roles @> ARRAY['GLOBAL_ADMIN']::text[]
  );
$function$
