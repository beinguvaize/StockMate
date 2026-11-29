-- ==============================================================
-- Shop address parts (20261206)
-- ==============================================================
-- Cases
--   1. LINE      shop_address_line gives the same line as joinAddress
--                (src/lib/setupFlow.js): order, empty landmark, messy input.
--   2. SAVE      the owner saves parts + state through set_shop_address: the
--                parts are stored tidy, `address` is the joined line, the
--                state columns change.
--   3. OLD APP   an update that changes only `address` (an older web or
--                phone): the line is kept exactly as sent, the parts cleared.
--   4. RE-SAVE   an older app re-saving the whole row with the line it read
--                (and another field changed): parts kept, line unchanged.
--   5. STALE     a write with new parts AND a different line: the parts win.
--   6. REFUSED   a 5-digit PIN, a missing city and an empty street are
--                refused in words and the row is unchanged.
--   7. NOT OWNER a staff login is refused with "Only the shop owner can
--                change business details." and the row is unchanged.
--   8. INSERT    a new row carrying parts (create-tenant) gets the line.
--   9. RESTORE   a backup file from before the migration (no part keys)
--                restores: the line as saved, parts NULL. A file with parts
--                restores them exactly, and the trigger stands aside.
--  10. GRANTS    one signature each, volatility as declared, invoker, anon
--                refused, the trigger guarded by is_restoring().
--
-- Self-contained: a throwaway tenant. Always rolls back: the block ends in a
-- RAISE either way, PASS list or FAIL reason in the exception text.

DO $test$
DECLARE
  k_tenant uuid;
  k_owner  text := gen_random_uuid()::text;
  k_staff  text := gen_random_uuid()::text;
  r        record;
  v_row    jsonb;
  v_err    text;
  v_pass   text[] := ARRAY[]::text[];
  v_job    uuid;
  v_page   jsonb;
  v_off    int;
  v_chunk  int;
  t        record;
