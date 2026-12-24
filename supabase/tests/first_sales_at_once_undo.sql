-- Undo 20270261: process_sale and dispatch_sale get their old line back, exactly.
DO $undo$
DECLARE
  c_old constant text := 'ON CONFLICT (location_id, product_id, tenant_id) DO NOTHING;';
  c_new constant text := 'ON CONFLICT DO NOTHING;';
  r     record;
BEGIN
  FOR r IN SELECT oid, proname, prosrc FROM pg_proc
            WHERE pronamespace = 'public'::regnamespace AND proname IN ('process_sale', 'dispatch_sale') LOOP
    IF length(r.prosrc) - length(replace(r.prosrc, c_new, '')) <> length(c_new) OR position(c_old IN r.prosrc) > 0 THEN
      RAISE EXCEPTION '% does not have the 20270261 line exactly once; nothing changed', r.proname;
    END IF;
    EXECUTE replace(pg_get_functiondef(r.oid), c_new, c_old);
  END LOOP;
END
$undo$;
NOTIFY pgrst, 'reload schema';
