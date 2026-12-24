-- ==============================================================
-- Plan change, expiry and refunds (20270181)
-- ==============================================================
-- Side-effect-free: one DO block that ends in RAISE EXCEPTION, so it always
-- rolls back. A pass ends with 'ALL OK' and the list of checks; a failed
-- check raises 'FAIL ...'. Builds its own throwaway shops (fresh ids per run).
-- Run on DEV.
--
--   q*  amount table: upgrade on day 1, six months, the last full day, the
--       end day, a leap-year period, Pro->Enterprise one month in; renew;
--       new; expired; trial; downgrade and hand-set plan refused; list-price
--       fallback; owner-only; FREE not for sale
--   g*  the order binds the grant: upgrade keeps paid-until; replays grant
--       once; a second order priced on the old state is refused (stale);
--       renew extends from paid-until; test-mode guard still refuses
--   r*  refund: partial does nothing; full puts the shop back, once
--   d*  downgrade: set, undone, set again; refused upward / without a period
--   e*  expiry: scheduled plan at paid-until; FREE only after paid-until +
--       grace; NULL-dated and TRIAL shops never touched; effective plan agrees
--   b*  billing tables are out of shop backups

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_user uuid)
RETURNS void LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;

CREATE OR REPLACE FUNCTION pg_temp.hint_of(p_sql text)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE h text;
BEGIN
  EXECUTE p_sql;
  RETURN 'NO ERROR';
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS h = PG_EXCEPTION_HINT;
  RETURN COALESCE(NULLIF(h, ''), SQLERRM);
END $$;

DO $t$
DECLARE
  ok   text[] := '{}';
  k    text := substr(md5(random()::text), 1, 8);
  tA   uuid := gen_random_uuid();   -- Growth, paid online (fixed dates, for quotes)
  tB   uuid := gen_random_uuid();   -- Enterprise set by hand (NULL paid-until)
  tC   uuid := gen_random_uuid();   -- on trial
  tD   uuid := gen_random_uuid();   -- leap-year period
  tE   uuid := gen_random_uuid();   -- Pro, paid online
  tL   uuid := gen_random_uuid();   -- live flow: Growth paid, 180 days left
  tX   uuid := gen_random_uuid();   -- Growth paid-until set by hand, no order
  uA   uuid := gen_random_uuid();
  uS   uuid := gen_random_uuid();
  uL   uuid := gen_random_uuid();
  q    jsonb;
  g    jsonb;
  n    int;
  h    text;
  t    public.tenants%ROWTYPE;
  pL   timestamptz := date_trunc('second', now()) + interval '180 days';
  s0   timestamptz := '2026-12-12T06:30:00Z';  -- 12:00 IST
  e0   timestamptz := '2027-12-12T06:30:00Z';
  allowed   uuid[];
