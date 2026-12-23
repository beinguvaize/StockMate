-- Undo for 20270212_off_logins_lose_access.sql: removes exactly the added
-- condition from each helper (definition otherwise unchanged).
-- Works with or without the three till PIN functions (19 helpers on DEV, 16 on
-- prod). Run again, or before 20270212, it changes nothing. If only some of
-- the helpers carry the rule, it stops with nothing written.
-- If the till PIN migration has reached prod since, its three functions carry
-- the same marker and lose the rule here too.
SET lock_timeout = '10s';
DO $undo$
DECLARE
  r record; v_def text; v_new text; v_n int := 0; v_here int; v_marked int;
  v_names text[] := ARRAY[
    'current_tenant_id', 'is_global_admin', 'is_tenant_admin', 'is_tenant_member',
    'is_admin', 'is_admin_safe', 'is_staff', 'can_manage_users', 'can_write_daybook',
    'can_write_inventory', 'can_edit_settings', 'can_edit_payroll', 'caller_may',
    '_till_caller_can_manage', '_assert_shop_owner', 'set_till_pin', 'clear_till_pin',
    'pass_flags_list', 'set_shop_setting'];
BEGIN
  SELECT count(*), count(*) FILTER (WHERE position('off login (20270212)' in p.prosrc) > 0)
    INTO v_here, v_marked
    FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname = ANY (v_names);
  IF v_marked NOT IN (0, v_here) THEN
    RAISE EXCEPTION 'undo: only % of the % helpers carry the rule; not changed', v_marked, v_here;
  END IF;
  FOR r IN SELECT p.oid, p.proname, p.prosrc FROM pg_proc p
            WHERE p.pronamespace = 'public'::regnamespace AND p.proname = ANY (v_names)
              AND position('off login (20270212)' in p.prosrc) > 0 LOOP
    v_new := regexp_replace(r.prosrc,
      ' AND (u\.|public\.users\.)?deleted_at IS NULL AND upper\(regexp_replace\(coalesce\((u\.|public\.users\.)?status, ''''\), (''\\s''|E''\\\\s''), '''', ''g''\)\) <> ''INACTIVE'' /\* off login \(20270212\) \*/', '');
    IF position('off login (20270212)' in v_new) > 0 THEN
      RAISE EXCEPTION 'undo: % not restored', r.proname;
    END IF;
    v_def := pg_get_functiondef(r.oid);
    EXECUTE replace(v_def, r.prosrc, v_new);
    v_n := v_n + 1;
  END LOOP;
  RAISE NOTICE 'undo: % of % helpers restored', v_n, v_here;
END $undo$;
