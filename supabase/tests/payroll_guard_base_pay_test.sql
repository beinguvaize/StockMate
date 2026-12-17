-- ==============================================================
-- Repeat guard counts a line whose pay was all deducted (20270231)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: nothing persists. DEV only.
-- Needs 20270224 + 20270231. Before 20270231 it fails at 2 (saved).
--   1  one function, the new test in the repeat check, signature/grants kept
--   2  earlier line basePay 9000, all deducted (netPay 0, earnedNet 0):
--      an unseen overlapping run is refused PT409, nothing written
--   3  the same run with the earlier run seen: saves; stored line = sent
--      figures (amounts untouched)
--   4  an older client (no seen_run_ids): never refused
--   5  a line at 0 throughout (basePay 0) still does not block
--   6  earnedNet 0 but netPay > 0 in a hand-made legacy line: blocks
--   7  the NEW line all deducted (basePay > 0, netPay 0) overlapping an
--      unseen run: refused PT409; seen: saves; basePay 0 new line: saves
CREATE OR REPLACE FUNCTION pg_temp.try(p_sql text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE m text; h text; c text;
BEGIN
  EXECUTE p_sql;
  RETURN 'OK';
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS m = MESSAGE_TEXT, h = PG_EXCEPTION_HINT, c = RETURNED_SQLSTATE;
  RETURN c || '|' || COALESCE(h, '') || '|' || m;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want; END IF;
END $$;

-- run a pay run; 'OK' or the refusal
CREATE OR REPLACE FUNCTION pg_temp.pay(t uuid, p_id text, p_period text, p_items jsonb, p_opts jsonb DEFAULT '{}'::jsonb) RETURNS text
LANGUAGE sql AS $$
  SELECT pg_temp.try(format('SELECT public.process_payroll_run(%L::uuid, %L, %L, %L, %L::jsonb, NULL, %L::jsonb)',
                            t, p_id, p_period, 'CASH', p_items, p_opts))
$$;

CREATE OR REPLACE FUNCTION pg_temp.line(p_emp text, p_name text, p_net numeric, p_already numeric DEFAULT 0) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT jsonb_build_object('employeeId', p_emp, 'employeeName', p_name, 'basePay', p_net + p_already,
                            'netPay', p_net, 'alreadyPaid', p_already)
$$;


DO $t$
DECLARE
  k   text := substr(md5(random()::text), 1, 8);
  t   uuid := gen_random_uuid();
  u   uuid := gen_random_uuid();
  ea  text; eb text; ec text;
  src text; s text; n int; ok text[] := '{}';
  eaten jsonb;
BEGIN
  ea := 'emp-a-' || k; eb := 'emp-b-' || k; ec := 'emp-c-' || k;

  -- 1
  SELECT prosrc INTO src FROM pg_proc WHERE oid = 'public.process_payroll_run'::regproc;
  IF position('20270231' IN src) = 0 OR position('20270224' IN src) = 0 THEN RAISE EXCEPTION 'FAIL 1: not applied'; END IF;
  PERFORM pg_temp.eqt('1 one', (SELECT count(*)::text FROM pg_proc WHERE proname = 'process_payroll_run' AND pronamespace = 'public'::regnamespace), '1');
  PERFORM pg_temp.eqt('1 grants/definer/config', (SELECT proacl::text || prosecdef::text || provolatile::text || proconfig::text FROM pg_proc WHERE oid = 'public.process_payroll_run'::regproc),
                      '{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}truev{search_path=public}');
  ok := ok || format('1: one function, grants kept (md5 %s)', md5(src));

  INSERT INTO public.tenants (id, name, slug, plan, status) VALUES (t, 'payroll guard test ' || k, 'payroll-guard-test-' || k, 'PRO', 'ACTIVE');
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'pg owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);

  -- 2: 1-15 Nov, basePay 9000, everything deducted
  eaten := jsonb_build_object('employeeId', ea, 'employeeName', 'Akbar', 'basePay', 9000, 'netPay', 0, 'alreadyPaid', 0,
                              'deductions', 9000);
  s := pg_temp.pay(t, 'G1-' || k, '2026-11-01/2026-11-15', jsonb_build_array(eaten), '{"seen_run_ids": []}');
  PERFORM pg_temp.eqt('2 setup', s, 'OK');
  PERFORM pg_temp.eqt('2 stored', (SELECT format('%s %s %s', coalesce(e ->> 'earnedNet', 'none'), e ->> 'netPay', e ->> 'basePay') FROM public.payroll r,
      jsonb_array_elements(r.items) e WHERE r.id = 'G1-' || k), 'none 0 9000');
  n := (SELECT count(*) FROM public.payroll WHERE tenant_id = t) + (SELECT count(*) FROM public.expenses WHERE tenant_id = t);
  s := pg_temp.pay(t, 'G2-' || k, '2026-11', jsonb_build_array(pg_temp.line(ea, 'Akbar', 18000)), '{"seen_run_ids": []}');
  PERFORM pg_temp.eqt('2 refused', s, 'PT409|The figures have been worked out again with that run counted. Check them, then pay what is still owed.|'
          || 'Akbar already has pay saved for some of these dates, in a run saved after these figures were worked out. Nothing was paid.');
  PERFORM pg_temp.eqt('2 nothing written', ((SELECT count(*) FROM public.payroll WHERE tenant_id = t) + (SELECT count(*) FROM public.expenses WHERE tenant_id = t))::text, n::text);
  ok := ok || '2: earlier line basePay 9000 all deducted blocks an unseen overlapping run (PT409), nothing written'::text;

  -- 3
  s := pg_temp.pay(t, 'G2-' || k, '2026-11', jsonb_build_array(pg_temp.line(ea, 'Akbar', 9000, 9000)),
                   jsonb_build_object('seen_run_ids', jsonb_build_array('G1-' || k)));
  PERFORM pg_temp.eqt('3 seen saves', s, 'OK');
  PERFORM pg_temp.eqt('3 amounts', (SELECT format('%s %s %s', e ->> 'basePay', e ->> 'netPay', e ->> 'alreadyPaid') FROM public.payroll r,
      jsonb_array_elements(r.items) e WHERE r.id = 'G2-' || k), '18000 9000 9000');
  ok := ok || '3: seen: saves, line stored with the figures sent'::text;

  -- 4
  s := pg_temp.pay(t, 'G3-' || k, '2026-11', jsonb_build_array(pg_temp.line(ea, 'Akbar', 100)), '{}');
  PERFORM pg_temp.eqt('4 old client', s, 'OK');
  ok := ok || '4: no seen_run_ids (older client): never refused'::text;

  -- 5
  s := pg_temp.pay(t, 'G4-' || k, '2027-01', jsonb_build_array(pg_temp.line(ec, 'Chandu', 0), pg_temp.line(eb, 'Ravi', 100)), '{"seen_run_ids": []}');
  PERFORM pg_temp.eqt('5 setup', s, 'OK');
  s := pg_temp.pay(t, 'G5-' || k, '2027-01-05/2027-01-10', jsonb_build_array(pg_temp.line(ec, 'Chandu', 1500)), '{"seen_run_ids": []}');
  PERFORM pg_temp.eqt('5 zero line', s, 'OK');
  ok := ok || '5: a line at 0 throughout (basePay 0) does not block'::text;

  -- 6: legacy line stored directly: earnedNet 0, netPay 50 (no basePay)
  INSERT INTO public.payroll (id, tenant_id, period, items)
  SELECT 'G6-' || k, t, '2027-03', jsonb_build_array(jsonb_build_object('employeeId', eb, 'earnedNet', 0, 'netPay', 50));
  s := pg_temp.pay(t, 'G7-' || k, '2027-03-01/2027-03-05', jsonb_build_array(pg_temp.line(eb, 'Ravi', 100)), '{"seen_run_ids": []}');
  PERFORM pg_temp.eqt('6 legacy netPay>0', split_part(s, '|', 1), 'PT409');
  ok := ok || '6: a legacy line with earnedNet 0 but netPay 50 blocks (was skipped by coalesce)'::text;

  -- 7
  s := pg_temp.pay(t, 'G8-' || k, '2027-04', jsonb_build_array(pg_temp.line(ec, 'Chandu', 5000)), '{"seen_run_ids": []}');
  PERFORM pg_temp.eqt('7 setup', s, 'OK');
  n := (SELECT count(*) FROM public.payroll WHERE tenant_id = t) + (SELECT count(*) FROM public.expenses WHERE tenant_id = t);
  s := pg_temp.pay(t, 'G9-' || k, '2027-04-01/2027-04-10',
                   jsonb_build_array(jsonb_build_object('employeeId', ec, 'employeeName', 'Chandu', 'basePay', 3000, 'netPay', 0,
                                                        'alreadyPaid', 0, 'deductions', 3000)), '{"seen_run_ids": []}');
  PERFORM pg_temp.eqt('7 new line all deducted, unseen', s, 'PT409|The figures have been worked out again with that run counted. Check them, then pay what is still owed.|'
          || 'Chandu already has pay saved for some of these dates, in a run saved after these figures were worked out. Nothing was paid.');
  PERFORM pg_temp.eqt('7 nothing written', ((SELECT count(*) FROM public.payroll WHERE tenant_id = t) + (SELECT count(*) FROM public.expenses WHERE tenant_id = t))::text, n::text);
  s := pg_temp.pay(t, 'G9-' || k, '2027-04-01/2027-04-10',
                   jsonb_build_array(jsonb_build_object('employeeId', ec, 'employeeName', 'Chandu', 'basePay', 3000, 'netPay', 0,
                                                        'alreadyPaid', 0, 'deductions', 3000)), jsonb_build_object('seen_run_ids', jsonb_build_array('G8-' || k)));
  PERFORM pg_temp.eqt('7 seen', s, 'OK');
  s := pg_temp.pay(t, 'G10-' || k, '2027-04-01/2027-04-10', jsonb_build_array(pg_temp.line(ec, 'Chandu', 0)), '{"seen_run_ids": []}');
  PERFORM pg_temp.eqt('7 basePay 0 new line', s, 'OK');
  ok := ok || '7: new line all deducted (basePay 3000, netPay 0) over an unseen run: PT409, nothing written; seen: saves; basePay 0: saves'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END
$t$;