BEGIN
  BEGIN
    -- ── fixture ────────────────────────────────────────────────────────────
    INSERT INTO public.tenants (name, slug)
    VALUES ('Address parts test', 'adr-' || substr(md5(random()::text), 1, 8))
    RETURNING id INTO k_tenant;
    INSERT INTO public.users (id, name, tenant_id, roles) VALUES
      (k_owner, 'Owner', k_tenant, ARRAY['OWNER']),
      (k_staff, 'Staff', k_tenant, ARRAY['STAFF']);
    INSERT INTO public.business_profile (id, tenant_id, name, address, state, state_code)
    VALUES ('ADR-BP', k_tenant, 'Test shop', '7 Old Road, Old Town, Somecity 600001', 'Tamil Nadu', '33');

    SELECT * INTO r FROM public.business_profile WHERE tenant_id = k_tenant;
    IF r.address <> '7 Old Road, Old Town, Somecity 600001' OR r.address_line1 IS NOT NULL THEN
      RAISE EXCEPTION 'FAIL fixture: an insert with no parts changed the line %', to_jsonb(r);
    END IF;

    -- ── 1. LINE ────────────────────────────────────────────────────────────
    IF public.shop_address_line('14, 2nd Cross', 'Jayanagar', 'Near the bus stop', 'Bengaluru', '560041')
       <> '14, 2nd Cross, Jayanagar, Near the bus stop, Bengaluru - 560041' THEN
      RAISE EXCEPTION 'FAIL LINE: order %', public.shop_address_line('14, 2nd Cross', 'Jayanagar', 'Near the bus stop', 'Bengaluru', '560041');
    END IF;
    IF public.shop_address_line('14, 2nd Cross', 'Jayanagar', '   ', 'Bengaluru', '560041')
       <> '14, 2nd Cross, Jayanagar, Bengaluru - 560041' THEN
      RAISE EXCEPTION 'FAIL LINE: empty landmark';
    END IF;
    IF public.shop_address_line(E'  14,  2nd\nCross, ', ',Jayanagar ,', '', 'Bengaluru', '560041')
       <> '14, 2nd Cross, Jayanagar, Bengaluru - 560041' THEN
      RAISE EXCEPTION 'FAIL LINE: messy input gave %', public.shop_address_line(E'  14,  2nd\nCross, ', ',Jayanagar ,', '', 'Bengaluru', '560041');
    END IF;
    IF public.shop_address_line(NULL, NULL, NULL, NULL, NULL) <> '' THEN
      RAISE EXCEPTION 'FAIL LINE: nothing should give an empty line';
    END IF;
    v_pass := v_pass || 'LINE'::text;

    -- ── 2. SAVE as the owner ───────────────────────────────────────────────
    PERFORM set_config('request.jwt.claims', json_build_object('sub', k_owner, 'role', 'authenticated')::text, true);
    v_row := public.set_shop_address(' 14, 2nd Cross ', 'Jayanagar', 'Near Ashoka Pillar', 'Bengaluru', '560041', 'Karnataka', '29');
    SELECT * INTO r FROM public.business_profile WHERE tenant_id = k_tenant;
    IF r.address <> '14, 2nd Cross, Jayanagar, Near Ashoka Pillar, Bengaluru - 560041'
       OR r.address_line1 <> '14, 2nd Cross' OR r.address_area <> 'Jayanagar'
       OR r.address_landmark <> 'Near Ashoka Pillar' OR r.address_city <> 'Bengaluru' OR r.address_pin <> '560041'
       OR r.state <> 'Karnataka' OR r.state_code <> '29' THEN
      RAISE EXCEPTION 'FAIL SAVE: row %', to_jsonb(r);
    END IF;
    IF v_row ->> 'address' <> r.address OR v_row ->> 'address_pin' <> '560041' THEN
      RAISE EXCEPTION 'FAIL SAVE: returned row differs from the table %', v_row;
    END IF;
    v_pass := v_pass || 'SAVE'::text;

    -- ── 4. RE-SAVE by an older app (line it read, phone changed) ──────────
    UPDATE public.business_profile SET address = r.address, phone = '98450 00000' WHERE tenant_id = k_tenant;
    SELECT * INTO r FROM public.business_profile WHERE tenant_id = k_tenant;
    IF r.address_pin IS DISTINCT FROM '560041' OR r.address_city IS DISTINCT FROM 'Bengaluru'
       OR r.address <> '14, 2nd Cross, Jayanagar, Near Ashoka Pillar, Bengaluru - 560041' THEN
      RAISE EXCEPTION 'FAIL RE-SAVE: parts or line changed %', to_jsonb(r);
    END IF;
    v_pass := v_pass || 'RE-SAVE'::text;

    -- ── 5. STALE line with new parts: parts win ───────────────────────────
    UPDATE public.business_profile SET address = 'stale line', address_pin = '560042' WHERE tenant_id = k_tenant;
    SELECT * INTO r FROM public.business_profile WHERE tenant_id = k_tenant;
    IF r.address <> '14, 2nd Cross, Jayanagar, Near Ashoka Pillar, Bengaluru - 560042' THEN
      RAISE EXCEPTION 'FAIL STALE: line %', r.address;
    END IF;
    v_pass := v_pass || 'STALE'::text;

    -- ── 6. REFUSED in words, row unchanged ────────────────────────────────
    BEGIN
      PERFORM public.set_shop_address('14, 2nd Cross', 'Jayanagar', NULL, 'Bengaluru', '56004', 'Karnataka', '29');
      RAISE EXCEPTION 'FAIL REFUSED: a 5-digit PIN was saved';
    EXCEPTION WHEN check_violation THEN
      IF SQLERRM <> 'PIN code must be 6 digits. This has 5.' THEN RAISE EXCEPTION 'FAIL REFUSED: pin words %', SQLERRM; END IF;
    END;
    BEGIN
      PERFORM public.set_shop_address('14, 2nd Cross', 'Jayanagar', NULL, '  ', '560041', 'Karnataka', '29');
      RAISE EXCEPTION 'FAIL REFUSED: a missing city was saved';
    EXCEPTION WHEN check_violation THEN
      IF SQLERRM <> 'Add the city. It prints on every bill.' THEN RAISE EXCEPTION 'FAIL REFUSED: city words %', SQLERRM; END IF;
    END;
    BEGIN
      PERFORM public.set_shop_address('', '', '', '', '', 'Karnataka', '29');
      RAISE EXCEPTION 'FAIL REFUSED: an empty address was saved';
    EXCEPTION WHEN check_violation THEN
      IF SQLERRM <> 'Enter the building or shop number and street.' THEN RAISE EXCEPTION 'FAIL REFUSED: street words %', SQLERRM; END IF;
    END;
    BEGIN
      PERFORM public.set_shop_address('14, 2nd Cross', 'Jayanagar', NULL, 'Bengaluru', '560041', 'Karnataka', '2X');
      RAISE EXCEPTION 'FAIL REFUSED: a bad state code was saved';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    SELECT * INTO r FROM public.business_profile WHERE tenant_id = k_tenant;
    IF r.address_pin <> '560042' OR r.address_city <> 'Bengaluru' OR r.state_code <> '29' THEN
      RAISE EXCEPTION 'FAIL REFUSED: row changed by a refused save %', to_jsonb(r);
    END IF;
    v_pass := v_pass || 'REFUSED'::text;

    -- ── 7. NOT OWNER ──────────────────────────────────────────────────────
    PERFORM set_config('request.jwt.claims', json_build_object('sub', k_staff, 'role', 'authenticated')::text, true);
    BEGIN
      PERFORM public.set_shop_address('1 Other St', 'Elsewhere', NULL, 'Mysuru', '570001', 'Karnataka', '29');
      RAISE EXCEPTION 'FAIL NOT OWNER: staff saved the address';
    EXCEPTION WHEN insufficient_privilege THEN
      IF SQLERRM <> 'Only the shop owner can change business details.' THEN RAISE EXCEPTION 'FAIL NOT OWNER: words %', SQLERRM; END IF;
    END;
    SELECT * INTO r FROM public.business_profile WHERE tenant_id = k_tenant;
    IF r.address_city <> 'Bengaluru' THEN RAISE EXCEPTION 'FAIL NOT OWNER: row changed'; END IF;
    PERFORM set_config('request.jwt.claims', json_build_object('sub', k_owner, 'role', 'authenticated')::text, true);
    v_pass := v_pass || 'NOT OWNER'::text;

    -- ── 3. OLD APP changes only the line ──────────────────────────────────
    UPDATE public.business_profile SET address = '  Shop 3, New Market, Mysuru  ' WHERE tenant_id = k_tenant;
    SELECT * INTO r FROM public.business_profile WHERE tenant_id = k_tenant;
    IF r.address <> '  Shop 3, New Market, Mysuru  '
       OR num_nonnulls(r.address_line1, r.address_area, r.address_landmark, r.address_city, r.address_pin) <> 0 THEN
      RAISE EXCEPTION 'FAIL OLD APP: line not kept as sent or parts not cleared %', to_jsonb(r);
    END IF;
    IF r.state <> 'Karnataka' THEN RAISE EXCEPTION 'FAIL OLD APP: state touched'; END IF;
    v_pass := v_pass || 'OLD APP'::text;

    -- ── 8. INSERT with parts (what create-tenant sends) ───────────────────
    -- Before the restore: restore_apply leaves app.restoring on for the rest
    -- of its transaction, and this test is one transaction.
    DELETE FROM public.business_profile WHERE tenant_id = k_tenant;
    INSERT INTO public.business_profile (id, tenant_id, name, address, address_line1, address_area, address_city, address_pin, state)
    VALUES ('ADR-BP', k_tenant, 'Test shop', 'whatever the client joined', '14, 2nd Cross', 'Jayanagar', 'Bengaluru', '560041', 'Karnataka');
    SELECT * INTO r FROM public.business_profile WHERE tenant_id = k_tenant;
    IF r.address <> '14, 2nd Cross, Jayanagar, Bengaluru - 560041' THEN
      RAISE EXCEPTION 'FAIL INSERT: line %', r.address;
    END IF;
    v_pass := v_pass || 'INSERT'::text;

    -- ── 9. RESTORE ────────────────────────────────────────────────────────
    -- (a) a file with parts: back up the shop as it is after a parts save.
    PERFORM public.set_shop_address('14, 2nd Cross', 'Jayanagar', NULL, 'Bengaluru', '560041', 'Karnataka', '29');
    v_job := public.restore_begin(k_tenant, '{"source":"shop_address_parts_test"}');
    FOR t IN SELECT * FROM public.shop_backup_tables() LOOP
      v_off := 0; v_chunk := 0;
      LOOP
        v_page := public.export_shop_table(k_tenant, t.table_name, v_off, 1000);
        PERFORM public.restore_stage(v_job, t.table_name, v_chunk, v_page);
        EXIT WHEN jsonb_array_length(v_page) < 1000;
        v_off := v_off + 1000; v_chunk := v_chunk + 1;
      END LOOP;
    END LOOP;
    UPDATE public.business_profile SET address = 'changed after backup' WHERE tenant_id = k_tenant;
    PERFORM public.restore_apply(v_job);
    SELECT * INTO r FROM public.business_profile WHERE tenant_id = k_tenant;
    IF r.address <> '14, 2nd Cross, Jayanagar, Bengaluru - 560041' OR r.address_pin IS DISTINCT FROM '560041'
       OR r.address_city IS DISTINCT FROM 'Bengaluru' OR r.address_landmark IS NOT NULL THEN
      RAISE EXCEPTION 'FAIL RESTORE: a file with parts came back as %', to_jsonb(r);
    END IF;

    -- (b) a file from before the migration: the same backup with the part
    -- keys taken out of business_profile, and a line that does NOT match
    -- parts (as an old shop's would not). It must come back exactly.
    v_job := public.restore_begin(k_tenant, '{"source":"shop_address_parts_test:old_file"}');
    FOR t IN SELECT * FROM public.shop_backup_tables() LOOP
      v_off := 0; v_chunk := 0;
      LOOP
        v_page := public.export_shop_table(k_tenant, t.table_name, v_off, 1000);
        IF t.table_name = 'business_profile' THEN
          SELECT COALESCE(jsonb_agg((e - ARRAY['address_line1','address_area','address_landmark','address_city','address_pin'])
                                    || jsonb_build_object('address', '9 Old File Lane, Oldtown')), '[]'::jsonb)
            INTO v_page FROM jsonb_array_elements(v_page) e;
          IF v_page::text LIKE '%address_pin%' THEN RAISE EXCEPTION 'FAIL RESTORE: could not make an old-format file'; END IF;
        END IF;
        PERFORM public.restore_stage(v_job, t.table_name, v_chunk, v_page);
        EXIT WHEN jsonb_array_length(v_page) < 1000;
        v_off := v_off + 1000; v_chunk := v_chunk + 1;
      END LOOP;
    END LOOP;
    PERFORM public.restore_apply(v_job);
    SELECT * INTO r FROM public.business_profile WHERE tenant_id = k_tenant;
    IF r.address <> '9 Old File Lane, Oldtown'
       OR num_nonnulls(r.address_line1, r.address_area, r.address_landmark, r.address_city, r.address_pin) <> 0
       OR r.state <> 'Karnataka' THEN
      RAISE EXCEPTION 'FAIL RESTORE: an old-format file came back as %', to_jsonb(r);
    END IF;
    v_pass := v_pass || 'RESTORE'::text;

    -- ── 10. GRANTS and shape ──────────────────────────────────────────────
    IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'set_shop_address') <> 1
       OR (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'shop_address_line') <> 1
       OR (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'shop_address_tidy') <> 1 THEN
      RAISE EXCEPTION 'FAIL GRANTS: more than one signature';
    END IF;
    SELECT provolatile, prosecdef INTO r FROM pg_proc WHERE oid = 'public.set_shop_address(text,text,text,text,text,text,text)'::regprocedure;
    IF r.provolatile <> 'v' OR r.prosecdef THEN RAISE EXCEPTION 'FAIL GRANTS: set_shop_address should be VOLATILE INVOKER'; END IF;
    IF (SELECT provolatile FROM pg_proc WHERE oid = 'public.shop_address_line(text,text,text,text,text)'::regprocedure) <> 'i' THEN
      RAISE EXCEPTION 'FAIL GRANTS: shop_address_line should be IMMUTABLE';
    END IF;
    IF has_function_privilege('anon', 'public.set_shop_address(text,text,text,text,text,text,text)', 'EXECUTE') THEN
      RAISE EXCEPTION 'FAIL GRANTS: anon can call set_shop_address';
    END IF;
    IF NOT has_function_privilege('authenticated', 'public.set_shop_address(text,text,text,text,text,text,text)', 'EXECUTE') THEN
      RAISE EXCEPTION 'FAIL GRANTS: authenticated cannot call set_shop_address';
    END IF;
    IF position('is_restoring()' in (SELECT prosrc FROM pg_proc WHERE proname = 'business_profile_address_parts')) = 0 THEN
      RAISE EXCEPTION 'FAIL GRANTS: the trigger is not guarded';
    END IF;
    v_pass := v_pass || 'GRANTS'::text;

    RAISE EXCEPTION 'shop_address_parts_test:rollback';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM <> 'shop_address_parts_test:rollback' THEN
      v_err := SQLERRM;
    END IF;
  END;

  IF v_err IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL (passed so far: %): %', array_to_string(v_pass, ', '), v_err;
  END IF;
  IF cardinality(v_pass) <> 10 THEN
    RAISE EXCEPTION 'FAIL: only % of 10 cases reported: %', cardinality(v_pass), array_to_string(v_pass, ', ');
  END IF;
  RAISE EXCEPTION 'PASS (rolled back): %', array_to_string(v_pass, ', ');
END $test$;
