-- ==============================================================
-- 20270212: a switched-off or removed login resolves to no shop
-- ==============================================================
-- A login is OFF when users.deleted_at is set, or users.status is INACTIVE
-- (trimmed, any case: the same rule as the seat count in 20270207). Until now
-- the RLS helpers looked up the caller's users row by id only, so an off login
-- with a live session kept reading and writing its shop.
--
-- Each helper below keeps its single users lookup by primary key; this adds
-- the off rule to that one WHERE clause, nothing else. Patched in place from
-- the live definition (pg_get_functiondef), so volatility, SECURITY DEFINER,
-- search_path, owner and grants are unchanged. Each patch must find its WHERE
-- clause exactly once or the migration stops.
--
-- Result for an off login: current_tenant_id() is NULL and every
-- is_*/can_*/caller_may helper is false, the owner-only paths (backup export
-- and restore, till PINs, pass flags, shop settings) refuse, so RLS shows no rows and refuses
-- writes, and the SECURITY DEFINER functions that check the caller through
-- these helpers (process_sale, edit_sale, process_purchase, the open RPCs)
-- refuse. Re-activating (status back to ACTIVE, deleted_at NULL) restores
-- access on the next statement: nothing is cached.
--
-- Unchanged: service role, cron and SQL (no auth.uid(): the helpers already
-- answered NULL/false), the restore path, till devices (they sign in as a
-- login; an ACTIVE login is unaffected), and every ACTIVE login.
--
-- Till PINs: _till_caller_can_manage, set_till_pin and clear_till_pin are not
-- on every database (20261223_till_pins_and_overrides.sql is on DEV, not on
-- prod). Those three, and only those, may be missing: 19 helpers on DEV, 16 on
-- prod. Any other missing helper, a second function of one of these names, or
-- any other count stops the migration with nothing written.
-- WHEN THE TILL PIN MIGRATION GOES TO PROD it must carry the off rule itself,
-- in all three functions, with the same condition and marker as below. This
-- file does not run again for it, so without that an off login could set PINs.
-- Undo: supabase/tests/off_logins_lose_access_undo.sql (exact).

SET lock_timeout = '10s';

DO $off$
DECLARE
  r       record;
  v_def   text;
  v_src   text;
  v_new   text;
  v_m     text[];
  v_n     int;
  v_add   text;
  v_names text[] := ARRAY[
    'current_tenant_id', 'is_global_admin', 'is_tenant_admin', 'is_tenant_member',
    'is_admin', 'is_admin_safe', 'is_staff', 'can_manage_users', 'can_write_daybook',
    'can_write_inventory', 'can_edit_settings', 'can_edit_payroll', 'caller_may',
    '_till_caller_can_manage',
    -- owner-only paths that look the caller up themselves: backup export and
    -- restore (_assert_shop_owner), till PINs, pass flags, shop settings
    '_assert_shop_owner', 'set_till_pin', 'clear_till_pin', 'pass_flags_list',
    'set_shop_setting'];
  -- may be missing (see the header); nothing else may
  v_maybe text[] := ARRAY['_till_caller_can_manage', 'set_till_pin', 'clear_till_pin'];
  v_gone  text[];
  v_done  int := 0;
BEGIN
  SELECT coalesce(array_agg(x ORDER BY x), '{}') INTO v_gone FROM unnest(v_names) x
   WHERE NOT EXISTS (SELECT 1 FROM pg_proc p
                      WHERE p.pronamespace = 'public'::regnamespace AND p.proname = x);
  IF NOT (v_gone <@ v_maybe) THEN
    RAISE EXCEPTION 'off login: required helpers missing: %; not changed',
      (SELECT string_agg(x, ', ') FROM unnest(v_gone) x WHERE x <> ALL (v_maybe));
  END IF;
  FOR r IN
    SELECT p.oid, p.proname, p.prosrc
      FROM pg_proc p
     WHERE p.pronamespace = 'public'::regnamespace AND p.proname = ANY (v_names)
  LOOP
    v_src := r.prosrc;
    IF position('off login (20270212)' in v_src) > 0 THEN
      v_done := v_done + 1;
      CONTINUE;  -- already patched
    END IF;
    v_n := (SELECT count(*) FROM regexp_matches(v_src, 'WHERE (u\.|public\.users\.)?id = \(auth\.uid\(\)\)::text', 'g'));
    IF v_n <> 1 THEN
      RAISE EXCEPTION 'off login: % has % caller lookups, expected 1; not changed', r.proname, v_n;
    END IF;
    v_m := regexp_match(v_src, 'WHERE (u\.|public\.users\.)?id = \(auth\.uid\(\)\)::text');
    v_add := format(' AND %1$sdeleted_at IS NULL AND upper(regexp_replace(coalesce(%1$sstatus, ''''), ''\s'', '''', ''g'')) <> ''INACTIVE'' /* off login (20270212) */',
                    coalesce(v_m[1], ''));
    v_new := regexp_replace(v_src, '(WHERE (u\.|public\.users\.)?id = \(auth\.uid\(\)\)::text)', '\1' || replace(v_add, '\', '\\'));
    v_def := pg_get_functiondef(r.oid);
    IF (length(v_def) - length(replace(v_def, v_src, ''))) / length(v_src) <> 1 THEN
      RAISE EXCEPTION 'off login: body of % not found exactly once in its definition', r.proname;
    END IF;
    EXECUTE replace(v_def, v_src, v_new);
    v_done := v_done + 1;
  END LOOP;
  IF v_done <> cardinality(v_names) - cardinality(v_gone) THEN
    RAISE EXCEPTION 'off login: patched % helpers, expected %', v_done, cardinality(v_names) - cardinality(v_gone);
  END IF;
  RAISE NOTICE 'off login: % helpers carry the rule; not on this database: %', v_done, v_gone;
END $off$;
