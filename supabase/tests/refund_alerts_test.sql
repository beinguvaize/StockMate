-- ==============================================================
-- Operator alerts about automatic refunds (20270183)
-- ==============================================================
-- Side-effect-free: one DO block that ends in RAISE EXCEPTION, so it always
-- rolls back. A pass ends with 'ALL OK' and the list of checks; a failed
-- check raises 'FAIL ...'. Builds its own refund rows (fresh ids per run,
-- no shop). Sends nothing: it only calls the database side. Run on DEV.
--
--   m*  manual: one alert, handed out once (lease), sent once, never again
--   r*  a failed send keeps the reason, backs off, is handed out again, and
--       is never re-created
--   f*  first failure: once; skipped if the refund recovered before the mail
--       went out; a refund that then gives up also gets 'manual'
--   n*  overdue: pending 30 min / abandoned call 30 min / requested 10 days;
--       not before
--   s*  refund_sent: only recent ones, and only while the setting is on
--   w*  cron wake-up condition; privileges; backups; no overloads

DO $t$
DECLARE
  ok   text[] := '{}';
  k    text := substr(md5(random()::text), 1, 8);
  d    jsonb;
  e    jsonb;
  res  jsonb;
  n    int;
  a    public.billing_refund_alerts%ROWTYPE;
  idM  bigint; idF bigint; idF2 bigint; idP bigint; idPy bigint; idX bigint;
  idQ  bigint; idQy bigint; idS bigint; idSo bigint; idS2 bigint;
  mine text[];
