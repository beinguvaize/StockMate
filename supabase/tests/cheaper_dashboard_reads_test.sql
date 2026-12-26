-- 20270245_cheaper_dashboard_reads. DEV only, after the migration (or in the
-- same rolled-back transaction). ALWAYS raises at the end: nothing is kept.
--   1  get_dashboard_kpis equals its previous body on a shop of 600 products,
--      two stores and 1,500 bills, on six dates and with no date
--   2  _restore_needs_tables = shop_backup_tables() mode RESTORE, same order
--   3  schema_signature_all = schema_signature(), row for row; service_role only
--   4  another shop's owner is still refused
DO $t$
DECLARE
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); o uuid := gen_random_uuid(); ou uuid := gen_random_uuid();
  l1 uuid := gen_random_uuid(); l2 uuid := gen_random_uuid();
  k text := substr(md5(t::text), 1, 8);
  v_def text; v_old text; v_new text; a jsonb; b jsonb; d text; r record; hits text; n int := 0; out text := ''; refused boolean;
BEGIN
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'cheap ' || k, 'cheap-' || k), (o, 'other ' || k, 'cheapo-' || k);
  INSERT INTO public.users (id, name, tenant_id, roles, permissions) VALUES
    (u::text, 'owner', t, ARRAY['OWNER'], '{}'::jsonb), (ou::text, 'other', o, ARRAY['OWNER'], '{}'::jsonb);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (l1, t, 'L1', 'WAREHOUSE'), (l2, t, 'L2', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, stock, "lowStockThreshold", product_type, deleted_at)
    SELECT k || '-P' || i, t, 'P' || i, i % 23, CASE WHEN i % 3 = 0 THEN NULL ELSE i % 17 END,
           (ARRAY['STANDARD', 'RAW', 'SERVICE', ''])[1 + i % 4], CASE WHEN i % 29 = 0 THEN now() END
      FROM generate_series(1, 600) i;
  INSERT INTO public.inventory_balances (tenant_id, product_id, location_id, quantity)
    SELECT t, k || '-P' || i, l1, i % 19 FROM generate_series(1, 600) i WHERE i % 5 <> 0
    UNION ALL SELECT t, k || '-P' || i, l2, i % 7 FROM generate_series(1, 600) i WHERE i % 2 = 0;
  INSERT INTO public.sales (id, tenant_id, date, "totalAmount", "paymentStatus", "paymentMethod", status, items, voided_at, deleted_at)
    SELECT k || '-S' || i, t,
           CASE i % 3 WHEN 0 THEN to_char(date '2026-12-23' - i % 300, 'YYYY-MM-DD')
                      WHEN 1 THEN to_char(timestamp '2026-12-23 19:10' - make_interval(days => i % 300), 'YYYY-MM-DD"T"HH24:MI:SS".000Z"')
                      ELSE to_char(timestamp '2026-12-23 09:10' - make_interval(days => i % 300), 'YYYY-MM-DD HH24:MI:SS') END,
           i, (ARRAY['PAID', 'PENDING', 'REFUNDED'])[1 + i % 3], (ARRAY['CASH', 'UPI', NULL])[1 + i % 3], 'COMPLETED',
           (SELECT jsonb_agg(jsonb_build_object('name', md5(i || '-' || j), 'qty', j)) FROM generate_series(1, 12) j),
           CASE WHEN i % 31 = 0 THEN now() END, CASE WHEN i % 37 = 0 THEN now() END
      FROM generate_series(1, 1500) i;
  INSERT INTO public.expenses (id, tenant_id, date, amount)
    SELECT k || '-E' || i, t, to_char(date '2026-12-23' - i % 60, 'YYYY-MM-DD'), i FROM generate_series(1, 200) i;
  ANALYZE public.sales; ANALYZE public.products; ANALYZE public.inventory_balances;
  PERFORM set_config('app.restoring', '', true);

  -- the previous body, under a name of its own
  v_def := pg_get_functiondef('public.get_dashboard_kpis(uuid, text)'::regprocedure);
  v_old := $old$             (SELECT sum(COALESCE(b.quantity, 0)) FROM public.inventory_balances b
               WHERE b.tenant_id = p_tenant_id AND b.product_id = pr.id) AS bal_qty,
             (SELECT count(*) FROM public.inventory_balances b
               WHERE b.tenant_id = p_tenant_id AND b.product_id = pr.id) AS bal_rows
        FROM public.products pr
