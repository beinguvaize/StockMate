-- catalog_lookup (20270305). One DO block ending in a RAISE ('ALL OK ...' or 'FAIL ...'), so
-- nothing persists. Local: catalog_lookup_local.sh, which adds the two-connection part.
DO $t$
DECLARE
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid();
  r jsonb; n int; v text; q text; role_ text; ts timestamptz; ok text[] := '{}';
  milk jsonb := '{"source":"OFF_FOOD","name":"Test Ghee","brand":"Testbrand","pack_size":"200 ml","category_key":"dairy","source_categories":["en:ghee"],"source_url":"https://example.test/p","licence":"ODbL"}';
BEGIN
  INSERT INTO public.tenants (id, name) VALUES (a, 'Catalog A'), (b, 'Catalog B');

  -- 1 rights: the apps can do nothing, the service role can call
  FOREACH role_ IN ARRAY ARRAY['anon', 'authenticated'] LOOP
    FOREACH q IN ARRAY ARRAY['SELECT 1 FROM public.catalog_items', 'SELECT 1 FROM public.catalog_fetches', 'SELECT 1 FROM public.catalog_lookup_usage',
      'INSERT INTO public.catalog_fetches (code, state, tried_at) VALUES (''00000000'', ''MISS'', now())', 'DELETE FROM public.catalog_items', 'UPDATE public.catalog_lookup_usage SET fetches = 0',
      'SELECT public.catalog_lookup_begin(''8900000000012'', gen_random_uuid())', 'SELECT public.catalog_lookup_finish(''8900000000012'', ''MISS'', NULL, NULL)'] LOOP
      EXECUTE format('SET LOCAL ROLE %I', role_);
      BEGIN EXECUTE q; v := 'allowed'; EXCEPTION WHEN OTHERS THEN v := SQLSTATE; END;
      RESET ROLE;
      IF v <> '42501' THEN RAISE EXCEPTION 'FAIL 1: % as %: % want 42501', q, role_, v; END IF;
    END LOOP;
  END LOOP;
  SELECT count(*) INTO n FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relname IN ('catalog_items', 'catalog_fetches', 'catalog_lookup_usage') AND relrowsecurity;
  IF n <> 3 THEN RAISE EXCEPTION 'FAIL 1: row security on % of 3', n; END IF;
  SET LOCAL ROLE service_role;
  r := public.catalog_lookup_begin('8900000000012', a);
  RESET ROLE;
  IF r->>'status' <> 'fetch' OR r->'item' <> 'null'::jsonb THEN RAISE EXCEPTION 'FAIL 1: service role got %', r; END IF;
  ok := ok || '1 rights'::text;

  -- 2 one claim; found; the kept answer is free
  r := public.catalog_lookup_begin('8900000000012', b);
  IF r->>'status' <> 'busy' THEN RAISE EXCEPTION 'FAIL 2: second shop got %', r; END IF;
  IF public.catalog_lookup_finish('8900000000012', 'FOUND', milk, NULL) <> 'kept' THEN RAISE EXCEPTION 'FAIL 2: not recorded'; END IF;
  r := public.catalog_lookup_begin('8900000000012', b);
  IF r->>'status' <> 'hit' OR r->'item'->>'name' <> 'Test Ghee' OR r->'item'->>'source_categories' <> '["en:ghee"]' THEN RAISE EXCEPTION 'FAIL 2: %', r; END IF;
  SELECT count(*) INTO n FROM public.catalog_lookup_usage WHERE tenant_id = b;
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL 2: a kept answer was counted'; END IF;
  SELECT next_try_at - tried_at INTO v FROM public.catalog_fetches WHERE code = '8900000000012';
  IF v::interval NOT BETWEEN '180 days' AND '180 days 1 minute' THEN RAISE EXCEPTION 'FAIL 2: refresh after %', v; END IF;
  -- a late answer to a closed claim changes nothing
  IF public.catalog_lookup_finish('8900000000012', 'ERROR', NULL, 'late') <> 'closed' THEN RAISE EXCEPTION 'FAIL 2: a late answer was taken'; END IF;
  ok := ok || '2 one claim, hit free'::text;

  -- 3 over 180 days: asked again; the old answer stays through a failure and an unknown
  UPDATE public.catalog_fetches SET next_try_at = now() - interval '1 day', tried_at = now() - interval '181 days';
  r := public.catalog_lookup_begin('8900000000012', a);
  IF r->>'status' <> 'fetch' OR r->'item'->>'name' <> 'Test Ghee' THEN RAISE EXCEPTION 'FAIL 3: refresh %', r; END IF;
  IF public.catalog_lookup_begin('8900000000012', b)->>'status' <> 'hit' THEN RAISE EXCEPTION 'FAIL 3: old answer not served while refreshing'; END IF;
  PERFORM public.catalog_lookup_finish('8900000000012', 'ERROR', NULL, 'timeout');
  IF public.catalog_lookup_begin('8900000000012', b)->>'status' <> 'hit' THEN RAISE EXCEPTION 'FAIL 3: old answer lost after a failure'; END IF;
  -- hidden by hand while it was being asked for: finish says so, and the shops never see it
  UPDATE public.catalog_items SET status = 'HIDDEN';
  UPDATE public.catalog_fetches SET state = 'FETCHING';
  IF public.catalog_lookup_finish('8900000000012', 'FOUND', milk, NULL) <> 'hidden' THEN RAISE EXCEPTION 'FAIL 3: finish did not say hidden'; END IF;
  IF public.catalog_lookup_finish('8900000000012', 'FOUND', milk, NULL) <> 'hidden' THEN RAISE EXCEPTION 'FAIL 3: a late finish did not say hidden'; END IF;
  IF public.catalog_lookup_begin('8900000000012', b)->>'status' <> 'miss' THEN RAISE EXCEPTION 'FAIL 3: a hidden item came back'; END IF;
  -- when the refresh is due it is not asked for either
  UPDATE public.catalog_fetches SET next_try_at = now() - interval '1 day', tried_at = now() - interval '181 days';
  IF public.catalog_lookup_begin('8900000000012', b)->>'status' <> 'miss' THEN RAISE EXCEPTION 'FAIL 3: a hidden item was asked for again'; END IF;
  -- another site's answer is still served and refreshed, the hidden one stays hidden
  INSERT INTO public.catalog_items (code, source, name, source_url, licence) VALUES ('8900000000012', 'OFF_BEAUTY', 'Test Balm', 'https://example.test/b', 'ODbL');
  r := public.catalog_lookup_begin('8900000000012', a);
  IF r->>'status' <> 'fetch' OR r->'item'->>'name' <> 'Test Balm' THEN RAISE EXCEPTION 'FAIL 3: beside a hidden item: %', r; END IF;
  IF public.catalog_lookup_finish('8900000000012', 'FOUND', milk, NULL) <> 'hidden' THEN RAISE EXCEPTION 'FAIL 3: finish un-hid it'; END IF;
  IF public.catalog_lookup_begin('8900000000012', b)->'item'->>'name' <> 'Test Balm' THEN RAISE EXCEPTION 'FAIL 3: the hidden item is shown'; END IF;
  ok := ok || '3 refresh, hidden'::text;

  -- 4 unknown for 30 days, then asked again
  DELETE FROM public.catalog_fetches; DELETE FROM public.catalog_items; DELETE FROM public.catalog_lookup_usage;
  PERFORM public.catalog_lookup_begin('8900000000029', a);
  PERFORM public.catalog_lookup_finish('8900000000029', 'MISS', NULL, NULL);
  IF public.catalog_lookup_begin('8900000000029', a)->>'status' <> 'miss' THEN RAISE EXCEPTION 'FAIL 4: miss'; END IF;
  SELECT next_try_at - tried_at INTO v FROM public.catalog_fetches;
  IF v::interval NOT BETWEEN '30 days' AND '30 days 1 minute' THEN RAISE EXCEPTION 'FAIL 4: %', v; END IF;
  UPDATE public.catalog_fetches SET next_try_at = now() - interval '1 second', tried_at = now() - interval '30 days';
  IF public.catalog_lookup_begin('8900000000029', a)->>'status' <> 'fetch' THEN RAISE EXCEPTION 'FAIL 4: not asked after 30 days'; END IF;
  -- a claim nobody finished can be taken after 30 seconds, not before
  UPDATE public.catalog_fetches SET tried_at = clock_timestamp() - interval '25 seconds';
  IF public.catalog_lookup_begin('8900000000029', a)->>'status' <> 'busy' THEN RAISE EXCEPTION 'FAIL 4: taken over too early'; END IF;
  UPDATE public.catalog_fetches SET tried_at = clock_timestamp() - interval '31 seconds';
  IF public.catalog_lookup_begin('8900000000029', a)->>'status' <> 'fetch' THEN RAISE EXCEPTION 'FAIL 4: stuck claim not taken over'; END IF;
  ok := ok || '4 miss, stuck claim'::text;

  -- 5 failures: 15 minutes, 1 hour, 6 hours, 6 hours
  FOREACH v IN ARRAY ARRAY['15 minutes', '1 hour', '6 hours', '6 hours'] LOOP
    PERFORM public.catalog_lookup_finish('8900000000029', 'ERROR', NULL, 'timeout');
    IF public.catalog_lookup_begin('8900000000029', a)->>'status' <> 'busy' THEN RAISE EXCEPTION 'FAIL 5: asked again at once'; END IF;
    SELECT next_try_at INTO ts FROM public.catalog_fetches;
    IF ts NOT BETWEEN clock_timestamp() + v::interval - interval '1 minute' AND clock_timestamp() + v::interval THEN RAISE EXCEPTION 'FAIL 5: want % got %', v, ts - now(); END IF;
    UPDATE public.catalog_fetches SET state = 'FETCHING';
  END LOOP;
  PERFORM public.catalog_lookup_finish('8900000000029', 'MISS', NULL, NULL);
  SELECT attempts INTO n FROM public.catalog_fetches;
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL 5: failures not cleared'; END IF;
  ok := ok || '5 retry times'::text;

  -- 6 limits: 5 a minute, 100 a day a shop, 500 a day for all
  DELETE FROM public.catalog_fetches; DELETE FROM public.catalog_lookup_usage;
  INSERT INTO public.catalog_fetches (code, state, tried_at, next_try_at) SELECT '1000000' || i, 'MISS', clock_timestamp() - interval '50 seconds', now() + interval '1 day' FROM generate_series(1, 5) i;
  r := public.catalog_lookup_begin('8900000000036', a);
  IF r->>'status' <> 'limit' OR r->>'reason' <> 'minute' THEN RAISE EXCEPTION 'FAIL 6: sixth in a minute %', r; END IF;
  UPDATE public.catalog_fetches SET tried_at = clock_timestamp() - interval '61 seconds';
  INSERT INTO public.catalog_lookup_usage VALUES (a, (now() AT TIME ZONE 'Asia/Kolkata')::date, 100);
  r := public.catalog_lookup_begin('8900000000036', a);
  IF r->>'reason' <> 'shop_day' OR r->>'status' <> 'limit' THEN RAISE EXCEPTION 'FAIL 6: 101st of a shop %', r; END IF;
  IF public.catalog_lookup_begin('8900000000036', b)->>'status' <> 'fetch' THEN RAISE EXCEPTION 'FAIL 6: another shop held back'; END IF;
  UPDATE public.catalog_lookup_usage SET fetches = 500 WHERE tenant_id = a;
  r := public.catalog_lookup_begin('8900000000043', b);
  IF r->>'reason' <> 'day' THEN RAISE EXCEPTION 'FAIL 6: 501st of the day %', r; END IF;
  UPDATE public.catalog_lookup_usage SET day = day - 1;
  IF public.catalog_lookup_begin('8900000000043', b)->>'status' <> 'fetch' THEN RAISE EXCEPTION 'FAIL 6: not open the next day'; END IF;
  ok := ok || '6 limits'::text;

  -- 7 five failures in 5 minutes stop all asking for 15 minutes; a kept answer is still served
  DELETE FROM public.catalog_fetches; DELETE FROM public.catalog_lookup_usage;
  INSERT INTO public.catalog_fetches (code, state, tried_at, next_try_at) SELECT '1000000' || i, 'ERROR', clock_timestamp() - interval '2 minutes' - i * interval '50 seconds', now() + interval '1 day' FROM generate_series(1, 5) i;
  r := public.catalog_lookup_begin('8900000000036', a);
  IF r->>'status' <> 'busy' OR r->>'reason' <> 'sites_failing' THEN RAISE EXCEPTION 'FAIL 7: %', r; END IF;
  INSERT INTO public.catalog_items (code, source, name, source_url, licence) VALUES ('8900000000050', 'OFF_BEAUTY', 'Kept', 'https://example.test/k', 'ODbL');
  INSERT INTO public.catalog_fetches (code, state, tried_at, next_try_at) VALUES ('8900000000050', 'FOUND', now() - interval '200 days', now() - interval '20 days');
  IF public.catalog_lookup_begin('8900000000050', a)->>'status' <> 'hit' THEN RAISE EXCEPTION 'FAIL 7: kept answer not served'; END IF;
  UPDATE public.catalog_fetches SET tried_at = tried_at - interval '14 minutes' WHERE state = 'ERROR';
  IF public.catalog_lookup_begin('8900000000036', a)->>'status' <> 'fetch' THEN RAISE EXCEPTION 'FAIL 7: still stopped after 15 minutes'; END IF;
  DELETE FROM public.catalog_fetches;
  INSERT INTO public.catalog_fetches (code, state, tried_at, next_try_at) SELECT '1000000' || i, 'ERROR', clock_timestamp() - i * interval '80 seconds', now() + interval '1 day' FROM generate_series(1, 5) i;
  IF public.catalog_lookup_begin('8900000000036', a)->>'status' <> 'fetch' THEN RAISE EXCEPTION 'FAIL 7: stopped by 5 failures over more than 5 minutes'; END IF;
  ok := ok || '7 stop when failing'::text;

  -- 8 bad input is refused, an item without a name is refused and the claim stays open
  FOREACH q IN ARRAY ARRAY['SELECT public.catalog_lookup_begin(''12345'', gen_random_uuid())', 'SELECT public.catalog_lookup_begin(''8900000000012'', NULL)',
    'SELECT public.catalog_lookup_finish(''8900000000036'', ''MAYBE'', NULL, NULL)', 'SELECT public.catalog_lookup_finish(''8900000000999'', ''MISS'', NULL, NULL)',
    'SELECT public.catalog_lookup_finish(''8900000000036'', ''FOUND'', ''{"source":"OFF_FOOD","name":" ","source_url":"x","licence":"x"}'', NULL)'] LOOP
    BEGIN EXECUTE q; v := 'accepted'; EXCEPTION WHEN OTHERS THEN v := 'refused'; END;
    IF v <> 'refused' THEN RAISE EXCEPTION 'FAIL 8: % accepted', q; END IF;
  END LOOP;
  ok := ok || '8 bad input'::text;

  -- 9 one signature each, fixed search_path, no triggers, outside backups, gone with the shop
  SELECT count(*) INTO n FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ('catalog_lookup_begin', 'catalog_lookup_finish') AND proconfig @> ARRAY['search_path=public'];
  IF n <> 2 OR (SELECT count(*) FROM pg_proc WHERE proname LIKE 'catalog\_lookup\_%') <> 2 THEN RAISE EXCEPTION 'FAIL 9: signatures'; END IF;
  IF EXISTS (SELECT 1 FROM pg_trigger WHERE NOT tgisinternal AND tgrelid::regclass::text LIKE '%catalog\_%') THEN RAISE EXCEPTION 'FAIL 9: a trigger'; END IF;
  IF EXISTS (SELECT 1 FROM public.shop_backup_tables() x WHERE x.table_name LIKE 'catalog\_%') THEN RAISE EXCEPTION 'FAIL 9: in the backup'; END IF;
  IF NOT public.shop_backup_excluded() @> ARRAY['processed_ops', 'till_sales', 'catalog_lookup_usage'] THEN RAISE EXCEPTION 'FAIL 9: excluded list %', public.shop_backup_excluded(); END IF;
  DELETE FROM public.tenants WHERE id = a;
  IF EXISTS (SELECT 1 FROM public.catalog_lookup_usage WHERE tenant_id = a) THEN RAISE EXCEPTION 'FAIL 9: count outlived the shop'; END IF;
  ok := ok || '9 signatures, backup'::text;

  RAISE EXCEPTION 'ALL OK % parts: %', array_length(ok, 1), array_to_string(ok, '; ');
END $t$;
