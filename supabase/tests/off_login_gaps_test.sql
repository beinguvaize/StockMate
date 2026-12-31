-- ==============================================================
-- Off and removed logins: making a GST invoice, asking for an IRN (20270248)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'), so
-- nothing persists. Throwaway shop, fresh ids.
--   g1 an active owner makes the invoice and asks for the IRN
--   g2 off owner, removed owner, off staff: both refused, nothing written
--   g3 someone else's id: access denied, as before
--   g4 an active platform admin acts for a user; switched off: denied
--   g5 users.status: ACTIVE, INACTIVE and NULL only
--   g6 one version of each function, same settings, signed-in and service only
DO $t$
DECLARE
  k text := 'OG' || substr(md5(clock_timestamp()::text || random()::text), 1, 8);
  ta uuid := gen_random_uuid(); tb uuid := gen_random_uuid();
  o1 uuid := gen_random_uuid(); o2 uuid := gen_random_uuid(); o3 uuid := gen_random_uuid();
  s1 uuid := gen_random_uuid(); ga uuid := gen_random_uuid();
  x uuid; v text; j jsonb; inv text; msg text; n int; ok text[] := '{}';
BEGIN
  INSERT INTO public.tenants (id, name, slug, plan, plan_paid_until) VALUES
    (ta, 'Off gaps ' || k, lower('off-gaps-' || k), 'ENTERPRISE', now() + interval '30 days'),
    (tb, 'Off gaps b ' || k, lower('off-gaps-b-' || k), 'ENTERPRISE', now() + interval '30 days');
  INSERT INTO public.users (id, name, tenant_id, roles, status, deleted_at) VALUES
    (o1::text, 'owner', ta, ARRAY['OWNER'], 'ACTIVE', NULL),
    (o2::text, 'owner off', ta, ARRAY['OWNER'], 'INACTIVE', NULL),
    (o3::text, 'owner removed', ta, ARRAY['OWNER'], 'ACTIVE', now()),
    (s1::text, 'staff off', ta, ARRAY['STAFF'], 'INACTIVE', NULL),
    (ga::text, 'admin', tb, ARRAY['GLOBAL_ADMIN'], 'ACTIVE', NULL);
  INSERT INTO public.sales (id, tenant_id, date, "totalAmount", subtotal, tax, "paidAmount", "paymentMethod", "paymentStatus", items) VALUES
    (k || '-1', ta, '2026-12-01', 118, 100, 18, 118, 'CASH', 'PAID', '[]'),
    (k || '-2', ta, '2026-12-01', 236, 200, 36, 236, 'CASH', 'PAID', '[]'),
    (k || '-3', ta, '2026-12-01', 354, 300, 54, 354, 'CASH', 'PAID', '[]');

  -- g1
  PERFORM set_config('request.jwt.claims', json_build_object('sub', o1, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', o1::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  j := public.convert_sale_to_invoice(p_sale_id => k || '-1', p_user_id => o1, p_gstin => '32ABCDE1234F1Z5');
  inv := j->>'id';
  j := public.enqueue_irn_request(inv, o1);
  EXECUTE 'RESET ROLE';
  IF inv IS NULL OR j->>'status' <> 'PENDING' THEN RAISE EXCEPTION 'FAIL g1: % %', inv, j; END IF;
  DELETE FROM public.e_invoice_irn WHERE invoice_id = inv;
  ok := ok || 'g1 active owner'::text;

  -- g2
  FOREACH x IN ARRAY ARRAY[o2, o3, s1] LOOP
    PERFORM set_config('request.jwt.claims', json_build_object('sub', x, 'role', 'authenticated')::text, true);
    PERFORM set_config('request.jwt.claim.sub', x::text, true);
    EXECUTE 'SET LOCAL ROLE authenticated';
    msg := NULL;
    BEGIN PERFORM public.convert_sale_to_invoice(p_sale_id => k || '-2', p_user_id => x, p_gstin => '32ABCDE1234F1Z5');
    EXCEPTION WHEN OTHERS THEN msg := SQLERRM; END;
    IF msg IS DISTINCT FROM 'User has no tenant assignment' THEN RAISE EXCEPTION 'FAIL g2: off login made an invoice (%)', msg; END IF;
    msg := NULL;
    BEGIN PERFORM public.enqueue_irn_request(inv, x);
    EXCEPTION WHEN OTHERS THEN msg := SQLERRM; END;
    IF msg IS DISTINCT FROM 'User has no tenant' THEN RAISE EXCEPTION 'FAIL g2: off login asked for an IRN (%)', msg; END IF;
    EXECUTE 'RESET ROLE';
  END LOOP;
  SELECT (SELECT count(*) FROM public.sales WHERE id = k || '-2' AND invoice_id IS NOT NULL)
       + (SELECT count(*) FROM public.e_invoice_irn WHERE invoice_id = inv) INTO n;
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL g2: % rows written', n; END IF;
  ok := ok || 'g2 off and removed logins refused'::text;

  -- g3: a removed login, and an active one, naming another user
  FOREACH x IN ARRAY ARRAY[o1, o3] LOOP
    PERFORM set_config('request.jwt.claims', json_build_object('sub', x, 'role', 'authenticated')::text, true);
    PERFORM set_config('request.jwt.claim.sub', x::text, true);
    msg := NULL;
    BEGIN PERFORM public.convert_sale_to_invoice(p_sale_id => k || '-2', p_user_id => ga, p_gstin => '32ABCDE1234F1Z5');
    EXCEPTION WHEN insufficient_privilege THEN msg := SQLERRM; END;
    IF msg IS DISTINCT FROM 'Access denied' THEN RAISE EXCEPTION 'FAIL g3: %', msg; END IF;
  END LOOP;
  ok := ok || 'g3 another user''s id denied'::text;

  -- g4
  PERFORM set_config('request.jwt.claims', json_build_object('sub', ga, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', ga::text, true);
  j := public.convert_sale_to_invoice(p_sale_id => k || '-3', p_user_id => o1, p_gstin => '32ABCDE1234F1Z5');
  IF (SELECT tenant_id FROM public.invoices WHERE id = j->>'id') IS DISTINCT FROM ta THEN RAISE EXCEPTION 'FAIL g4: admin for a user: %', j; END IF;
  UPDATE public.users SET status = 'INACTIVE' WHERE id = ga::text;
  msg := NULL;
  BEGIN PERFORM public.enqueue_irn_request(inv, o1);
  EXCEPTION WHEN insufficient_privilege THEN msg := SQLERRM; END;
  IF msg IS DISTINCT FROM 'Access denied' THEN RAISE EXCEPTION 'FAIL g4: off admin: %', msg; END IF;
  ok := ok || 'g4 platform admin'::text;

  -- g5
  PERFORM set_config('request.jwt.claims', '', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  FOREACH v IN ARRAY ARRAY['SUSPENDED', 'inactive', ' INACTIVE', ''] LOOP
    msg := NULL;
    BEGIN UPDATE public.users SET status = v WHERE id = s1::text;
    EXCEPTION WHEN check_violation THEN msg := SQLERRM; END;
    IF msg IS NULL THEN RAISE EXCEPTION 'FAIL g5: status "%" was stored', v; END IF;
  END LOOP;
  UPDATE public.users SET status = NULL WHERE id = s1::text;
  UPDATE public.users SET status = 'ACTIVE' WHERE id = s1::text;
  UPDATE public.users SET status = 'INACTIVE' WHERE id = s1::text;
  ok := ok || 'g5 status values'::text;

  -- g6
  SELECT count(*) INTO n FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname IN ('convert_sale_to_invoice', 'enqueue_irn_request')
     AND p.prosecdef AND p.provolatile = 'v' AND p.proconfig = ARRAY['search_path=public']
     AND has_function_privilege('authenticated', p.oid, 'EXECUTE') AND has_function_privilege('service_role', p.oid, 'EXECUTE')
     AND NOT has_function_privilege('anon', p.oid, 'EXECUTE');
  IF n <> 2 OR (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
                 AND proname IN ('convert_sale_to_invoice', 'enqueue_irn_request')) <> 2 THEN
    RAISE EXCEPTION 'FAIL g6: settings, grants or a second version (%)', n;
  END IF;
  ok := ok || 'g6 settings and grants'::text;

  RAISE EXCEPTION 'ALL OK: %', array_to_string(ok, '; ');
END $t$;
