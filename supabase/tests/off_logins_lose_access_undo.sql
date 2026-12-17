-- Undo for 20270212_off_logins_lose_access.sql: removes exactly the added
-- condition from each helper (definition otherwise unchanged).
SET lock_timeout = '10s';
DO $undo$
DECLARE r record; v_def text; v_new text; v_n int := 0;
BEGIN
  FOR r IN SELECT p.oid, p.proname, p.prosrc FROM pg_proc p
            WHERE p.pronamespace = 'public'::regnamespace AND position('off login (20270212)' in p.prosrc) > 0 LOOP
    v_new := regexp_replace(r.prosrc,
      ' AND (u\.|public\.users\.)?deleted_at IS NULL AND upper\(regexp_replace\(coalesce\((u\.|public\.users\.)?status, ''''\), (''\\s''|E''\\\\s''), '''', ''g''\)\) <> ''INACTIVE'' /\* off login \(20270212\) \*/', '');
    IF position('off login (20270212)' in v_new) > 0 THEN
      RAISE EXCEPTION 'undo: % not restored', r.proname;
    END IF;
    v_def := pg_get_functiondef(r.oid);
    EXECUTE replace(v_def, r.prosrc, v_new);
    v_n := v_n + 1;
  END LOOP;
  RAISE NOTICE 'undo: % helpers restored', v_n;
END $undo$;
