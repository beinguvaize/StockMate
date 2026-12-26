-- ==============================================================
-- Pay runs save one at a time; a repeat is refused (20270224)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'), so
-- nothing persists. Builds its own throwaway shop (fresh ids every run).
-- Run on DEV:  supabase db query --linked -f supabase/tests/payroll_run_one_at_a_time_test.sql
-- Two sessions at once: bash supabase/tests/payroll_run_one_at_a_time_concurrent.sh
--
--   1  the lock and the repeat check are in the body, in order; helpers
--      are not callable by clients; signature, grants, definer kept
--   2  helpers: month, range, reversed range, unreadable
--   3  a first monthly run for A (Nov, net 9500) saves
--   4  the proven case: a second monthly run, other id, net 8000 with
--      alreadyPaid 1500, whose seen list does NOT hold the first run:
--      refused PT409, exact words and hint, nothing written
--   5  the same run with the first run in its seen list: saves
--   6  an old client (no seen_run_ids at all): never refused, even for an
--      unseen overlapping repeat (lock only, as before 20270224)
--   7  another person (B) for the same dates, unseen run: saves
--   8  A for the next month: saves (no overlap)
--   9  the first run's id sent again: replayed, not refused
--  10  a run that had the person at 0 does not block
--  11  a deleted run does not block
--  12  a legacy row with an unreadable period: blocks while unseen, does
--      not block once it is in the seen list (an unreadable p_period is
--      refused by the function before the check, 22023)
--  13  daily runs every 2-3 days, each seeing all earlier runs: all save
--  14  pay-one (a run of one line) after a run it did not see: refused;
--      after costing again (seen): saves
--  15  run ids match EXACTLY, letter case included: an id in seen_run_ids
--      that differs only in case from the stored id does not count as seen
--      (refused, never silently passed); the exact id saves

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
  src text;
  s   text;
  n   int;
  ok  text[] := '{}';
  refusal text;
  i   int;
