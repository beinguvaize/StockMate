-- Cost of the plan-lock guard per row (L4). DEV only; always rolls back.
-- Temp tables with and without the guard trigger isolate the trigger cost
-- from the real tables' indexes and other triggers. Best of 5 runs.

DO $p$
DECLARE
  t uuid := gen_random_uuid(); tL uuid := gen_random_uuid(); u uuid := gen_random_uuid();
  tag text := substr(md5(random()::text), 1, 6);
  n int := 20000; t0 timestamptz; rep int;
  b_none numeric := 1e9; b_off numeric := 1e9; b_on numeric := 1e9; b_lk numeric := 1e9; b_sql numeric := 1e9; x numeric;
BEGIN
  INSERT INTO public.tenants (id, name, slug, plan, status, plan_paid_until) VALUES
    (t, 'perf ' || tag, 'perf-' || tag, 'PRO', 'ACTIVE', now() + interval '30 days'),
    (tL, 'perfL ' || tag, 'perfl-' || tag, 'PRO', 'ACTIVE', now() - interval '60 days');
  CREATE TEMP TABLE perf_plain (id text, tenant_id uuid, v int) ON COMMIT DROP;
  CREATE TEMP TABLE perf_guard (id text, tenant_id uuid, v int) ON COMMIT DROP;
  CREATE TRIGGER trg_zy_plan_lock BEFORE INSERT OR UPDATE OR DELETE ON perf_guard
    FOR EACH ROW EXECUTE FUNCTION public._plan_lock_guard();
  PERFORM set_config('request.path', 'sale_items', true);
  PERFORM set_config('request.headers', '{}', true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  FOR rep IN 1..5 LOOP
    TRUNCATE perf_plain, perf_guard;
    t0 := clock_timestamp();
    INSERT INTO perf_plain SELECT g::text, t, g FROM generate_series(1, n) g;
    x := extract(epoch FROM clock_timestamp() - t0) * 1e6 / n; b_none := least(b_none, x);

    UPDATE public._platform_switches SET enabled = false WHERE key = 'plan_ended_lock';
    PERFORM public.plan_lock_cache_clear();
    t0 := clock_timestamp();
    INSERT INTO perf_guard SELECT g::text, t, g FROM generate_series(1, n) g;
    x := extract(epoch FROM clock_timestamp() - t0) * 1e6 / n; b_off := least(b_off, x);

    TRUNCATE perf_guard;
    UPDATE public._platform_switches SET enabled = true WHERE key = 'plan_ended_lock';
    PERFORM public.plan_lock_cache_clear();
    t0 := clock_timestamp();
    INSERT INTO perf_guard SELECT g::text, t, g FROM generate_series(1, n) g;
    x := extract(epoch FROM clock_timestamp() - t0) * 1e6 / n; b_on := least(b_on, x);

    -- no request at all (cron / SQL), switch on
    TRUNCATE perf_guard;
    PERFORM set_config('request.path', '', true);
    t0 := clock_timestamp();
    INSERT INTO perf_guard SELECT g::text, t, g FROM generate_series(1, n) g;
    x := extract(epoch FROM clock_timestamp() - t0) * 1e6 / n; b_sql := least(b_sql, x);
    PERFORM set_config('request.path', 'sale_items', true);

    -- locked shop, every row accepted and flagged (worst case: a direct bulk request)
    TRUNCATE perf_guard;
    PERFORM public.plan_lock_cache_clear();
    t0 := clock_timestamp();
    INSERT INTO perf_guard SELECT g::text, tL, g FROM generate_series(1, 2000) g;
    x := extract(epoch FROM clock_timestamp() - t0) * 1e6 / 2000; b_lk := least(b_lk, x);
    DELETE FROM public.plan_limit_overages WHERE tenant_id = tL;
  END LOOP;
  RAISE EXCEPTION 'PERF (rolled back, best of 5, % rows; per row, microseconds): plain insert %, guard switch off % (+%), guard switch on + not locked % (+%), switch on + no request % (+%), locked shop + flag row % (+%)',
    n, round(b_none, 2), round(b_off, 2), round(b_off - b_none, 2), round(b_on, 2), round(b_on - b_none, 2),
    round(b_sql, 2), round(b_sql - b_none, 2), round(b_lk, 2), round(b_lk - b_none, 2);
END
$p$;
