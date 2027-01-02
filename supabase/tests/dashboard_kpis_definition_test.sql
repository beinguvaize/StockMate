-- get_dashboard_kpis: one definition per figure (20261230_dashboard_kpis_one_definition)
--
-- Run against DEV. The whole block ALWAYS raises at the end, so every row it
-- seeds (a throwaway tenant and its sales, expenses, purchases, products,
-- balances and routes) is rolled back. The verdict is the exception text:
--   PASS: ...           every check held
--   FAIL: <check> ...   the first check that did not
--
-- The expected numbers are worked out by hand from the rows below with the
-- web's own rules (reportUtils.isCountableSale, dashboardFigures.ymdOf in the
-- shop's timezone, stockLevels.needsRestock / isLowStock on the Dashboard's
-- quantity, vehiclesView.activeRoutesOf). src/lib/dashboardKpiDefinition.test.js
-- runs those web functions over the same rows and asserts the same numbers.

DO $test$
DECLARE
  t   uuid := gen_random_uuid();
  u   uuid := gen_random_uuid();
  l1  uuid := gen_random_uuid();
  l2  uuid := gen_random_uuid();
  d   text := '2026-12-30';
  k   jsonb;
  tz  text;
  fail text := NULL;
  chk record;
BEGIN
  -- Throwaway shop. Guarded shop-table triggers (ledger posting etc.) stand
  -- aside, as during a restore: this is figures-only data.
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'KPI definition test', 'kpi-def-' || substr(t::text, 1, 8));
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES
    (l1, t, 'L1', 'WAREHOUSE'), (l2, t, 'L2', 'WAREHOUSE');

  -- Sales. Counted: S1, S7, S8, S11, S12 = 100 + 10 + 20 + 5 + 7 = 142.
  INSERT INTO public.sales (id, tenant_id, date, "totalAmount", "paymentStatus", "paymentMethod", status, voided_at, deleted_at) VALUES
    ('KT-S1',  t, d,                           100,   'PAID',     'CASH',   'COMPLETED', NULL,  NULL),
    ('KT-S2',  t, d,                           1000,  'PAID',     'CASH',   'COMPLETED', now(), NULL),   -- voided
    ('KT-S3',  t, d,                           2000,  'PAID',     'CASH',   'COMPLETED', NULL,  now()),  -- deleted
    ('KT-S4',  t, d,                           4000,  'PAID',     'CASH',   'CANCELLED', NULL,  NULL),   -- cancelled
    ('KT-S5',  t, d,                           8000,  'refunded', 'CASH',   'COMPLETED', NULL,  NULL),   -- refunded (any case)
    ('KT-S6',  t, d,                           16000, 'PAID',     'CASH',   'FAILED',    NULL,  NULL),   -- failed
    ('KT-S7',  t, '2026-12-29T19:00:00.000Z',  10,    'PENDING',  'CREDIT', 'COMPLETED', NULL,  NULL),   -- 00:30 IST on the 30th
    ('KT-S8',  t, '2026-12-30T18:00:00.000Z',  20,    'PENDING',  'CREDIT', 'COMPLETED', NULL,  NULL),   -- 23:30 IST on the 30th
    ('KT-S9',  t, '2026-12-30T18:31:00.000Z',  40000, 'PAID',     'CASH',   'COMPLETED', NULL,  NULL),   -- 00:01 IST on the 31st
    ('KT-S10', t, '2026-12-29',                80000, 'PAID',     'CASH',   'COMPLETED', NULL,  NULL),   -- yesterday
    ('KT-S11', t, '2026-12-30T10:00:00+05:30', 5,     'PENDING',  'UPI',    'COMPLETED', NULL,  NULL),
    ('KT-S12', t, '2026-12-30 09:00:00',       7,     'PENDING',  'UPI',    'COMPLETED', NULL,  NULL);  -- no zone: shop clock

  -- Expenses. Counted: E1 + E3 = 33.
  INSERT INTO public.expenses (id, tenant_id, date, amount, deleted_at) VALUES
    ('KT-E1', t, d,                          30,   NULL),
    ('KT-E2', t, d,                          300,  now()),                                           -- deleted
    ('KT-E3', t, '2026-12-29T19:00:00.000Z', 3,    NULL),                                            -- 00:30 IST
    ('KT-E4', t, '2026-12-29',               3000, NULL);                                            -- yesterday

  -- Purchases. Counted: P1 + P3 = 55 (a cancelled bill is still in the
  -- Purchases list the Dashboard sums; only deleted rows are left out).
  INSERT INTO public.purchases (id, tenant_id, date, total_amount, status, deleted_at) VALUES
    ('KT-P1', t, d, 50,  'RECEIVED',  NULL),
    ('KT-P2', t, d, 500, 'RECEIVED',  now()),                                                        -- deleted
    ('KT-P3', t, d, 5,   'CANCELLED', NULL);

  -- Products. total_products (not deleted) = 9.
  -- low_stock_items (needsRestock on the Dashboard quantity) = A, B, C, I = 4.
  -- low_stock_on_shelf (isLowStock on products.stock) = A, D, I = 3.
  INSERT INTO public.products (id, tenant_id, name, product_type, stock, "lowStockThreshold", min_stock, deleted_at) VALUES
    ('KT-A', t, 'A', 'STANDARD', 5,  NULL, NULL, NULL),   -- no level: 10; 5 <= 10
    ('KT-B', t, 'B', 'STANDARD', 0,  3,    NULL, NULL),   -- out of stock: restock yes, on shelf no
    ('KT-C', t, 'C', 'STANDARD', 50, 20,   NULL, NULL),   -- balances 8 + 7 = 15 <= 20
    ('KT-D', t, 'D', 'STANDARD', 2,  5,    NULL, NULL),   -- balances 30 + 0 = 30 > 5; own stock 2 on shelf
    ('KT-E', t, 'E', 'SERVICE',  0,  NULL, NULL, NULL),   -- service: never
    ('KT-F', t, 'F', 'RAW',      1,  NULL, NULL, NULL),   -- raw: never
    ('KT-G', t, 'G', 'STANDARD', 1,  NULL, NULL, now()),  -- deleted
    ('KT-H', t, 'H', '',         11, NULL, NULL, NULL),   -- blank type = STANDARD; 11 > 10
    ('KT-I', t, 'I', 'STANDARD', 12, NULL, 12,   NULL),   -- min_stock 12; 12 <= 12
    ('KT-J', t, 'J', 'STANDARD', 10, 4,    50,   NULL);   -- lowStockThreshold wins: 10 > 4
  INSERT INTO public.inventory_balances (tenant_id, product_id, location_id, quantity) VALUES
    (t, 'KT-C', l1, 8), (t, 'KT-C', l2, 7),
    (t, 'KT-D', l1, 30), (t, 'KT-D', l2, 0);

  -- Routes. Running (ACTIVE / IN_TRANSIT, not deleted) = 2.
  INSERT INTO public.routes (id, tenant_id, status, date, deleted_at) VALUES
    ('KT-R1', t, 'ACTIVE',     d, NULL),
    ('KT-R2', t, 'IN_TRANSIT', d, NULL),
    ('KT-R3', t, 'COMPLETED',  d, NULL),
    ('KT-R4', t, 'ACTIVE',     d, now());

  -- Sign in as this shop's owner: the function answers members only.
  INSERT INTO public.users (id, name, tenant_id, roles, permissions) VALUES (u::text, 'KPI owner', t, ARRAY['OWNER'], '{}'::jsonb);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true),
          set_config('request.jwt.claim.sub', u::text, true);

  -- The figures must not depend on the session's time zone.
  FOREACH tz IN ARRAY ARRAY['UTC', 'Asia/Kolkata', 'America/Los_Angeles'] LOOP
    PERFORM set_config('TimeZone', tz, true);
    k := public.get_dashboard_kpis(t, d);
    FOR chk IN SELECT * FROM (VALUES
      ('today_sales',          142::numeric),
      ('today_expenses',       33),
      ('today_purchases',      55),
      ('total_products',       9),
      ('low_stock_items',      4),
      ('low_stock_on_shelf',   3),
      ('active_trips',         2),
      ('current_cash_balance', 67),     -- PAID cash sales counted today (S1 = 100) - expenses 33
      ('outstanding_collections', 0)
    ) v(key, want) LOOP
      IF (k ->> chk.key) IS NULL OR (k ->> chk.key)::numeric <> chk.want THEN
        fail := COALESCE(fail, format('%s under TimeZone=%s: got %s, want %s', chk.key, tz, k ->> chk.key, chk.want));
      END IF;
    END LOOP;
  END LOOP;

  -- The day before and after: S10 / E4 alone yesterday, S9 alone tomorrow.
  k := public.get_dashboard_kpis(t, '2026-12-29');
  IF (k ->> 'today_sales')::numeric <> 80000 THEN fail := COALESCE(fail, format('yesterday today_sales got %s, want 80000', k ->> 'today_sales')); END IF;
  IF (k ->> 'today_expenses')::numeric <> 3000 THEN fail := COALESCE(fail, format('yesterday today_expenses got %s, want 3000', k ->> 'today_expenses')); END IF;
  k := public.get_dashboard_kpis(t, '2026-12-31');
  IF (k ->> 'today_sales')::numeric <> 40000 THEN fail := COALESCE(fail, format('tomorrow today_sales got %s, want 40000', k ->> 'today_sales')); END IF;

  -- Every key the app reads is still there.
  IF NOT (k ?& ARRAY['today_sales','today_expenses','today_purchases','outstanding_collections',
                     'total_products','low_stock_items','active_trips','current_cash_balance']) THEN
    fail := COALESCE(fail, 'a returned key went missing');
  END IF;

  -- Signature, settings and grants exactly as before.
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'get_dashboard_kpis') <> 1 THEN
    fail := COALESCE(fail, 'more than one get_dashboard_kpis overload');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p
     WHERE p.oid = 'public.get_dashboard_kpis(uuid,text)'::regprocedure
       AND p.provolatile = 'v' AND p.prosecdef AND p.proconfig = ARRAY['search_path=public']   -- since 20270205
       AND pg_get_function_result(p.oid) = 'jsonb'
       AND pg_get_function_arguments(p.oid) = 'p_tenant_id uuid, p_date text DEFAULT NULL::text'
       AND p.proacl::text = '{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}'
  ) THEN
    fail := COALESCE(fail, 'signature, volatility, security or grants changed');
  END IF;

  IF fail IS NULL THEN
    RAISE EXCEPTION 'PASS: get_dashboard_kpis one definition (sales 142, expenses 33, purchases 55, products 9, low stock 4, on shelf 3, active trips 2, cash 67; same under UTC, Asia/Kolkata, America/Los_Angeles; grants and signature unchanged)';
  ELSE
    RAISE EXCEPTION 'FAIL: %', fail;
  END IF;
END
$test$;
