-- ==============================================================
-- Paid but not applied -> automatic full refund (20270182)
-- ==============================================================
-- Side-effect-free: one DO block that ends in RAISE EXCEPTION, so it always
-- rolls back. A pass ends with 'ALL OK' and the list of checks; a failed
-- check raises 'FAIL ...'. Builds its own throwaway shops (fresh ids per run).
-- Run on DEV.
--
--   s*  two orders quoted on the same state: the first grants, the second is
--       superseded; its payment records ONE refund intent; webhook retries,
--       verify after webhook and a different event id never add a second
--   c*  claim / record: one lease at a time, idempotency key stable, success
--       stored; a failure stores the real reason, backs off, stays due and is
--       claimed again; the key changes only after Razorpay fails the refund
--   p*  refund.processed for the unapplied payment: row processed, shop's
--       plan untouched; replay safe; partial does nothing
--   x*  the refunded payment can never grant later, even if the shop goes
--       back to the state its order was priced on
--   n*  normal full refund of an APPLIED order still reverts the plan
--   o*  other reasons: order_already_paid and period_ended are refunded;
--       payment_already_used, mode_mismatch, test guard, unknown are not
--   d*  due list per mode; attention view; backups; grants

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_user uuid)
RETURNS void LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;

DO $t$
DECLARE
  ok    text[] := '{}';
  k     text := substr(md5(random()::text), 1, 8);
  tL    uuid := gen_random_uuid();   -- Growth, paid online, 180 days left
  tM    uuid := gen_random_uuid();   -- for other reasons
  uL    uuid := gen_random_uuid();
  uM    uuid := gen_random_uuid();
  pL    timestamptz := date_trunc('second', now()) + interval '180 days';
  allowed uuid[];
  g     jsonb;
  c     jsonb;
  n     int;
  n1    int;
  n2    int;
  key1  text;
  t     public.tenants%ROWTYPE;
  r     public.billing_refunds%ROWTYPE;