BEGIN
  INSERT INTO public.tenants (id, name, slug, plan, status, owner_id, plan_paid_until) VALUES
    (tA, 'Test A ' || k, 'pc-a-' || k, 'GROWTH', 'ACTIVE', NULL, e0),
    (tB, 'Test B ' || k, 'pc-b-' || k, 'ENTERPRISE', 'ACTIVE', NULL, NULL),
    (tC, 'Test C ' || k, 'pc-c-' || k, 'FREE', 'TRIAL', NULL, NULL),
    (tD, 'Test D ' || k, 'pc-d-' || k, 'GROWTH', 'ACTIVE', NULL, '2028-12-12T06:30:00Z'),
    (tE, 'Test E ' || k, 'pc-e-' || k, 'PRO', 'ACTIVE', NULL, e0),
    (tL, 'Test L ' || k, 'pc-l-' || k, 'GROWTH', 'ACTIVE', NULL, pL),
    (tX, 'Test X ' || k, 'pc-x-' || k, 'GROWTH', 'ACTIVE', NULL, e0);
  UPDATE public.tenants SET trial_end_date = now() + interval '30 days' WHERE id = tC;
  INSERT INTO public.users (id, tenant_id, roles) VALUES
    (uA::text, tA, ARRAY['OWNER']), (uS::text, tL, ARRAY['STAFF']), (uL::text, tL, ARRAY['OWNER']);
  INSERT INTO public.billing_orders (tenant_id, plan, amount_paise, mode, razorpay_order_id, status,
         razorpay_payment_id, paid_at, period_start, period_end, kind, plan_value_paise) VALUES
    (tA, 'GROWTH', 199900, 'test', 'order_a0_' || k, 'paid', 'pay_a0_' || k, s0, s0, e0, 'new', 199900),
    (tD, 'GROWTH', 199900, 'test', 'order_d0_' || k, 'paid', 'pay_d0_' || k,
     '2027-12-12T06:30:00Z', '2027-12-12T06:30:00Z', '2028-12-12T06:30:00Z', 'new', 199900),
    (tE, 'PRO', 299900, 'test', 'order_e0_' || k, 'paid', 'pay_e0_' || k, s0, s0, e0, 'new', 299900),
    (tL, 'GROWTH', 199900, 'test', 'order_l0_' || k, 'paid', 'pay_l0_' || k,
     pL - interval '12 months', pL - interval '12 months', pL, 'new', 199900);

  -- ── q: the amount table ─────────────────────────────────────────────────
  q := public._billing_quote(tA, 'PRO', '2026-12-12T10:00:00Z');
  IF q->>'kind' <> 'upgrade' OR (q->>'amount_paise')::int <> 100000 OR (q->>'days_left')::int <> 365
     OR (q->>'valid_until')::timestamptz <> e0 THEN RAISE EXCEPTION 'FAIL q1 day 1: %', q; END IF;
  ok := ok || 'q1 G->P day 1, 365 days left: 1000'::text;

  q := public._billing_quote(tA, 'PRO', '2027-06-12T06:30:00Z');
  IF (q->>'amount_paise')::int <> 50100 OR (q->>'days_left')::int <> 183
     OR (q->>'new_part_paise')::int <> 150300 OR (q->>'credit_paise')::int <> 100200
     OR q->'segments'->0->>'basis' <> 'paid' OR (q->>'valid_until')::timestamptz <> e0
  THEN RAISE EXCEPTION 'FAIL q2 six months: %', q; END IF;
  ok := ok || 'q2 G->P six months, 183/365: 1503 - 1002 = 501'::text;

  q := public._billing_quote(tA, 'PRO', '2027-12-11T06:30:00Z');
  IF (q->>'amount_paise')::int <> 200 OR (q->>'days_left')::int <> 1 THEN RAISE EXCEPTION 'FAIL q3 last day: %', q; END IF;
  ok := ok || 'q3 last full day, 1/365: 2'::text;

  q := public._billing_quote(tA, 'PRO', '2027-12-12T01:00:00Z');
  IF q->>'kind' <> 'new' OR (q->>'amount_paise')::int <> 299900 THEN RAISE EXCEPTION 'FAIL q4 end day: %', q; END IF;
  ok := ok || 'q4 the end day (0 days left): sold as a new year, 2999'::text;

  q := public._billing_quote(tE, 'ENTERPRISE', '2027-01-12T06:30:00Z');
  IF (q->>'amount_paise')::int <> 457500 OR (q->>'days_left')::int <> 334 THEN RAISE EXCEPTION 'FAIL q5 P->E: %', q; END IF;
  ok := ok || 'q5 P->E one month in, 334/365: 4575'::text;

  q := public._billing_quote(tD, 'PRO', '2028-06-12T06:30:00Z');
  IF (q->>'amount_paise')::int <> 50000 OR (q->'segments'->0->>'days')::int <> 366 THEN RAISE EXCEPTION 'FAIL q6 leap: %', q; END IF;
  ok := ok || 'q6 leap period 366 days, 183 left: 500'::text;

  q := public._billing_quote(tA, 'GROWTH', '2027-06-12T06:30:00Z');
  IF q->>'kind' <> 'renew' OR (q->>'amount_paise')::int <> 199900
     OR (q->>'valid_until')::timestamptz <> e0 + interval '12 months' THEN RAISE EXCEPTION 'FAIL q7 renew: %', q; END IF;
  ok := ok || 'q7 renew: full price, one year from paid-until'::text;

  q := public._billing_quote(tA, 'PRO', '2028-01-01T00:00:00Z');
  IF q->>'kind' <> 'new' OR (q->>'amount_paise')::int <> 299900
     OR (q->>'valid_until')::timestamptz <> '2029-01-01T00:00:00Z' THEN RAISE EXCEPTION 'FAIL q8 expired: %', q; END IF;
  ok := ok || 'q8 expired: new, one year from today'::text;

  q := public._billing_quote(tC, 'GROWTH', now());
  IF q->>'kind' <> 'new' OR (q->>'amount_paise')::int <> 199900 THEN RAISE EXCEPTION 'FAIL q9 trial: %', q; END IF;
  ok := ok || 'q9 trial: new'::text;

  q := public._billing_quote(tE, 'GROWTH', '2027-06-12T06:30:00Z');
  IF q->>'refused' <> 'DOWNGRADE_SCHEDULE' OR q->>'amount_paise' IS NOT NULL THEN RAISE EXCEPTION 'FAIL q10 downgrade: %', q; END IF;
  q := public._billing_quote(tB, 'PRO', now());
  IF q->>'refused' <> 'MANAGED_PLAN' OR q->>'amount_paise' IS NOT NULL THEN RAISE EXCEPTION 'FAIL q10 managed: %', q; END IF;
  ok := ok || 'q10 lower plan refused (paid period / hand-set plan)'::text;

  q := public._billing_quote(tX, 'PRO', '2027-06-12T06:30:00Z');
  IF q->'segments'->0->>'basis' <> 'list_price' OR (q->>'amount_paise')::int <> 50100 THEN RAISE EXCEPTION 'FAIL q11 fallback: %', q; END IF;
  ok := ok || 'q11 no paid order: list price basis'::text;

  h := pg_temp.hint_of(format('SELECT public.billing_order_terms(%L, %L)', uS, 'PRO'));
  IF h <> 'NOT_OWNER' THEN RAISE EXCEPTION 'FAIL q12 staff: %', h; END IF;
  h := pg_temp.hint_of(format('SELECT public._billing_quote(%L, %L)', tA, 'FREE'));
  IF h <> 'BAD_PLAN' THEN RAISE EXCEPTION 'FAIL q12 free: %', h; END IF;
  ok := ok || 'q12 staff refused; FREE not for sale'::text;

  -- ── g: the order binds the grant (live clock) ───────────────────────────
  allowed := ARRAY[tL];
  PERFORM public.billing_record_order(uL, 'PRO', 'order_up1_' || k,
            (public.billing_order_terms(uL, 'PRO')->>'amount_paise')::int, 'INR', 'test');
  PERFORM public.billing_record_order(uL, 'PRO', 'order_up2_' || k,
            (public.billing_order_terms(uL, 'PRO')->>'amount_paise')::int, 'INR', 'test');
  SELECT amount_paise INTO n FROM public.billing_orders WHERE razorpay_order_id = 'order_up1_' || k;
  IF n IS NULL OR n >= 100000 OR n < 40000 THEN RAISE EXCEPTION 'FAIL g0 upgrade order amount %', n; END IF;
  h := pg_temp.hint_of(format('SELECT public.billing_record_order(%L, %L, %L, %s, %L, %L)', uL, 'PRO', 'order_bad_' || k, n + 100, 'INR', 'test'));
  IF h <> 'AMOUNT_MISMATCH' THEN RAISE EXCEPTION 'FAIL g0 amount check: %', h; END IF;
  h := pg_temp.hint_of(format('SELECT public.billing_record_order(%L, %L, %L, %s, %L, %L)', uL, 'FREE', 'order_bad2_' || k, 100, 'INR', 'test'));
  IF h <> 'BAD_PLAN' THEN RAISE EXCEPTION 'FAIL g0 free: %', h; END IF;
  ok := ok || 'g0 order priced by the server; other amount refused'::text;

  g := public.grant_paid_plan('order_up1_' || k, 'pay_up1_' || k, n, 'webhook', 'evt_up1_' || k, '{}', 'test', '{}'::uuid[]);
  IF g->>'reason' <> 'test_tenant_not_allowed' THEN RAISE EXCEPTION 'FAIL g1 guard: %', g; END IF;
  g := public.grant_paid_plan('order_up1_' || k, 'pay_up1_' || k, n, 'verify', NULL, '{}', NULL, allowed);
  IF g->>'reason' <> 'mode_required' THEN RAISE EXCEPTION 'FAIL g1 mode: %', g; END IF;
  ok := ok || 'g1 test-mode guard: unlisted shop and missing mode refused'::text;

  g := public.grant_paid_plan('order_up1_' || k, 'pay_up1_' || k, n, 'verify', NULL, '{}', 'test', allowed);
  SELECT * INTO t FROM public.tenants WHERE id = tL;
  IF NOT (g->>'ok')::boolean OR t.plan <> 'PRO' OR t.plan_paid_until <> pL THEN
    RAISE EXCEPTION 'FAIL g2 upgrade: % / % %', g, t.plan, t.plan_paid_until; END IF;
  ok := ok || 'g2 upgrade grants PRO, paid-until unchanged'::text;

  g := public.grant_paid_plan('order_up1_' || k, 'pay_up1_' || k, n, 'webhook', 'evt_up1b_' || k, '{}', 'test', allowed);
  IF NOT (g->>'duplicate')::boolean THEN RAISE EXCEPTION 'FAIL g3 replay: %', g; END IF;
  g := public.grant_paid_plan('order_up1_' || k, 'pay_up1_' || k, n, 'webhook', 'evt_up1b_' || k, '{}', 'test', allowed);
  IF NOT (g->>'duplicate')::boolean THEN RAISE EXCEPTION 'FAIL g3 replay event: %', g; END IF;
  SELECT count(*) INTO n FROM public.billing_plan_events WHERE tenant_id = tL AND kind = 'grant';
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL g3 granted % times', n; END IF;
  ok := ok || 'g3 verify + replayed webhook: granted once'::text;

  SELECT amount_paise INTO n FROM public.billing_orders WHERE razorpay_order_id = 'order_up2_' || k;
  g := public.grant_paid_plan('order_up2_' || k, 'pay_up2_' || k, n, 'verify', NULL, '{}', 'test', allowed);
  -- 20270182: the first grant marks this order superseded (was order_stale).
  IF g->>'reason' NOT IN ('order_stale', 'order_superseded') THEN RAISE EXCEPTION 'FAIL g4 stale: %', g; END IF;
  ok := ok || 'g4 second tab''s upgrade (priced on old state) not granted: superseded'::text;

  -- ── r: refund of the upgrade ───────────────────────────────────────────
  SELECT amount_paise INTO n FROM public.billing_orders WHERE razorpay_order_id = 'order_up1_' || k;
  g := public.revert_paid_plan('pay_up1_' || k, n - 100, 'rfnd_p_' || k, 'evt_rp_' || k, '{}', 'test');
  SELECT * INTO t FROM public.tenants WHERE id = tL;
  IF NOT (g->>'partial')::boolean OR t.plan <> 'PRO' THEN RAISE EXCEPTION 'FAIL r1 partial: % %', g, t.plan; END IF;
  ok := ok || 'r1 partial refund: nothing changes'::text;
  g := public.revert_paid_plan('pay_up1_' || k, n, 'rfnd_f_' || k, 'evt_rf_' || k, '{}', 'live');
  IF g->>'reason' <> 'mode_mismatch' THEN RAISE EXCEPTION 'FAIL r2 mode: %', g; END IF;
  g := public.revert_paid_plan('pay_up1_' || k, n, 'rfnd_f_' || k, 'evt_rf2_' || k, '{}', 'test');
  SELECT * INTO t FROM public.tenants WHERE id = tL;
  IF NOT (g->>'reverted')::boolean OR t.plan <> 'GROWTH' OR t.plan_paid_until <> pL THEN
    RAISE EXCEPTION 'FAIL r2 full: % % %', g, t.plan, t.plan_paid_until; END IF;
  ok := ok || 'r2 full refund: back to GROWTH, same paid-until'::text;
  g := public.revert_paid_plan('pay_up1_' || k, n, 'rfnd_f_' || k, 'evt_rf2_' || k, '{}', 'test');
  IF NOT (g->>'duplicate')::boolean THEN RAISE EXCEPTION 'FAIL r3 replay: %', g; END IF;
  g := public.revert_paid_plan('pay_up1_' || k, n, 'rfnd_f_' || k, 'evt_rf3_' || k, '{}', 'test');
  IF NOT (g->>'duplicate')::boolean THEN RAISE EXCEPTION 'FAIL r3 second event: %', g; END IF;
  SELECT count(*) INTO n FROM public.billing_plan_events WHERE tenant_id = tL AND kind = 'refund';
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL r3 reverted % times', n; END IF;
  g := public.grant_paid_plan('order_up1_' || k, 'pay_up1_' || k, 0, 'webhook', 'evt_up1c_' || k, '{}', 'test', allowed);
  IF g->>'reason' <> 'order_refunded' THEN RAISE EXCEPTION 'FAIL r3 regrant: %', g; END IF;
  ok := ok || 'r3 refund replays revert once; a refunded order is never granted again'::text;

  -- renew extends from paid-until
  PERFORM public.billing_record_order(uL, 'GROWTH', 'order_rn_' || k, 199900, 'INR', 'test');
  g := public.grant_paid_plan('order_rn_' || k, 'pay_rn_' || k, 199900, 'verify', NULL, '{}', 'test', allowed);
  SELECT * INTO t FROM public.tenants WHERE id = tL;
  IF t.plan_paid_until <> pL + interval '12 months' THEN RAISE EXCEPTION 'FAIL g5 renew: % %', g, t.plan_paid_until; END IF;
  ok := ok || 'g5 renew: paid-until + 1 year'::text;
  -- refund of the renew puts the old date back
  g := public.revert_paid_plan('pay_rn_' || k, 199900, 'rfnd_rn_' || k, 'evt_rn_' || k, '{}', 'test');
  SELECT * INTO t FROM public.tenants WHERE id = tL;
  IF t.plan_paid_until <> pL OR t.plan <> 'GROWTH' THEN RAISE EXCEPTION 'FAIL r4: % %', g, t.plan_paid_until; END IF;
  ok := ok || 'r4 refund of a renew: old paid-until back'::text;

  -- ── d: downgrade at period end (as the owner) ──────────────────────────
  UPDATE public.tenants SET plan = 'PRO' WHERE id = tL;
  PERFORM pg_temp.as_user(uL);
  PERFORM public.set_plan_after_period('growth');
  IF (SELECT plan_after_period FROM public.tenants WHERE id = tL) <> 'GROWTH' THEN RAISE EXCEPTION 'FAIL d1 set'; END IF;
  PERFORM public.set_plan_after_period(NULL);
  IF (SELECT plan_after_period FROM public.tenants WHERE id = tL) IS NOT NULL THEN RAISE EXCEPTION 'FAIL d1 undo'; END IF;
  h := pg_temp.hint_of($s$SELECT public.set_plan_after_period('ENTERPRISE')$s$);
  IF h <> 'NOT_LOWER' THEN RAISE EXCEPTION 'FAIL d2 upward: %', h; END IF;
  PERFORM pg_temp.as_user(uS);
  h := pg_temp.hint_of($s$SELECT public.set_plan_after_period('FREE')$s$);
  IF h <> 'NOT_OWNER' THEN RAISE EXCEPTION 'FAIL d2 staff: %', h; END IF;
  PERFORM pg_temp.as_user(uL);
  PERFORM public.set_plan_after_period('GROWTH');
  IF public.get_my_effective_plan() <> 'PRO' THEN RAISE EXCEPTION 'FAIL d3 effective before end'; END IF;
  ok := ok || 'd1-d3 downgrade set, undone, re-set; upward and staff refused; PRO until the end'::text;

  -- ── e: expiry ──────────────────────────────────────────────────────────
  n := public.apply_plan_period_ends(pL - interval '1 minute');
  IF (SELECT plan FROM public.tenants WHERE id = tL) <> 'PRO' THEN RAISE EXCEPTION 'FAIL e1 early'; END IF;
  n := public.apply_plan_period_ends(pL + interval '1 minute');
  SELECT * INTO t FROM public.tenants WHERE id = tL;
  IF t.plan <> 'GROWTH' OR t.plan_after_period IS NOT NULL THEN RAISE EXCEPTION 'FAIL e1 at end: % %', t.plan, t.plan_after_period; END IF;
  ok := ok || 'e1 scheduled plan applies at paid-until, not before'::text;
  n := public.apply_plan_period_ends(pL + interval '3 days' - interval '1 minute');
  IF (SELECT plan FROM public.tenants WHERE id = tL) <> 'GROWTH' THEN RAISE EXCEPTION 'FAIL e2 in grace'; END IF;
  n := public.apply_plan_period_ends(pL + interval '3 days' + interval '1 minute');
  IF (SELECT plan FROM public.tenants WHERE id = tL) <> 'FREE' THEN RAISE EXCEPTION 'FAIL e2 after grace'; END IF;
  ok := ok || 'e2 unrenewed: FREE only after paid-until + 3 days'::text;
  SELECT * INTO t FROM public.tenants WHERE id = tB;
  IF t.plan <> 'ENTERPRISE' THEN RAISE EXCEPTION 'FAIL e3 NULL-dated touched'; END IF;
  SELECT * INTO t FROM public.tenants WHERE id = tC;
  IF t.plan <> 'FREE' OR t.status <> 'TRIAL' THEN RAISE EXCEPTION 'FAIL e3 trial touched'; END IF;
  ok := ok || 'e3 NULL-dated and TRIAL shops untouched by a run 3 years out'::text;
  n := public.apply_plan_period_ends(now() + interval '3 years');
  IF (SELECT plan FROM public.tenants WHERE id = tB) <> 'ENTERPRISE'
     OR (SELECT status FROM public.tenants WHERE id = tC) <> 'TRIAL'
     OR (SELECT plan FROM public.tenants WHERE id = tC) <> 'FREE' THEN RAISE EXCEPTION 'FAIL e3b'; END IF;
  -- effective plan (read-time rule) for a shop past its date, before the job runs
  UPDATE public.tenants SET plan = 'PRO', plan_paid_until = now() - interval '1 day', plan_after_period = NULL WHERE id = tL;
  IF public.get_my_effective_plan() <> 'PRO' THEN RAISE EXCEPTION 'FAIL e4 in grace %', public.get_my_effective_plan(); END IF;
  UPDATE public.tenants SET plan_after_period = 'GROWTH' WHERE id = tL;
  IF public.get_my_effective_plan() <> 'GROWTH' THEN RAISE EXCEPTION 'FAIL e4 scheduled'; END IF;
  UPDATE public.tenants SET plan_paid_until = now() - interval '4 days' WHERE id = tL;
  IF public.get_my_effective_plan() <> 'FREE' THEN RAISE EXCEPTION 'FAIL e4 lapsed'; END IF;
  UPDATE public.tenants SET plan_paid_until = NULL, plan_after_period = NULL WHERE id = tL;
  IF public.get_my_effective_plan() <> 'PRO' THEN RAISE EXCEPTION 'FAIL e4 NULL-dated'; END IF;
  UPDATE public.tenants SET status = 'TRIAL', plan = 'FREE', trial_end_date = now() + interval '10 days',
         plan_paid_until = now() - interval '30 days' WHERE id = tL;
  IF public.get_my_effective_plan() <> 'PRO' THEN RAISE EXCEPTION 'FAIL e4 trial'; END IF;
  ok := ok || 'e4 effective plan agrees: grace keeps plan, scheduled at end, FREE after grace, NULL-dated and trial as before'::text;

  -- ── b: backups ─────────────────────────────────────────────────────────
  IF EXISTS (SELECT 1 FROM public.shop_backup_tables() WHERE table_name IN ('billing_orders','billing_plan_events')) THEN
    RAISE EXCEPTION 'FAIL b1';
  END IF;
  ok := ok || 'b1 billing tables out of shop backups'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END $t$;