$old$;
  v_new := substring(v_def FROM '( {13}bq\.bal_qty,.*?bq ON bq\.product_id = pr\.id\n)');
  IF v_new IS NULL THEN RAISE EXCEPTION 'FAIL 1: the migration is not applied'; END IF;
  v_def := replace(replace(v_def, v_new, v_old), 'FUNCTION public.get_dashboard_kpis(', 'FUNCTION public._kpis_before(');
  EXECUTE v_def;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true),
          set_config('request.jwt.claim.sub', u::text, true);
  FOREACH d IN ARRAY ARRAY['2026-12-23', '2026-12-22', '2026-12-24', '2026-11-05', '2026-03-01', '2020-01-01', ''] LOOP
    EXECUTE 'SELECT public._kpis_before($1, $2)' INTO a USING t, d;
    b := public.get_dashboard_kpis(t, d);
    IF a IS DISTINCT FROM b THEN RAISE EXCEPTION 'FAIL 1: % before % after %', d, a, b; END IF;
    n := n + 1;
  END LOOP;
  b := public.get_dashboard_kpis(t, '2026-12-23');
  IF (b ->> 'today_sales')::numeric <= 0 OR (b ->> 'low_stock_items')::int <= 0 THEN RAISE EXCEPTION 'FAIL 1: nothing to compare: %', b; END IF;
  FOR r IN SELECT * FROM (VALUES ('before', '_kpis_before'), ('after', 'get_dashboard_kpis')) x(w, f) LOOP
    FOR hits IN EXECUTE format('EXPLAIN (ANALYZE, BUFFERS) SELECT public.%I(%L, ''2026-12-23'')', r.f, t) LOOP
      IF hits ~ 'Buffers' OR hits ~ 'Execution' THEN out := out || E'\n  kpis ' || r.w || ':' || hits; END IF;
      EXIT WHEN hits ~ 'Planning:';
    END LOOP;
  END LOOP;

  IF public._restore_needs_tables() IS DISTINCT FROM
     (SELECT array_agg(table_name ORDER BY table_name) FROM public.shop_backup_tables() WHERE mode = 'RESTORE') THEN
    RAISE EXCEPTION 'FAIL 2: the two table lists differ';
  END IF;
  FOR hits IN EXECUTE format('EXPLAIN (ANALYZE, BUFFERS) SELECT public.backup_status(%L)', t) LOOP
    IF hits ~ 'Buffers' OR hits ~ 'Execution' THEN out := out || E'\n  backup_status after:' || hits; END IF;
    EXIT WHEN hits ~ 'Planning:';
  END LOOP;

  IF (SELECT jsonb_agg(jsonb_build_object('entry', s.entry)) FROM public.schema_signature() s) IS DISTINCT FROM public.schema_signature_all() THEN
    RAISE EXCEPTION 'FAIL 3: schema_signature_all differs';
  END IF;
  IF has_function_privilege('authenticated', 'public.schema_signature_all()', 'EXECUTE')
     OR has_function_privilege('anon', 'public.schema_signature_all()', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.schema_signature_all()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._restore_needs_tables()', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL 3: grants';
  END IF;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', ou, 'role', 'authenticated')::text, true),
          set_config('request.jwt.claim.sub', ou::text, true);
  refused := false;
  BEGIN PERFORM public.get_dashboard_kpis(t, NULL); EXCEPTION WHEN OTHERS THEN refused := SQLERRM = 'Access denied'; END;
  IF NOT refused THEN RAISE EXCEPTION 'FAIL 4: another shop read the figures'; END IF;

  RAISE EXCEPTION 'ALL OK: % dates equal, table lists equal, signature equal, grants, other shop refused.%  md5 kpis=% needs=%', n, out,
    (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.get_dashboard_kpis(uuid, text)'::regprocedure),
    (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public._restore_needs_tables()'::regprocedure);
END
$t$;