BEGIN
  INSERT INTO public.tenants (id, name, slug, plan, status, owner_id, plan_paid_until) VALUES
    (tL, 'Refund L ' || k, 'rf-l-' || k, 'GROWTH', 'ACTIVE', NULL, pL),
    (tM, 'Refund M ' || k, 'rf-m-' || k, 'GROWTH', 'ACTIVE', NULL, pL);
  INSERT INTO public.users (id, tenant_id, roles) VALUES
    (uL::text, tL, ARRAY['OWNER']), (uM::text, tM, ARRAY['OWNER']);
  INSERT INTO public.billing_orders (tenant_id, plan, amount_paise, mode, razorpay_order_id, status,
         razorpay_payment_id, paid_at, period_start, period_end, kind, plan_value_paise) VALUES
    (tL, 'GROWTH', 199900, 'test', 'order_l0_' || k, 'paid', 'pay_l0_' || k,
     pL - interval '12 months', pL - interval '12 months', pL, 'new', 199900),
    (tM, 'GROWTH', 199900, 'test', 'order_m0_' || k, 'paid', 'pay_m0_' || k,
     pL - interval '12 months', pL - interval '12 months', pL, 'new', 199900);
  allowed := ARRAY[tL, tM];

  -- ── s: two tabs, same state ────────────────────────────────────────────
  PERFORM public.billing_record_order(uL, 'PRO', 'order_a_' || k,
            (public.billing_order_terms(uL, 'PRO')->>'amount_paise')::int, 'INR', 'test');
  PERFORM public.billing_record_order(uL, 'ENTERPRISE', 'order_b_' || k,
            (public.billing_order_terms(uL, 'ENTERPRISE')->>'amount_paise')::int, 'INR', 'test');
  SELECT amount_paise INTO n1 FROM public.billing_orders WHERE razorpay_order_id = 'order_a_' || k;
  SELECT amount_paise INTO n2 FROM public.billing_orders WHERE razorpay_order_id = 'order_b_' || k;

  g := public.grant_paid_plan('order_a_' || k, 'pay_a_' || k, n1, 'verify', NULL, '{}', 'test', allowed);
  IF NOT (g->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL s1 first grant: %', g; END IF;
  IF (SELECT status FROM public.billing_orders WHERE razorpay_order_id = 'order_b_' || k) <> 'superseded' THEN
    RAISE EXCEPTION 'FAIL s1 second order not superseded'; END IF;
  IF (SELECT status FROM public.billing_orders WHERE razorpay_order_id = 'order_l0_' || k) <> 'paid' THEN
    RAISE EXCEPTION 'FAIL s1 paid order touched'; END IF;
  ok := ok || 's1 first tab grants; the other unpaid order is superseded'::text;

  g := public.grant_paid_plan('order_b_' || k, 'pay_b_' || k, n2, 'webhook', 'evt_b1_' || k, '{}', 'test', allowed);
  IF g->>'reason' <> 'order_superseded' OR NOT (g->>'not_applied')::boolean OR NOT (g->>'refund_due')::boolean
     OR g->>'current_plan' <> 'PRO' OR (g->>'plan_paid_until')::timestamptz <> pL THEN
    RAISE EXCEPTION 'FAIL s2 second payment: %', g; END IF;
  SELECT * INTO r FROM public.billing_refunds WHERE razorpay_payment_id = 'pay_b_' || k;
  IF r.status <> 'pending' OR r.amount_paise <> n2 OR r.tenant_id <> tL OR r.mode <> 'test'
     OR r.razorpay_order_id <> 'order_b_' || k THEN
    RAISE EXCEPTION 'FAIL s2 intent row: %', row_to_json(r); END IF;
  SELECT * INTO t FROM public.tenants WHERE id = tL;
  IF t.plan <> 'PRO' OR t.plan_paid_until <> pL THEN RAISE EXCEPTION 'FAIL s2 shop changed: % %', t.plan, t.plan_paid_until; END IF;
  ok := ok || 's2 second payment: not applied, full-amount refund intent, current plan reported'::text;

  -- Retries: same event, a different event (order.paid), and verify.
  g := public.grant_paid_plan('order_b_' || k, 'pay_b_' || k, n2, 'webhook', 'evt_b1_' || k, '{}', 'test', allowed);
  IF NOT (g->>'duplicate')::boolean OR NOT (g->>'refund_due')::boolean THEN RAISE EXCEPTION 'FAIL s3 replay: %', g; END IF;
  g := public.grant_paid_plan('order_b_' || k, 'pay_b_' || k, n2, 'webhook', 'evt_b2_' || k, '{}', 'test', allowed);
  IF g->>'reason' <> 'order_superseded' THEN RAISE EXCEPTION 'FAIL s3 order.paid: %', g; END IF;
  g := public.grant_paid_plan('order_b_' || k, 'pay_b_' || k, n2, 'verify', NULL, '{}', 'test', allowed);
  IF g->>'reason' <> 'order_superseded' THEN RAISE EXCEPTION 'FAIL s3 verify: %', g; END IF;
  SELECT count(*) INTO n FROM public.billing_refunds WHERE razorpay_payment_id = 'pay_b_' || k;
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL s3 % refund rows', n; END IF;
  SELECT count(*) INTO n FROM public.billing_plan_events WHERE tenant_id = tL AND kind = 'grant';
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL s3 granted % times', n; END IF;
  ok := ok || 's3 replayed webhook, order.paid and verify: one intent, still one grant, replay says refund due'::text;

  -- Plain stale (not superseded): a period end moves the shop under an order.
  PERFORM public.billing_record_order(uL, 'ENTERPRISE', 'order_c_' || k,
            (public.billing_order_terms(uL, 'ENTERPRISE')->>'amount_paise')::int, 'INR', 'test');
  UPDATE public.tenants SET plan_paid_until = pL + interval '1 day' WHERE id = tL;
  SELECT amount_paise INTO n FROM public.billing_orders WHERE razorpay_order_id = 'order_c_' || k;
  g := public.grant_paid_plan('order_c_' || k, 'pay_c_' || k, n, 'verify', NULL, '{}', 'test', allowed);
  IF g->>'reason' <> 'order_stale' OR NOT (g->>'refund_due')::boolean THEN RAISE EXCEPTION 'FAIL s4 stale: %', g; END IF;
  UPDATE public.tenants SET plan_paid_until = pL WHERE id = tL;
  ok := ok || 's4 order_stale (shop moved without a grant) also records a refund'::text;

  -- ── c: claim / record ──────────────────────────────────────────────────
  c := public.billing_refund_claim('pay_b_' || k, 'live');
  IF (c->>'claimed')::boolean OR c->>'reason' <> 'mode_mismatch' THEN RAISE EXCEPTION 'FAIL c1 mode: %', c; END IF;
  c := public.billing_refund_claim('pay_b_' || k, 'test');
  IF NOT (c->>'claimed')::boolean OR (c->>'amount_paise')::int <> n2 OR (c->>'attempt')::int <> 1
     OR c->>'idempotency_key' !~ '^[A-Za-z0-9_-]{10,}$' THEN RAISE EXCEPTION 'FAIL c1 claim: %', c; END IF;
  key1 := c->>'idempotency_key';
  c := public.billing_refund_claim('pay_b_' || k, 'test');
  IF (c->>'claimed')::boolean OR c->>'reason' <> 'in_progress' THEN RAISE EXCEPTION 'FAIL c1 second claim: %', c; END IF;
  ok := ok || 'c1 one claim at a time; wrong key mode refused; idempotency key well formed'::text;

  c := public.billing_refund_record('pay_b_' || k, false, NULL, NULL, '400 BAD_REQUEST_ERROR: refunds are not enabled');
  SELECT * INTO r FROM public.billing_refunds WHERE razorpay_payment_id = 'pay_b_' || k;
  IF r.status <> 'failed' OR r.last_error NOT LIKE '%refunds are not enabled%' OR r.next_attempt_at <= now() THEN
    RAISE EXCEPTION 'FAIL c2 failure: %', row_to_json(r); END IF;
  IF EXISTS (SELECT 1 FROM public.billing_refunds_attention WHERE razorpay_payment_id = 'pay_b_' || k AND attention IS NOT NULL) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL c2 not in attention view'; END IF;
  c := public.billing_refund_claim('pay_b_' || k, 'test');
  IF (c->>'claimed')::boolean OR c->>'reason' <> 'not_due' THEN RAISE EXCEPTION 'FAIL c2 backoff: %', c; END IF;
  g := public.grant_paid_plan('order_b_' || k, 'pay_b_' || k, n2, 'webhook', 'evt_b1_' || k, '{}', 'test', allowed);
  IF (g->>'refund_due')::boolean THEN RAISE EXCEPTION 'FAIL c2 due during backoff: %', g; END IF;
  ok := ok || 'c2 failure stored with the real reason, backs off, visible in billing_refunds_attention'::text;

  UPDATE public.billing_refunds SET next_attempt_at = now() - interval '1 second' WHERE razorpay_payment_id = 'pay_b_' || k;
  IF NOT EXISTS (SELECT 1 FROM public.billing_refunds_due('test', 50) x WHERE x = 'pay_b_' || k) THEN
    RAISE EXCEPTION 'FAIL c3 not in due list'; END IF;
  IF EXISTS (SELECT 1 FROM public.billing_refunds_due('live', 50) x WHERE x = 'pay_b_' || k) THEN
    RAISE EXCEPTION 'FAIL c3 in live due list'; END IF;
  c := public.billing_refund_claim('pay_b_' || k, 'test');
  IF NOT (c->>'claimed')::boolean OR (c->>'attempt')::int <> 2 OR c->>'idempotency_key' <> key1 THEN
    RAISE EXCEPTION 'FAIL c3 retry claim: %', c; END IF;
  -- Abandoned lease (function died mid-call): claimable again after 5 minutes, same key.
  UPDATE public.billing_refunds SET claimed_at = now() - interval '6 minutes' WHERE razorpay_payment_id = 'pay_b_' || k;
  c := public.billing_refund_claim('pay_b_' || k, 'test');
  IF NOT (c->>'claimed')::boolean OR c->>'idempotency_key' <> key1 THEN RAISE EXCEPTION 'FAIL c3 lease: %', c; END IF;
  ok := ok || 'c3 due again after backoff (test list only); abandoned lease reclaimed; same idempotency key'::text;

  c := public.billing_refund_record('pay_b_' || k, true, 'rfnd_b_' || k, 'pending', NULL);
  SELECT * INTO r FROM public.billing_refunds WHERE razorpay_payment_id = 'pay_b_' || k;
  IF r.status <> 'requested' OR r.razorpay_refund_id <> 'rfnd_b_' || k OR r.last_error IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL c4 success: %', row_to_json(r); END IF;
  c := public.billing_refund_record('pay_b_' || k, false, NULL, NULL, 'late duplicate failure');
  c := public.billing_refund_claim('pay_b_' || k, 'test');
  SELECT * INTO r FROM public.billing_refunds WHERE razorpay_payment_id = 'pay_b_' || k;
  IF (c->>'claimed')::boolean OR r.status <> 'requested' THEN RAISE EXCEPTION 'FAIL c4 after success: % %', c, r.status; END IF;
  g := public.grant_paid_plan('order_b_' || k, 'pay_b_' || k, n2, 'webhook', 'evt_b1_' || k, '{}', 'test', allowed);
  IF (g->>'refund_due')::boolean THEN RAISE EXCEPTION 'FAIL c4 still due: %', g; END IF;
  ok := ok || 'c4 success stored; a later failure does not undo it; never claimed again (no second refund)'::text;

  -- refund.failed from Razorpay: due again with a NEW key.
  c := public.billing_refund_failed('pay_b_' || k, 'rfnd_other_' || k, 'x', 'test');
  IF NOT (c->>'ignored')::boolean THEN RAISE EXCEPTION 'FAIL c5 other refund id: %', c; END IF;
  c := public.billing_refund_failed('pay_b_' || k, 'rfnd_b_' || k, 'bank rejected', 'test');
  UPDATE public.billing_refunds SET next_attempt_at = now() - interval '1 second' WHERE razorpay_payment_id = 'pay_b_' || k;
  c := public.billing_refund_claim('pay_b_' || k, 'test');
  IF NOT (c->>'claimed')::boolean OR c->>'idempotency_key' = key1 THEN RAISE EXCEPTION 'FAIL c5 new key: %', c; END IF;
  c := public.billing_refund_record('pay_b_' || k, true, 'rfnd_b2_' || k, 'pending', NULL);
  ok := ok || 'c5 refund.failed (ours only): due again under a new idempotency key'::text;

  -- ── p: refund.processed for the unapplied payment ──────────────────────
  g := public.revert_paid_plan('pay_b_' || k, n2 - 100, 'rfnd_b2_' || k, 'evt_rp_' || k, '{}', 'test');
  IF NOT (g->>'partial')::boolean OR NOT (g->>'unapplied')::boolean THEN RAISE EXCEPTION 'FAIL p1 partial: %', g; END IF;
  g := public.revert_paid_plan('pay_b_' || k, n2, 'rfnd_b2_' || k, 'evt_rf_' || k, '{}', 'live');
  IF g->>'reason' <> 'mode_mismatch' THEN RAISE EXCEPTION 'FAIL p1 mode: %', g; END IF;
  g := public.revert_paid_plan('pay_b_' || k, n2, 'rfnd_b2_' || k, 'evt_rf2_' || k, '{}', 'test');
  SELECT * INTO t FROM public.tenants WHERE id = tL;
  SELECT * INTO r FROM public.billing_refunds WHERE razorpay_payment_id = 'pay_b_' || k;
  IF (g->>'reverted')::boolean OR g->>'reason' <> 'unapplied_payment_refunded'
     OR t.plan <> 'PRO' OR t.plan_paid_until <> pL OR r.status <> 'processed' OR r.processed_at IS NULL THEN
    RAISE EXCEPTION 'FAIL p2: % / % % / %', g, t.plan, t.plan_paid_until, r.status; END IF;
  IF (SELECT status FROM public.billing_orders WHERE razorpay_order_id = 'order_a_' || k) <> 'paid' THEN
    RAISE EXCEPTION 'FAIL p2 applied order touched'; END IF;
  g := public.revert_paid_plan('pay_b_' || k, n2, 'rfnd_b2_' || k, 'evt_rf3_' || k, '{}', 'test');
  SELECT * INTO t FROM public.tenants WHERE id = tL;
  IF (g->>'reverted')::boolean OR t.plan <> 'PRO' THEN RAISE EXCEPTION 'FAIL p3 second event: %', g; END IF;
  SELECT count(*) INTO n FROM public.billing_plan_events WHERE tenant_id = tL AND kind = 'refund';
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL p3 % refund events', n; END IF;
  ok := ok || 'p1-p3 refund.processed for the unapplied payment: row processed, plan untouched, replay safe, partial nothing'::text;

  -- ── n: normal full refund of the APPLIED order still reverts ───────────
  g := public.revert_paid_plan('pay_a_' || k, n1, 'rfnd_a_' || k, 'evt_ra_' || k, '{}', 'test');
  SELECT * INTO t FROM public.tenants WHERE id = tL;
  IF NOT (g->>'reverted')::boolean OR t.plan <> 'GROWTH' OR t.plan_paid_until <> pL THEN
    RAISE EXCEPTION 'FAIL n1: % / % %', g, t.plan, t.plan_paid_until; END IF;
  ok := ok || 'n1 full refund of the applied upgrade: back to GROWTH, same paid-until'::text;

  -- ── x: the refunded payment never grants later ─────────────────────────
  -- The shop is back on GROWTH / pL, exactly what order_b was priced on.
  g := public.grant_paid_plan('order_b_' || k, 'pay_b_' || k, n2, 'verify', NULL, '{}', 'test', allowed);
  SELECT * INTO t FROM public.tenants WHERE id = tL;
  IF (g->>'ok')::boolean OR t.plan <> 'GROWTH' THEN RAISE EXCEPTION 'FAIL x1 regrant: % %', g, t.plan; END IF;
  -- order_c was stale only; the shop matches its quote again. Its payment is
  -- being refunded, so it still never grants.
  SELECT amount_paise INTO n FROM public.billing_orders WHERE razorpay_order_id = 'order_c_' || k;
  g := public.grant_paid_plan('order_c_' || k, 'pay_c_' || k, n, 'verify', NULL, '{}', 'test', allowed);
  SELECT * INTO t FROM public.tenants WHERE id = tL;
  IF (g->>'ok')::boolean OR t.plan <> 'GROWTH' THEN RAISE EXCEPTION 'FAIL x1 stale regrant: % %', g, t.plan; END IF;
  ok := ok || 'x1 a payment with a refund row never grants, even when the shop matches its quote again'::text;

  -- ── o: other reasons ───────────────────────────────────────────────────
  PERFORM public.billing_record_order(uM, 'GROWTH', 'order_m1_' || k,
            (public.billing_order_terms(uM, 'GROWTH')->>'amount_paise')::int, 'INR', 'test');
  SELECT amount_paise INTO n FROM public.billing_orders WHERE razorpay_order_id = 'order_m1_' || k;
  g := public.grant_paid_plan('order_m1_' || k, 'pay_m1_' || k, n, 'verify', NULL, '{}', 'test', allowed);
  IF NOT (g->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL o0 renew: %', g; END IF;
  -- A different payment for the same (paid) order.
  g := public.grant_paid_plan('order_m1_' || k, 'pay_m1x_' || k, n, 'webhook', 'evt_m1x_' || k, '{}', 'test', allowed);
  IF g->>'reason' <> 'order_already_paid' OR NOT (g->>'refund_due')::boolean THEN RAISE EXCEPTION 'FAIL o1 already paid: %', g; END IF;
  -- The same payment presented for another order: it DID buy something.
  g := public.grant_paid_plan('order_b_' || k, 'pay_m1_' || k, n2, 'webhook', 'evt_m1y_' || k, '{}', 'test', allowed);
  IF g->>'reason' NOT IN ('payment_already_used', 'order_superseded') THEN RAISE EXCEPTION 'FAIL o2 used: %', g; END IF;
  -- Note: order_b is superseded and pay_m1 has no refund row, so the answer
  -- depends on check order; either way pay_m1 must NOT be queued for refund.
  IF EXISTS (SELECT 1 FROM public.billing_refunds WHERE razorpay_payment_id = 'pay_m1_' || k) THEN
    RAISE EXCEPTION 'FAIL o2 an applied payment was queued for refund'; END IF;
  ok := ok || 'o1 second payment on a paid order refunded; o2 a payment that granted is never queued'::text;

  -- Upgrade whose period ended between quote and payment.
  PERFORM public.billing_record_order(uM, 'PRO', 'order_m2_' || k,
            (public.billing_order_terms(uM, 'PRO')->>'amount_paise')::int, 'INR', 'test');
  UPDATE public.billing_orders SET from_paid_until = now() - interval '1 minute' WHERE razorpay_order_id = 'order_m2_' || k;
  UPDATE public.tenants SET plan_paid_until = now() - interval '1 minute' WHERE id = tM;
  SELECT amount_paise INTO n FROM public.billing_orders WHERE razorpay_order_id = 'order_m2_' || k;
  g := public.grant_paid_plan('order_m2_' || k, 'pay_m2_' || k, n, 'verify', NULL, '{}', 'test', allowed);
  IF g->>'reason' <> 'period_ended' OR NOT (g->>'refund_due')::boolean THEN RAISE EXCEPTION 'FAIL o3 period ended: %', g; END IF;
  ok := ok || 'o3 period_ended refunded'::text;

  -- Not refunded automatically.
  PERFORM public.billing_record_order(uM, 'PRO', 'order_m3_' || k,
            (public.billing_order_terms(uM, 'PRO')->>'amount_paise')::int, 'INR', 'test');
  SELECT amount_paise INTO n FROM public.billing_orders WHERE razorpay_order_id = 'order_m3_' || k;
  g := public.grant_paid_plan('order_m3_' || k, 'pay_m3_' || k, n, 'verify', NULL, '{}', 'live', allowed);
  IF g->>'reason' <> 'mode_mismatch' THEN RAISE EXCEPTION 'FAIL o4 mode: %', g; END IF;
  g := public.grant_paid_plan('order_m3_' || k, 'pay_m3_' || k, n, 'verify', NULL, '{}', 'test', '{}'::uuid[]);
  IF g->>'reason' <> 'test_tenant_not_allowed' THEN RAISE EXCEPTION 'FAIL o4 guard: %', g; END IF;
  g := public.grant_paid_plan('order_nope_' || k, 'pay_nope_' || k, 100, 'webhook', NULL, '{}', 'test', allowed);
  IF g->>'reason' <> 'unknown_order' THEN RAISE EXCEPTION 'FAIL o4 unknown: %', g; END IF;
  IF EXISTS (SELECT 1 FROM public.billing_refunds WHERE razorpay_payment_id IN ('pay_m3_' || k, 'pay_nope_' || k)) THEN
    RAISE EXCEPTION 'FAIL o4 queued a refund for a config problem / unknown order'; END IF;
  -- Amount mismatch: the captured amount is refunded.
  g := public.grant_paid_plan('order_m3_' || k, 'pay_m3_' || k, n + 500, 'webhook', NULL, '{}', 'test', allowed);
  SELECT * INTO r FROM public.billing_refunds WHERE razorpay_payment_id = 'pay_m3_' || k;
  IF g->>'reason' <> 'amount_mismatch' OR r.amount_paise <> n + 500 THEN RAISE EXCEPTION 'FAIL o5 amount: % %', g, r.amount_paise; END IF;
  ok := ok || 'o4 mode / test guard / unknown order never queued; o5 amount_mismatch refunds the captured amount'::text;

  -- ── d: visibility, backups, grants ─────────────────────────────────────
  PERFORM pg_temp.as_user(uL);
  IF NOT has_table_privilege('authenticated', 'public.billing_refunds', 'SELECT')
     OR has_table_privilege('authenticated', 'public.billing_refunds', 'INSERT')
     OR has_table_privilege('authenticated', 'public.billing_refunds', 'UPDATE')
     OR has_table_privilege('authenticated', 'public.billing_refunds_attention', 'SELECT')
     OR has_function_privilege('authenticated', 'public.billing_refund_claim(text,text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.billing_refund_record(text,boolean,text,text,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.grant_paid_plan(text,text,integer,text,text,jsonb,text,uuid[])', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL d1 privileges'; END IF;
  IF EXISTS (SELECT 1 FROM public.shop_backup_tables() WHERE table_name IN ('billing_orders','billing_plan_events','billing_refunds')) THEN
    RAISE EXCEPTION 'FAIL d2 backups'; END IF;
  SELECT count(*) INTO n FROM pg_proc WHERE proname IN ('grant_paid_plan','revert_paid_plan') AND pronamespace = 'public'::regnamespace;
  IF n <> 2 THEN RAISE EXCEPTION 'FAIL d3 overloads: %', n; END IF;
  ok := ok || 'd1 owner reads only; writes and admin view service-role only; d2 out of backups; d3 no new overloads'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END $t$;
