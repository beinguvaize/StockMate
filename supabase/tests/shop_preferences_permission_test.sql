-- ==============================================================
-- Shop preferences follow the Settings permission
-- (20261231_shop_preferences_permission)
-- ==============================================================
-- Throwaway tenants on every plan (FREE / GROWTH / PRO / ENTERPRISE) plus one
-- other shop, each with four logins acting through `authenticated` with their
-- own JWT:
--   owner        OWNER
--   staff        STAFF                         (no Settings edit)
--   custom_edit  CUSTOM, settings.edit = true
--   custom_view  CUSTOM, settings.view only
--
-- Checks:
--   1. grants: set_shop_setting / can_edit_settings executable by
--      authenticated + service_role, not anon, not PUBLIC; can_edit_settings
--      STABLE, set_shop_setting VOLATILE, both SECURITY DEFINER with a pinned
--      search_path; the trigger function is not SECURITY DEFINER.
--   2. owner and custom_edit set each key on EVERY plan; the stored value is
--      the jsonb string the clients read; the result is {ok,key,value}.
--   3. staff and custom_view refused by the function (exact message).
--   4. another shop's owner refused for this shop.
--   5. bad key / bad value refused with their codes.
--   6. direct INSERT / UPDATE / DELETE of the three keys refused for every
--      client login on every plan (owner included: the function is the door).
--   7. OTHER keys: the full plan x login x insert/update/delete matrix is
--      identical with the new trigger disabled (= before the migration, which
--      adds nothing else on the direct path) and enabled.
--   8. restore: an older backup (no preference rows) restores and removes
--      them; a backup with them restores them exactly.
--
-- Side-effect-free: the whole block always ends in RAISE EXCEPTION, so
-- nothing commits. The PASS / FAIL line is the exception text.
-- Section 7 briefly does ALTER TABLE settings DISABLE TRIGGER inside the
-- rolled-back transaction (takes a lock on settings for the test's length).
-- ==============================================================

DO $test$
DECLARE
  plans   text[] := ARRAY['FREE','GROWTH','PRO','ENTERPRISE'];
  actors  text[] := ARRAY['owner','staff','custom_edit','custom_view'];
  prefs   text[] := ARRAY['text_style','sync_mode','send_bills_mode'];
  vals    jsonb  := '{"text_style":"upper","sync_mode":"manual","send_bills_mode":"end_of_day"}';
  tid     jsonb  := '{}';
  uid     jsonb  := '{}';
  t_other uuid   := gen_random_uuid();
  other_owner text := gen_random_uuid()::text;
  p text; a text; k text; op text;
  t uuid; u text;
  res jsonb;
  msg text;
  n int;
  out text;
  matrix_off text := '';
  matrix_on  text := '';
  passed int := 0;
  job uuid;
  page jsonb;
  r record;
  fp_a text; fp_c text;
BEGIN
  -- ── 1. grants and attributes ────────────────────────────────────────────
  IF NOT has_function_privilege('authenticated', 'public.set_shop_setting(uuid,text,text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.set_shop_setting(uuid,text,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.set_shop_setting(uuid,text,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.can_edit_settings()', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.can_edit_settings()', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL: grants on set_shop_setting / can_edit_settings are wrong';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc pr, aclexplode(pr.proacl) x
              WHERE pr.oid IN ('public.set_shop_setting(uuid,text,text)'::regprocedure,
                               'public.can_edit_settings()'::regprocedure)
                AND x.grantee = 0) THEN
    RAISE EXCEPTION 'FAIL: PUBLIC can execute set_shop_setting or can_edit_settings';
  END IF;
  IF (SELECT provolatile::text || prosecdef::text || coalesce(proconfig::text, '')
        FROM pg_proc WHERE oid = 'public.set_shop_setting(uuid,text,text)'::regprocedure)
     <> 'vtrue{search_path=public}'
  OR (SELECT provolatile::text || prosecdef::text || coalesce(proconfig::text, '')
        FROM pg_proc WHERE oid = 'public.can_edit_settings()'::regprocedure)
     <> 'strue{search_path=public}'
  OR (SELECT prosecdef FROM pg_proc WHERE oid = 'public.guard_shop_preference_write()'::regprocedure) THEN
    RAISE EXCEPTION 'FAIL: volatility / SECURITY DEFINER / search_path not as specified';
  END IF;
  passed := passed + 1;

  -- ── fixtures ────────────────────────────────────────────────────────────
  FOREACH p IN ARRAY plans LOOP
    t := gen_random_uuid();
    tid := tid || jsonb_build_object(p, t);
    INSERT INTO public.tenants (id, name, slug, plan, status)
    VALUES (t, 'Prefs test ' || p, 'prefs-test-' || lower(p) || '-' || left(t::text, 8), p, 'ACTIVE');
    FOREACH a IN ARRAY actors LOOP
      u := gen_random_uuid()::text;
      uid := uid || jsonb_build_object(p || ':' || a, u);
      INSERT INTO public.users (id, name, email, roles, status, permissions, tenant_id) VALUES (
        u, a, u || '@prefs.test',
        CASE a WHEN 'owner' THEN ARRAY['OWNER'] WHEN 'staff' THEN ARRAY['STAFF'] ELSE ARRAY['CUSTOM'] END,
        'ACTIVE',
        CASE a WHEN 'custom_edit' THEN '{"settings":{"view":true,"edit":true}}'::jsonb
               WHEN 'custom_view' THEN '{"settings":{"view":true,"edit":false}}'::jsonb
               ELSE '{}'::jsonb END,
        t);
    END LOOP;
    -- a pre-existing ordinary key and preference rows, as a shop would have
    INSERT INTO public.settings (tenant_id, key, value) VALUES
      (t, 'notifications', '{"low_stock":true}'), (t, 'text_style', '"proper"');
  END LOOP;
  INSERT INTO public.tenants (id, name, slug, plan, status)
  VALUES (t_other, 'Prefs other', 'prefs-other-' || left(t_other::text, 8), 'ENTERPRISE', 'ACTIVE');
  INSERT INTO public.users (id, name, email, roles, status, tenant_id)
  VALUES (other_owner, 'Other', other_owner || '@prefs.test', ARRAY['OWNER'], 'ACTIVE', t_other);

  -- ── 2-5. the function ───────────────────────────────────────────────────
  FOREACH p IN ARRAY plans LOOP
    t := (tid ->> p)::uuid;
    FOREACH a IN ARRAY actors LOOP
      PERFORM set_config('request.jwt.claims',
        json_build_object('sub', uid ->> (p || ':' || a), 'role', 'authenticated')::text, true);
      EXECUTE 'SET LOCAL ROLE authenticated';
      FOREACH k IN ARRAY prefs LOOP
        msg := NULL;
        BEGIN
          res := public.set_shop_setting(t, k, vals ->> k);
        EXCEPTION WHEN OTHERS THEN msg := SQLERRM;
        END;
        IF a IN ('owner', 'custom_edit') THEN
          IF msg IS NOT NULL THEN
            RAISE EXCEPTION 'FAIL: % on % could not set %: %', a, p, k, msg;
          END IF;
          IF res <> jsonb_build_object('ok', true, 'key', k, 'value', vals ->> k) THEN
            RAISE EXCEPTION 'FAIL: % on % set % returned %', a, p, k, res;
          END IF;
        ELSIF msg IS DISTINCT FROM 'SHOP_SETTING_FORBIDDEN: Only the shop owner can change this.' THEN
          RAISE EXCEPTION 'FAIL: % on % setting % expected FORBIDDEN, got %', a, p, k, coalesce(msg, 'success');
        END IF;
        passed := passed + 1;
      END LOOP;
      EXECUTE 'RESET ROLE';
    END LOOP;
    -- stored exactly as the clients read it: a jsonb string
    IF (SELECT value FROM public.settings WHERE tenant_id = t AND key = 'text_style') <> '"upper"'::jsonb
       OR (SELECT count(*) FROM public.settings WHERE tenant_id = t AND key = ANY (prefs)) <> 3 THEN
      RAISE EXCEPTION 'FAIL: stored shape on % is not the jsonb string', p;
    END IF;
    passed := passed + 1;
  END LOOP;

  -- another shop's owner, against the PRO shop
  PERFORM set_config('request.jwt.claims', json_build_object('sub', other_owner, 'role', 'authenticated')::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  msg := NULL;
  BEGIN PERFORM public.set_shop_setting((tid ->> 'PRO')::uuid, 'text_style', 'as_typed');
  EXCEPTION WHEN OTHERS THEN msg := SQLERRM; END;
  IF msg IS DISTINCT FROM 'SHOP_SETTING_FORBIDDEN: Only the shop owner can change this.' THEN
    RAISE EXCEPTION 'FAIL: another shop''s owner: %', coalesce(msg, 'success');
  END IF;
  -- nor directly
  UPDATE public.settings SET value = '"as_typed"' WHERE tenant_id = (tid ->> 'PRO')::uuid AND key = 'text_style';
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL: another shop''s owner changed the row directly'; END IF;
  EXECUTE 'RESET ROLE';
  passed := passed + 1;

  -- bad key / bad value (as the PRO owner)
  PERFORM set_config('request.jwt.claims', json_build_object('sub', uid ->> 'PRO:owner', 'role', 'authenticated')::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  msg := NULL;
  BEGIN PERFORM public.set_shop_setting((tid ->> 'PRO')::uuid, 'theme', 'dark');
  EXCEPTION WHEN OTHERS THEN msg := SQLERRM; END;
  IF msg NOT LIKE 'SHOP_SETTING_UNKNOWN_KEY:%' THEN RAISE EXCEPTION 'FAIL: unknown key: %', coalesce(msg, 'success'); END IF;
  FOREACH k IN ARRAY prefs LOOP
    msg := NULL;
    BEGIN PERFORM public.set_shop_setting((tid ->> 'PRO')::uuid, k, 'UPPER');
    EXCEPTION WHEN OTHERS THEN msg := SQLERRM; END;
    IF msg NOT LIKE 'SHOP_SETTING_BAD_VALUE:%' THEN RAISE EXCEPTION 'FAIL: bad value for %: %', k, coalesce(msg, 'success'); END IF;
    msg := NULL;
    BEGIN PERFORM public.set_shop_setting((tid ->> 'PRO')::uuid, k, NULL);
    EXCEPTION WHEN OTHERS THEN msg := SQLERRM; END;
    IF msg NOT LIKE 'SHOP_SETTING_BAD_VALUE:%' THEN RAISE EXCEPTION 'FAIL: null value for %: %', k, coalesce(msg, 'success'); END IF;
  END LOOP;
  EXECUTE 'RESET ROLE';
  passed := passed + 1;

  -- ── 6 + 7. direct writes ────────────────────────────────────────────────
  -- One probe = one statement, always undone (the inner block raises), so
  -- every probe starts from the same rows. Outcome: rows=N or err:SQLSTATE.
  -- Start each shop from the fixture rows (as postgres: a server path).
  DELETE FROM public.settings
   WHERE tenant_id IN (SELECT value::uuid FROM jsonb_each_text(tid))
     AND key IN ('sync_mode', 'send_bills_mode');
  FOR pass_no IN 1..2 LOOP
    IF pass_no = 1 THEN
      EXECUTE 'ALTER TABLE public.settings DISABLE TRIGGER settings_shop_preference_guard';
    ELSE
      EXECUTE 'ALTER TABLE public.settings ENABLE TRIGGER settings_shop_preference_guard';
    END IF;
    FOREACH p IN ARRAY plans LOOP
      t := (tid ->> p)::uuid;
      FOREACH a IN ARRAY actors LOOP
        PERFORM set_config('request.jwt.claims',
          json_build_object('sub', uid ->> (p || ':' || a), 'role', 'authenticated')::text, true);
        EXECUTE 'SET LOCAL ROLE authenticated';
        FOREACH k IN ARRAY ARRAY['notifications', 'text_style'] LOOP
          FOREACH op IN ARRAY ARRAY['insert', 'update', 'delete'] LOOP
            BEGIN
              IF op = 'insert' THEN
                -- a new ordinary key, or a preference row that does not exist yet
                EXECUTE format('INSERT INTO public.settings (tenant_id, key, value) VALUES (%L, %L, %L)',
                  t, CASE k WHEN 'notifications' THEN 'zz_probe' ELSE 'sync_mode' END,
                  CASE k WHEN 'notifications' THEN '{"x":1}' ELSE '"live"' END);
              ELSIF op = 'update' THEN
                EXECUTE format('UPDATE public.settings SET value = %L WHERE tenant_id = %L AND key = %L',
                  CASE k WHEN 'notifications' THEN '{"x":2}' ELSE '"as_typed"' END, t, k);
              ELSE
                EXECUTE format('DELETE FROM public.settings WHERE tenant_id = %L AND key = %L', t, k);
              END IF;
              GET DIAGNOSTICS n = ROW_COUNT;
              RAISE EXCEPTION 'probe:rows=%', n;
            EXCEPTION WHEN OTHERS THEN
              out := CASE WHEN SQLERRM LIKE 'probe:%' THEN substr(SQLERRM, 7) ELSE 'err:' || SQLSTATE END;
            END;
            IF k = 'notifications' THEN
              IF pass_no = 1 THEN matrix_off := matrix_off || format('%s/%s/%s=%s ', p, a, op, out);
              ELSE matrix_on := matrix_on || format('%s/%s/%s=%s ', p, a, op, out); END IF;
            ELSIF pass_no = 2 AND out <> 'err:42501' AND out <> 'rows=0' THEN
              -- rows=0 is RLS hiding the row from an UPDATE/DELETE: also not written
              RAISE EXCEPTION 'FAIL: % on % direct % of a preference was not refused: %', a, p, op, out;
            ELSIF p = 'ENTERPRISE' AND a = 'owner' AND op IN ('insert', 'update') THEN
              -- the one case today's policies let through: proves it is the trigger
              IF pass_no = 1 AND out <> 'rows=1' THEN
                RAISE EXCEPTION 'FAIL: without the guard the Enterprise owner % should write (got %); fixture wrong', op, out;
              ELSIF pass_no = 2 AND out <> 'err:42501' THEN
                RAISE EXCEPTION 'FAIL: Enterprise owner direct % of a preference: expected err:42501, got %', op, out;
              END IF;
            END IF;
          END LOOP;
        END LOOP;
        EXECUTE 'RESET ROLE';
      END LOOP;
    END LOOP;
  END LOOP;
  IF matrix_off <> matrix_on THEN
    RAISE EXCEPTION 'FAIL: other-key behaviour changed. before: % | after: %', matrix_off, matrix_on;
  END IF;
  passed := passed + 1;

  -- ── 8. restore ──────────────────────────────────────────────────────────
  t := (tid ->> 'PRO')::uuid;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', uid ->> 'PRO:owner', 'role', 'authenticated')::text, true);

  -- (a) an older backup: taken when the shop had no preference rows
  DELETE FROM public.settings WHERE tenant_id = t AND key = ANY (prefs);   -- as postgres: server path
  EXECUTE 'SET LOCAL ROLE authenticated';
  SELECT md5(string_agg(to_jsonb(s)::text, '|' ORDER BY s.key)) INTO fp_a FROM public.settings s WHERE tenant_id = t;
  job := public.restore_begin(t, '{"source":"shop_preferences_permission_test:old"}');
  FOR r IN SELECT * FROM public.shop_backup_tables() LOOP
    page := public.export_shop_table(t, r.table_name, 0, 1000);
    PERFORM public.restore_stage(job, r.table_name, 0, page);
  END LOOP;
  PERFORM public.set_shop_setting(t, 'text_style', 'as_typed');
  PERFORM public.set_shop_setting(t, 'sync_mode', 'hour');
  PERFORM public.restore_apply(job);
  SELECT md5(string_agg(to_jsonb(s)::text, '|' ORDER BY s.key)) INTO fp_c FROM public.settings s WHERE tenant_id = t;
  IF fp_a IS DISTINCT FROM fp_c THEN RAISE EXCEPTION 'FAIL: older backup did not restore settings exactly'; END IF;

  -- (b) a backup with the preference rows in it
  PERFORM public.set_shop_setting(t, 'text_style', 'upper');
  PERFORM public.set_shop_setting(t, 'send_bills_mode', 'hour');
  SELECT md5(string_agg(to_jsonb(s)::text, '|' ORDER BY s.key)) INTO fp_a FROM public.settings s WHERE tenant_id = t;
  job := public.restore_begin(t, '{"source":"shop_preferences_permission_test:new"}');
  FOR r IN SELECT * FROM public.shop_backup_tables() LOOP
    page := public.export_shop_table(t, r.table_name, 0, 1000);
    PERFORM public.restore_stage(job, r.table_name, 0, page);
  END LOOP;
  PERFORM public.set_shop_setting(t, 'text_style', 'as_typed');
  PERFORM public.set_shop_setting(t, 'sync_mode', 'live');
  PERFORM public.restore_apply(job);
  SELECT md5(string_agg(to_jsonb(s)::text, '|' ORDER BY s.key)) INTO fp_c FROM public.settings s WHERE tenant_id = t;
  IF fp_a IS DISTINCT FROM fp_c THEN RAISE EXCEPTION 'FAIL: backup with preferences did not restore them exactly'; END IF;
  IF (SELECT value FROM public.settings WHERE tenant_id = t AND key = 'text_style') <> '"upper"'::jsonb
     OR EXISTS (SELECT 1 FROM public.settings WHERE tenant_id = t AND key = 'sync_mode') THEN
    RAISE EXCEPTION 'FAIL: restored preference rows are not the backed-up ones';
  END IF;
  EXECUTE 'RESET ROLE';
  passed := passed + 1;

  RAISE EXCEPTION 'PASS: shop preferences permission -- % checks pass. other-key matrix (% probes) identical before/after: %',
    passed, cardinality(regexp_split_to_array(trim(matrix_on), ' ')), matrix_on;
END
$test$;