BEGIN
  ea := 'emp-a-' || k; eb := 'emp-b-' || k; ec := 'emp-c-' || k;

  -- 1
  SELECT prosrc INTO src FROM pg_proc WHERE oid = 'public.process_payroll_run'::regproc;
  IF position('pg_advisory_xact_lock(hashtextextended(''payroll_run:''' IN src) = 0 THEN RAISE EXCEPTION 'FAIL 1: no lock'; END IF;
  IF NOT (position('_payroll_run_guard(p_tenant_id)' IN src) < position('pg_advisory_xact_lock' IN src)
          AND position('pg_advisory_xact_lock' IN src) < position('WHERE id = p_run_id' IN src)
          AND position('WHERE id = p_run_id' IN src) < position('seen_run_ids' IN src)
          AND position('seen_run_ids' IN src) < position('INSERT INTO public.payroll (' IN src)) THEN
    RAISE EXCEPTION 'FAIL 1: guard, lock, replay check, repeat check, insert out of order';
  END IF;
  PERFORM pg_temp.eqt('1 one process_payroll_run', (SELECT count(*)::text FROM pg_proc WHERE proname = 'process_payroll_run' AND pronamespace = 'public'::regnamespace), '1');
  PERFORM pg_temp.eqt('1 signature', (SELECT oid::regprocedure::text FROM pg_proc WHERE proname = 'process_payroll_run' AND pronamespace = 'public'::regnamespace),
                      'process_payroll_run(uuid,text,text,text,jsonb,text,jsonb)');
  PERFORM pg_temp.eqt('1 grants/definer/config', (SELECT proacl::text || prosecdef::text || provolatile::text || proconfig::text FROM pg_proc WHERE oid = 'public.process_payroll_run'::regproc),
                      '{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}truev{search_path=public}');
  IF has_function_privilege('authenticated', 'public._payroll_period_window(text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._payroll_num(jsonb)', 'EXECUTE')
     OR has_function_privilege('anon', 'public._payroll_period_window(text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL 1: helpers callable by clients';
  END IF;
  ok := ok || format('1: lock -> replay -> repeat check -> insert; one signature; grants kept (md5 %s)', md5(src));

  -- 2
  PERFORM pg_temp.eqt('2 month', public._payroll_period_window('2028-02')::text, '[2028-02-01,2028-03-01)');
  PERFORM pg_temp.eqt('2 range', public._payroll_period_window('2026-11-10/2026-11-20')::text, '[2026-11-10,2026-11-21)');
  PERFORM pg_temp.eqt('2 reversed', public._payroll_period_window('2026-11-20/2026-11-10')::text, '[2026-11-10,2026-11-21)');
  PERFORM pg_temp.eqt('2 bad month', public._payroll_period_window('2026-13')::text, NULL);
  PERFORM pg_temp.eqt('2 bad day', public._payroll_period_window('2026-02-31/2026-03-02')::text, NULL);
  PERFORM pg_temp.eqt('2 junk', public._payroll_period_window('Nov 2026')::text, NULL);
  PERFORM pg_temp.eqt('2 num', public._payroll_num('"12.5"')::text || '|' || public._payroll_num('7')::text || '|' || public._payroll_num('null')::text || '|' || public._payroll_num(NULL)::text,
                      '12.5|7|0|0');
  ok := ok || '2: periods read like payrollPeriods.parsePeriod (unreadable = NULL)'::text;

  -- shop, owner, signed in
  INSERT INTO public.tenants (id, name, slug, plan, status) VALUES (t, 'payroll lock test ' || k, 'payroll-lock-test-' || k, 'PRO', 'ACTIVE');
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'pl owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);

  -- 3
  s := pg_temp.pay(t, 'R1-' || k, '2026-11', jsonb_build_array(pg_temp.line(ea, 'Akbar', 9500)), '{"seen_run_ids": []}');
  PERFORM pg_temp.eqt('3 first run', s, 'OK');
  ok := ok || '3: first run saves'::text;

  -- 4: the Tester's case: costed before R1 was saved, a line already netted off something else
  n := (SELECT count(*) FROM public.payroll WHERE tenant_id = t) + (SELECT count(*) FROM public.expenses WHERE tenant_id = t);
  s := pg_temp.pay(t, 'R2-' || k, '2026-11', jsonb_build_array(pg_temp.line(ea, 'Akbar', 8000, 1500), pg_temp.line(eb, 'Ravi', 0)),
                   '{"seen_run_ids": ["some-other-run"]}');
  refusal := 'PT409|The figures have been worked out again with that run counted. Check them, then pay what is still owed.|'
          || 'Akbar already has pay saved for some of these dates, in a run saved after these figures were worked out. Nothing was paid.';
  PERFORM pg_temp.eqt('4 refused', s, refusal);
  PERFORM pg_temp.eqt('4 nothing written', ((SELECT count(*) FROM public.payroll WHERE tenant_id = t) + (SELECT count(*) FROM public.expenses WHERE tenant_id = t))::text, n::text);
  ok := ok || '4: a run that did not see R1 is refused even with alreadyPaid > 0 (PT409), nothing written'::text;

  -- 5
  s := pg_temp.pay(t, 'R2-' || k, '2026-11', jsonb_build_array(pg_temp.line(ea, 'Akbar', 500, 9500)),
                   jsonb_build_object('seen_run_ids', jsonb_build_array('R1-' || k)));
  PERFORM pg_temp.eqt('5 seen', s, 'OK');
  ok := ok || '5: the same dates with R1 in the seen list save'::text;

  -- 6
  s := pg_temp.pay(t, 'R3-' || k, '2026-11-10/2026-11-20', jsonb_build_array(pg_temp.line(ea, 'Akbar', 3000)));
  PERFORM pg_temp.eqt('6 old client', s, 'OK');
  ok := ok || '6: an old client without seen_run_ids is never refused'::text;

  -- 7
  s := pg_temp.pay(t, 'R4-' || k, '2026-11-10/2026-11-20', jsonb_build_array(pg_temp.line(eb, 'Ravi', 2000)), '{"seen_run_ids": []}');
  PERFORM pg_temp.eqt('7 other person', s, 'OK');
  ok := ok || '7: another person for the same dates saves'::text;

  -- 8
  s := pg_temp.pay(t, 'R5-' || k, '2026-12', jsonb_build_array(pg_temp.line(ea, 'Akbar', 9000)), '{"seen_run_ids": []}');
  PERFORM pg_temp.eqt('8 no overlap', s, 'OK');
  ok := ok || '8: the next month saves'::text;

  -- 9
  s := pg_temp.pay(t, 'R1-' || k, '2026-11', jsonb_build_array(pg_temp.line(ea, 'Akbar', 9500)), '{"seen_run_ids": []}');
  PERFORM pg_temp.eqt('9 replay', s, 'OK');
  PERFORM pg_temp.eqt('9 replay wrote nothing', (SELECT count(*)::text FROM public.payroll WHERE tenant_id = t AND id = 'R1-' || k), '1');
  ok := ok || '9: the same run id again is replayed, not refused'::text;

  -- 10: C was in a run at 0, then is paid for those dates
  s := pg_temp.pay(t, 'R6-' || k, '2027-01', jsonb_build_array(pg_temp.line(ec, 'Chandu', 0), pg_temp.line(eb, 'Ravi', 100)), '{"seen_run_ids": []}');
  PERFORM pg_temp.eqt('10 setup', s, 'OK');
  s := pg_temp.pay(t, 'R7-' || k, '2027-01-05/2027-01-10', jsonb_build_array(pg_temp.line(ec, 'Chandu', 1500)), '{"seen_run_ids": []}');
  PERFORM pg_temp.eqt('10 paid 0 before', s, 'OK');
  ok := ok || '10: a run that had the person at 0 does not block'::text;

  -- 11: a deleted run does not block
  UPDATE public.payroll SET deleted_at = now() WHERE id = 'R5-' || k;
  s := pg_temp.pay(t, 'R8-' || k, '2026-12-01/2026-12-07', jsonb_build_array(pg_temp.line(ea, 'Akbar', 2100)), '{"seen_run_ids": []}');
  PERFORM pg_temp.eqt('11 deleted run', s, 'OK');
  ok := ok || '11: a deleted run does not block'::text;

  -- 12: legacy unreadable stored period
  INSERT INTO public.payroll (id, tenant_id, period, items, total_net)
  VALUES ('R9-' || k, t, NULL, jsonb_build_array(pg_temp.line('emp-d-' || k, 'Dev', 500)), 500);
  s := pg_temp.pay(t, 'R10-' || k, '2027-03', jsonb_build_array(pg_temp.line('emp-d-' || k, 'Dev', 400), pg_temp.line(ea, 'Akbar', 0)), '{"seen_run_ids": []}');
  PERFORM pg_temp.eqt('12 unseen legacy', split_part(s, '|', 1), 'PT409');
  PERFORM pg_temp.eqt('12 names only the repeat', split_part(s, '|', 3),
                      'Dev already has pay saved for some of these dates, in a run saved after these figures were worked out. Nothing was paid.');
  s := pg_temp.pay(t, 'R10-' || k, '2027-03', jsonb_build_array(pg_temp.line('emp-d-' || k, 'Dev', 400)),
                   jsonb_build_object('seen_run_ids', jsonb_build_array('R9-' || k)));
  PERFORM pg_temp.eqt('12 seen legacy', s, 'OK');
  -- (an unreadable p_period never gets this far: the function refuses it first, 22023)
  PERFORM pg_temp.eqt('12 unreadable p_period', split_part(pg_temp.pay(t, 'R11-' || k, 'whenever', jsonb_build_array(pg_temp.line('emp-d-' || k, 'Dev', 100)),
                      jsonb_build_object('seen_run_ids', jsonb_build_array('R9-' || k))), '|', 1), '22023');
  ok := ok || '12: a legacy null-period row blocks only while unseen; an unreadable p_period is refused before the check'::text;

  -- 13: daily runs every 2-3 days for E, each seeing everything saved before
  FOR i IN 0..9 LOOP
    s := pg_temp.pay(t, format('D%s-%s', i, k),
                     to_char(DATE '2027-05-01' + i * 3, 'YYYY-MM-DD') || '/' || to_char(DATE '2027-05-01' + i * 3 + 2, 'YYYY-MM-DD'),
                     jsonb_build_array(pg_temp.line('emp-e-' || k, 'Esha', 600)),
                     jsonb_build_object('seen_run_ids', (SELECT coalesce(jsonb_agg(id), '[]'::jsonb) FROM public.payroll WHERE tenant_id = t AND deleted_at IS NULL)));
    PERFORM pg_temp.eqt('13 daily ' || i, s, 'OK');
  END LOOP;
  -- and the monthly run after them, having seen them all
  s := pg_temp.pay(t, 'M5-' || k, '2027-05', jsonb_build_array(pg_temp.line('emp-e-' || k, 'Esha', 300, 6000)),
                   jsonb_build_object('seen_run_ids', (SELECT jsonb_agg(id) FROM public.payroll WHERE tenant_id = t AND deleted_at IS NULL)));
  PERFORM pg_temp.eqt('13 monthly after dailies', s, 'OK');
  ok := ok || '13: ten daily runs and the monthly run after them, each seeing the earlier ones, all save'::text;

  -- 14: pay-one after a run it did not see
  s := pg_temp.pay(t, 'P1-' || k, '2027-06', jsonb_build_array(pg_temp.line('emp-f-' || k, 'Farid', 7000)), '{"seen_run_ids": []}');
  PERFORM pg_temp.eqt('14 run', s, 'OK');
  s := pg_temp.pay(t, 'P2-' || k, '2027-06-01/2027-06-15', jsonb_build_array(pg_temp.line('emp-f-' || k, 'Farid', 3500)), '{"seen_run_ids": []}');
  PERFORM pg_temp.eqt('14 pay-one unseen', split_part(s, '|', 1), 'PT409');
  s := pg_temp.pay(t, 'P2-' || k, '2027-06-01/2027-06-15', jsonb_build_array(pg_temp.line('emp-f-' || k, 'Farid', 100, 7000)),
                   jsonb_build_object('seen_run_ids', jsonb_build_array('P1-' || k)));
  PERFORM pg_temp.eqt('14 pay-one seen', s, 'OK');
  ok := ok || '14: pay-one after an unseen run is refused; costed again, it saves'::text;

  -- 15: exact id match, letter case included
  s := pg_temp.pay(t, 'Case-Ab-' || k, '2027-07', jsonb_build_array(pg_temp.line('emp-g-' || k, 'Gita', 5000)), '{"seen_run_ids": []}');
  PERFORM pg_temp.eqt('15 run', s, 'OK');
  s := pg_temp.pay(t, 'Case-2-' || k, '2027-07', jsonb_build_array(pg_temp.line('emp-g-' || k, 'Gita', 100, 5000)),
                   jsonb_build_object('seen_run_ids', jsonb_build_array(upper('Case-Ab-' || k))));
  PERFORM pg_temp.eqt('15 upper-cased id is not seen', split_part(s, '|', 1), 'PT409');
  s := pg_temp.pay(t, 'Case-2-' || k, '2027-07', jsonb_build_array(pg_temp.line('emp-g-' || k, 'Gita', 100, 5000)),
                   jsonb_build_object('seen_run_ids', jsonb_build_array(lower('Case-Ab-' || k))));
  PERFORM pg_temp.eqt('15 lower-cased id is not seen', split_part(s, '|', 1), 'PT409');
  s := pg_temp.pay(t, 'Case-2-' || k, '2027-07', jsonb_build_array(pg_temp.line('emp-g-' || k, 'Gita', 100, 5000)),
                   jsonb_build_object('seen_run_ids', jsonb_build_array('Case-Ab-' || k)));
  PERFORM pg_temp.eqt('15 exact id is seen', s, 'OK');
  ok := ok || '15: ids match exactly; a case-only difference is refused, never passed'::text;

  RAISE EXCEPTION 'ALL OK: %', array_to_string(ok, ' || ');
END $t$;