BEGIN
  INSERT INTO public.billing_refunds (razorpay_payment_id, razorpay_order_id, mode, amount_paise, reason,
         status, attempts, last_error, created_at, claimed_at, requested_at, razorpay_refund_id) VALUES
    ('pay_am_'  || k, 'order_am_' || k, 'test', 299900, 'order_superseded', 'manual', 20, 'refund: 400 X: no', now() - interval '3 days', NULL, NULL, NULL),
    ('pay_af_'  || k, 'order_af_' || k, 'test', 199900, 'order_stale', 'failed', 1, 'payment read: 503', now() - interval '5 minutes', NULL, NULL, NULL),
    ('pay_af2_' || k, 'order_af2_'|| k, 'test', 199900, 'order_stale', 'failed', 1, 'refund: Razorpay unreachable', now() - interval '5 minutes', NULL, NULL, NULL),
    ('pay_ap_'  || k, 'order_ap_' || k, 'live', 99900, 'order_stale', 'pending', 0, NULL, now() - interval '31 minutes', NULL, NULL, NULL),
    ('pay_apy_' || k, 'order_apy_'|| k, 'live', 99900, 'order_stale', 'pending', 0, NULL, now() - interval '5 minutes', NULL, NULL, NULL),
    ('pay_ax_'  || k, 'order_ax_' || k, 'live', 99900, 'order_stale', 'processing', 1, NULL, now() - interval '2 hours', now() - interval '31 minutes', NULL, NULL),
    ('pay_aq_'  || k, 'order_aq_' || k, 'live', 99900, 'period_ended', 'requested', 1, NULL, now() - interval '12 days', NULL, now() - interval '11 days', 'rfnd_q_' || k),
    ('pay_aqy_' || k, 'order_aqy_'|| k, 'live', 99900, 'period_ended', 'requested', 1, NULL, now() - interval '10 days', NULL, now() - interval '9 days', 'rfnd_qy_' || k),
    ('pay_as_'  || k, 'order_as_' || k, 'live', 99900, 'order_stale', 'requested', 1, NULL, now() - interval '1 hour', NULL, now() - interval '1 hour', 'rfnd_s_' || k),
    ('pay_aso_' || k, 'order_aso_'|| k, 'live', 99900, 'order_stale', 'processed', 1, NULL, now() - interval '5 days', NULL, now() - interval '5 days', 'rfnd_so_' || k);
  SELECT id INTO idM  FROM public.billing_refunds WHERE razorpay_payment_id = 'pay_am_'  || k;
  SELECT id INTO idF  FROM public.billing_refunds WHERE razorpay_payment_id = 'pay_af_'  || k;
  SELECT id INTO idF2 FROM public.billing_refunds WHERE razorpay_payment_id = 'pay_af2_' || k;
  SELECT id INTO idP  FROM public.billing_refunds WHERE razorpay_payment_id = 'pay_ap_'  || k;
  SELECT id INTO idPy FROM public.billing_refunds WHERE razorpay_payment_id = 'pay_apy_' || k;
  SELECT id INTO idX  FROM public.billing_refunds WHERE razorpay_payment_id = 'pay_ax_'  || k;
  SELECT id INTO idQ  FROM public.billing_refunds WHERE razorpay_payment_id = 'pay_aq_'  || k;
  SELECT id INTO idQy FROM public.billing_refunds WHERE razorpay_payment_id = 'pay_aqy_' || k;
  SELECT id INTO idS  FROM public.billing_refunds WHERE razorpay_payment_id = 'pay_as_'  || k;
  SELECT id INTO idSo FROM public.billing_refunds WHERE razorpay_payment_id = 'pay_aso_' || k;
  mine := ARRAY['pay_am_','pay_af_','pay_af2_','pay_ap_','pay_apy_','pay_ax_','pay_aq_','pay_aqy_','pay_as_','pay_aso_'];
  UPDATE public.billing_alert_settings SET alert_on_refund_sent = true WHERE id;

  -- wake-up condition before anything is recorded
  IF NOT public._billing_refund_alerts_pending() THEN RAISE EXCEPTION 'FAIL w1 cron would not wake'; END IF;

  -- ── first sweep ────────────────────────────────────────────────────────
  d := public.billing_refund_alerts_due(50);
  SELECT jsonb_agg(x ORDER BY x->>'payment_id', x->>'kind') INTO d FROM jsonb_array_elements(d) x
   WHERE x->>'payment_id' LIKE '%\_' || k;
  SELECT count(*) INTO n FROM jsonb_array_elements(d);
  IF n <> 7 THEN RAISE EXCEPTION 'FAIL first sweep: % alerts %', n, d; END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(d) x WHERE x->>'payment_id' = 'pay_am_' || k AND x->>'kind' = 'manual'
                   AND (x->>'amount_paise')::int = 299900 AND x->>'last_error' = 'refund: 400 X: no' AND x->>'status' = 'manual') THEN
    RAISE EXCEPTION 'FAIL m1 manual alert: %', d; END IF;
  SELECT count(*) INTO n FROM public.billing_refund_alerts WHERE refund_id = idM;
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL m1 manual has % alert kinds (first_failure must not fire for manual)', n; END IF;
  IF (SELECT array_agg(kind ORDER BY kind) FROM public.billing_refund_alerts WHERE refund_id IN (idF, idF2)) <> ARRAY['first_failure','first_failure'] THEN
    RAISE EXCEPTION 'FAIL f1 first failure'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.billing_refund_alerts WHERE refund_id = idP AND kind = 'not_sent')
     OR NOT EXISTS (SELECT 1 FROM public.billing_refund_alerts WHERE refund_id = idX AND kind = 'not_sent')
     OR NOT EXISTS (SELECT 1 FROM public.billing_refund_alerts WHERE refund_id = idQ AND kind = 'not_confirmed')
     OR EXISTS (SELECT 1 FROM public.billing_refund_alerts WHERE refund_id IN (idPy, idQy)) THEN
    RAISE EXCEPTION 'FAIL n1 overdue'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.billing_refund_alerts WHERE refund_id = idS AND kind = 'refund_sent')
     OR EXISTS (SELECT 1 FROM public.billing_refund_alerts WHERE refund_id IN (idSo, idQ, idQy) AND kind = 'refund_sent') THEN
    RAISE EXCEPTION 'FAIL s1 refund_sent only for recent'; END IF;
  ok := ok || 'm1 manual alerts once (not also first_failure); f1 first failure per failed refund; n1 pending 30m / abandoned call 30m / requested 10d alert, younger do not; s1 refund_sent only for refunds sent in the last 2 days'::text;

  -- ── lease: handed out again only after the lease, never twice at once ─
  e := public.billing_refund_alerts_due(50);
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(e) x WHERE x->>'payment_id' LIKE '%\_' || k) THEN
    RAISE EXCEPTION 'FAIL m2 handed out twice: %', e; END IF;

  -- ── results ────────────────────────────────────────────────────────────
  SELECT * INTO a FROM public.billing_refund_alerts WHERE refund_id = idM;
  res := public.billing_refund_alert_result(a.id, true, NULL, 'msg_m_' || k);
  IF NOT (res->>'sent')::boolean THEN RAISE EXCEPTION 'FAIL m3 sent: %', res; END IF;
  res := public.billing_refund_alert_result(a.id, false, 'late duplicate failure', NULL);
  SELECT * INTO a FROM public.billing_refund_alerts WHERE refund_id = idM;
  IF a.sent_at IS NULL OR a.message_id <> 'msg_m_' || k OR a.last_error IS NOT NULL OR NOT (res->>'ignored')::boolean THEN
    RAISE EXCEPTION 'FAIL m3 a sent alert was changed: % %', row_to_json(a), res; END IF;

  -- r: a failed send (no recipient) keeps the reason and backs off
  SELECT * INTO a FROM public.billing_refund_alerts WHERE refund_id = idP AND kind = 'not_sent';
  PERFORM public.billing_refund_alert_result(a.id, false, 'BILLING_ALERT_EMAIL not set', NULL);
  SELECT * INTO a FROM public.billing_refund_alerts WHERE id = a.id;
  IF a.sent_at IS NOT NULL OR a.last_error <> 'BILLING_ALERT_EMAIL not set' OR a.claimed_at IS NOT NULL
     OR a.next_attempt_at < now() + interval '9 minutes' OR a.next_attempt_at > now() + interval '11 minutes' THEN
    RAISE EXCEPTION 'FAIL r1 failure stored: %', row_to_json(a); END IF;
  e := public.billing_refund_alerts_due(50);
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(e) x WHERE (x->>'alert_id')::bigint = a.id) THEN
    RAISE EXCEPTION 'FAIL r2 retried before the back-off'; END IF;
  UPDATE public.billing_refund_alerts SET next_attempt_at = now() - interval '1 second' WHERE id = a.id;
  e := public.billing_refund_alerts_due(50);
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(e) x WHERE (x->>'alert_id')::bigint = a.id AND (x->>'send_attempt')::int = 2) THEN
    RAISE EXCEPTION 'FAIL r3 not retried after the back-off: %', e; END IF;
  PERFORM public.billing_refund_alert_result(a.id, false, 'Resend 500: x', NULL);
  SELECT * INTO a FROM public.billing_refund_alerts WHERE id = a.id;
  IF a.next_attempt_at < now() + interval '19 minutes' OR a.last_error <> 'Resend 500: x' THEN
    RAISE EXCEPTION 'FAIL r4 back-off doubles: %', row_to_json(a); END IF;
  UPDATE public.billing_refund_alerts SET next_attempt_at = now() - interval '1 second' WHERE id = a.id;
  e := public.billing_refund_alerts_due(50);
  PERFORM public.billing_refund_alert_result(a.id, true, NULL, 'msg_p_' || k);
  SELECT count(*) INTO n FROM public.billing_refund_alerts WHERE refund_id = idP;
  SELECT * INTO a FROM public.billing_refund_alerts WHERE refund_id = idP;
  IF n <> 1 OR a.sent_at IS NULL OR a.attempts <> 3 THEN RAISE EXCEPTION 'FAIL r5 % rows, %', n, row_to_json(a); END IF;
  ok := ok || 'm2 lease: never handed out twice at once; m3 sent once, a late failure cannot unsend it; r1-r5 failed send keeps the reason, waits 10 then 20 min, is retried, one row throughout'::text;

  -- ── f: recovered before the mail went out -> skipped; gave up -> manual ─
  SELECT * INTO a FROM public.billing_refund_alerts WHERE refund_id = idF2;
  PERFORM public.billing_refund_alert_result(a.id, false, 'Resend 500: x', NULL);
  UPDATE public.billing_refund_alerts SET next_attempt_at = now() - interval '1 second' WHERE id = a.id;
  UPDATE public.billing_refunds SET status = 'requested', requested_at = now(), last_error = NULL WHERE id = idF2;
  e := public.billing_refund_alerts_due(50);
  SELECT * INTO a FROM public.billing_refund_alerts WHERE id = a.id;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(e) x WHERE (x->>'alert_id')::bigint = a.id)
     OR a.skipped_at IS NULL OR a.skip_reason NOT LIKE '%requested%' THEN
    RAISE EXCEPTION 'FAIL f2 stale failure mailed: % %', row_to_json(a), e; END IF;
  -- ... and its success is announced (refund_sent, setting on)
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(e) x WHERE x->>'payment_id' = 'pay_af2_' || k AND x->>'kind' = 'refund_sent') THEN
    RAISE EXCEPTION 'FAIL f2 recovered refund not announced: %', e; END IF;

  SELECT * INTO a FROM public.billing_refund_alerts WHERE refund_id = idF AND kind = 'first_failure';
  PERFORM public.billing_refund_alert_result(a.id, true, NULL, 'msg_f_' || k);
  UPDATE public.billing_refunds SET attempts = attempts + 1, last_error = 'still 503' WHERE id = idF;
  e := public.billing_refund_alerts_due(50);
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(e) x WHERE x->>'payment_id' = 'pay_af_' || k) THEN
    RAISE EXCEPTION 'FAIL f3 second failure mailed again: %', e; END IF;
  UPDATE public.billing_refunds SET status = 'manual', attempts = 20 WHERE id = idF;
  e := public.billing_refund_alerts_due(50);
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(e) x WHERE x->>'payment_id' = 'pay_af_' || k AND x->>'kind' = 'manual') THEN
    RAISE EXCEPTION 'FAIL f4 gave up, no manual alert: %', e; END IF;
  ok := ok || 'f2 a failure fixed before the mail went out is skipped (and the refund announced); f3 later failures not re-mailed; f4 giving up mails manual'::text;

  -- ── s: setting off -> no refund_sent ───────────────────────────────────
  UPDATE public.billing_alert_settings SET alert_on_refund_sent = false WHERE id;
  INSERT INTO public.billing_refunds (razorpay_payment_id, mode, amount_paise, reason, status, attempts, requested_at, razorpay_refund_id)
  VALUES ('pay_as2_' || k, 'live', 99900, 'order_stale', 'requested', 1, now(), 'rfnd_s2_' || k) RETURNING id INTO idS2;
  e := public.billing_refund_alerts_due(50);
  IF EXISTS (SELECT 1 FROM public.billing_refund_alerts WHERE refund_id = idS2) THEN
    RAISE EXCEPTION 'FAIL s2 refund_sent while switched off'; END IF;
  UPDATE public.billing_alert_settings SET alert_on_refund_sent = true WHERE id;
  ok := ok || 's2 refund_sent follows billing_alert_settings'::text;

  -- ── w: cron, privileges, backups, overloads ────────────────────────────
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    IF NOT EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'billing-refund-retry'
                    AND command LIKE '%_billing_refund_alerts_pending()%' AND command LIKE '%_billing_refund_is_due(r)%') THEN
      RAISE EXCEPTION 'FAIL w2 cron condition'; END IF;
    SELECT count(*) INTO n FROM cron.job WHERE jobname = 'billing-refund-retry';
    IF n <> 1 THEN RAISE EXCEPTION 'FAIL w2 % cron jobs', n; END IF;
  END IF;
  IF has_table_privilege('authenticated', 'public.billing_refund_alerts', 'SELECT')
     OR has_table_privilege('anon', 'public.billing_refund_alerts', 'SELECT')
     OR has_table_privilege('authenticated', 'public.billing_alert_settings', 'SELECT')
     OR has_table_privilege('authenticated', 'public.billing_alert_settings', 'UPDATE')
     OR has_function_privilege('authenticated', 'public.billing_refund_alerts_due(integer)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.billing_refund_alerts_due(integer)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.billing_refund_alert_result(bigint,boolean,text,text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._billing_refund_alerts_pending(timestamptz)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._billing_refund_alert_candidates(timestamptz)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.billing_refund_alerts_due(integer)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.billing_refund_alert_result(bigint,boolean,text,text)', 'EXECUTE')
     OR NOT has_table_privilege('service_role', 'public.billing_refund_alerts', 'SELECT') THEN
    RAISE EXCEPTION 'FAIL w3 privileges'; END IF;
  IF EXISTS (SELECT 1 FROM public.shop_backup_tables() WHERE table_name IN ('billing_refund_alerts','billing_alert_settings','billing_refunds')) THEN
    RAISE EXCEPTION 'FAIL w4 backups'; END IF;
  SELECT count(*) INTO n FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN
    ('billing_refund_alerts_due','billing_refund_alert_result','_billing_refund_alerts_pending',
     '_billing_refund_alert_candidates','_billing_refund_alert_holds','billing_refunds_due','billing_refund_record');
  IF n <> 7 THEN RAISE EXCEPTION 'FAIL w5 overloads: %', n; END IF;
  ok := ok || 'w1 cron wakes when only an alert is owed; w2 one job, condition widened; w3 service-role only; w4 out of shop backups; w5 no overloads'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END $t$;
