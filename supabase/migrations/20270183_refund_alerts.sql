-- 20270183_refund_alerts
-- ═══════════════════════════════════════════════════════════════════════════
-- Tell the platform operator (by email) when an automatic refund (20270182)
-- needs a person. Once per problem, never every 10 minutes.
--
-- What alerts (kind):
--   manual         the refund gave up after 20 attempts: refund by hand
--   first_failure  the refund is in 'failed' when the sweep looks (once per
--                  refund; a failure that a retry already fixed before the
--                  sweep looked is never mailed)
--   not_sent       pending for 30 minutes, or a Razorpay call abandoned for
--                  30 minutes (same thresholds as billing_refunds_attention)
--   not_confirmed  Razorpay accepted it 10 days ago and never confirmed it
--   refund_sent    information: Razorpay accepted a refund (money is going
--                  back). Behind billing_alert_settings.alert_on_refund_sent
--                  (default ON); only refunds requested in the last 2 days,
--                  so switching it on later does not mail old refunds.
--
-- Who does what:
--   billing_refund_alerts_due()     decides: records each alert that is now
--                                   owed (UNIQUE refund + kind = once only),
--                                   drops ones that no longer apply, and
--                                   hands out the ones to send (a lease, one
--                                   sender at a time)
--   billing_refund_alert_result()   stores what the mail provider answered;
--                                   a failure keeps the real reason and is
--                                   retried (10 min, doubling, at most 6 h)
--   _billing_refund_alerts_pending() lets the cron job wake the sweep when
--                                   only an alert is owed (no refund due)
-- The edge function (billing-refund-retry) only sends, AFTER its refund work.
--
-- Tables: billing_refund_alerts and billing_alert_settings have no tenant_id
-- (platform data, not a shop's), so they are never part of a shop backup;
-- checked below. Service role only. No existing function signature changes;
-- the billing-refund-retry cron job is rescheduled with a wider condition.
-- ═══════════════════════════════════════════════════════════════════════════

-- ── Setting (one row) ──────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.billing_alert_settings (
  id                    boolean PRIMARY KEY DEFAULT true CHECK (id),
  alert_on_refund_sent  boolean DEFAULT true,
  updated_at            timestamptz DEFAULT now()
);
INSERT INTO public.billing_alert_settings (id, alert_on_refund_sent) VALUES (true, true)
ON CONFLICT (id) DO NOTHING;
ALTER TABLE public.billing_alert_settings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.billing_alert_settings FROM PUBLIC, anon, authenticated;
GRANT SELECT, UPDATE ON public.billing_alert_settings TO service_role;
COMMENT ON TABLE public.billing_alert_settings IS
  'Operator alert switches (20270183). alert_on_refund_sent: mail when an automatic refund is accepted by Razorpay.';

-- ── Alert record ───────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.billing_refund_alerts (
  id               bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  refund_id        bigint NOT NULL REFERENCES public.billing_refunds(id) ON DELETE CASCADE,
  kind             text NOT NULL
                   CHECK (kind IN ('manual','first_failure','not_sent','not_confirmed','refund_sent')),
  created_at       timestamptz NOT NULL DEFAULT now(),
  attempts         integer DEFAULT 0,      -- send attempts (claims)
  claimed_at       timestamptz,            -- a sender holds it (lease)
  next_attempt_at  timestamptz DEFAULT now(),
  sent_at          timestamptz,            -- the provider accepted the mail
  message_id       text,                   -- the provider's id for it
  last_error       text,                   -- why the last send failed
  skipped_at       timestamptz,            -- no longer applies, never sent
  skip_reason      text,
  UNIQUE (refund_id, kind)
);
CREATE INDEX IF NOT EXISTS billing_refund_alerts_open_idx ON public.billing_refund_alerts(next_attempt_at)
  WHERE sent_at IS NULL AND skipped_at IS NULL;
ALTER TABLE public.billing_refund_alerts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.billing_refund_alerts FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.billing_refund_alerts TO service_role;
COMMENT ON TABLE public.billing_refund_alerts IS
  'Operator alerts about automatic refunds (20270183). One row per refund and kind: sent once.';

DO $chk$
BEGIN
  IF EXISTS (SELECT 1 FROM public.shop_backup_tables()
              WHERE table_name IN ('billing_refund_alerts','billing_alert_settings')) THEN
    RAISE EXCEPTION 'refund alert tables must not be part of a shop backup';
  END IF;
END $chk$;

-- ── Does alert KIND apply to this refund now? ──────────────────────────────
CREATE OR REPLACE FUNCTION public._billing_refund_alert_holds(
  r public.billing_refunds, p_kind text, p_now timestamptz DEFAULT now())
RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT CASE p_kind
    WHEN 'manual'        THEN r.status = 'manual'
    WHEN 'first_failure' THEN r.status = 'failed'
    WHEN 'not_sent'      THEN (r.status = 'pending' AND r.created_at <= p_now - interval '30 minutes')
                           OR (r.status = 'processing'
                               AND COALESCE(r.claimed_at, r.updated_at) <= p_now - interval '30 minutes')
    WHEN 'not_confirmed' THEN r.status = 'requested' AND r.requested_at <= p_now - interval '10 days'
    WHEN 'refund_sent'   THEN r.status IN ('requested','processed') AND r.requested_at IS NOT NULL
    ELSE false
  END
$$;

-- Alerts owed now that are not recorded yet.
CREATE OR REPLACE FUNCTION public._billing_refund_alert_candidates(p_now timestamptz DEFAULT now())
RETURNS TABLE (refund_id bigint, kind text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT r.id, k.kind
    FROM public.billing_refunds r
   CROSS JOIN (VALUES ('manual'),('first_failure'),('not_sent'),('not_confirmed'),('refund_sent')) AS k(kind)
   WHERE public._billing_refund_alert_holds(r, k.kind, p_now)
     AND (k.kind <> 'refund_sent' OR (
           r.requested_at >= p_now - interval '2 days'
           AND COALESCE((SELECT s.alert_on_refund_sent FROM public.billing_alert_settings s WHERE s.id), true)))
     AND NOT EXISTS (SELECT 1 FROM public.billing_refund_alerts a
                      WHERE a.refund_id = r.id AND a.kind = k.kind)
$$;

-- For the cron job: is there an alert to record or to (re)send?
CREATE OR REPLACE FUNCTION public._billing_refund_alerts_pending(p_now timestamptz DEFAULT now())
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (SELECT 1 FROM public._billing_refund_alert_candidates(p_now))
      OR EXISTS (SELECT 1 FROM public.billing_refund_alerts a
                  WHERE a.sent_at IS NULL AND a.skipped_at IS NULL
                    AND COALESCE(a.next_attempt_at, p_now) <= p_now
                    AND (a.claimed_at IS NULL OR a.claimed_at <= p_now - public._billing_refund_lease()))
$$;

-- ── Record what is owed, drop what no longer applies, hand out what to send ─
CREATE OR REPLACE FUNCTION public.billing_refund_alerts_due(p_limit integer DEFAULT 20)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_now timestamptz := now();
  v_out jsonb;
BEGIN
  INSERT INTO public.billing_refund_alerts (refund_id, kind)
  SELECT c.refund_id, c.kind FROM public._billing_refund_alert_candidates(v_now) c
  ON CONFLICT (refund_id, kind) DO NOTHING;

  -- A problem that went away before its mail went out is not mailed late
  -- (a refund that failed and then succeeded). refund_sent is information
  -- and always goes.
  UPDATE public.billing_refund_alerts a
     SET skipped_at = v_now, claimed_at = NULL,
         skip_reason = 'no longer applies: refund is now ' || r.status
    FROM public.billing_refunds r
   WHERE r.id = a.refund_id
     AND a.sent_at IS NULL AND a.skipped_at IS NULL
     AND a.kind <> 'refund_sent'
     AND NOT public._billing_refund_alert_holds(r, a.kind, v_now);

  WITH pick AS (
    SELECT a.id FROM public.billing_refund_alerts a
     WHERE a.sent_at IS NULL AND a.skipped_at IS NULL
       AND COALESCE(a.next_attempt_at, v_now) <= v_now
       AND (a.claimed_at IS NULL OR a.claimed_at <= v_now - public._billing_refund_lease())
     ORDER BY a.id
     LIMIT greatest(1, least(COALESCE(p_limit, 20), 50))
     FOR UPDATE SKIP LOCKED
  ), upd AS (
    UPDATE public.billing_refund_alerts a
       SET claimed_at = v_now, attempts = COALESCE(a.attempts, 0) + 1
      FROM pick WHERE a.id = pick.id
    RETURNING a.*
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'alert_id', u.id, 'kind', u.kind, 'send_attempt', u.attempts,
           'payment_id', r.razorpay_payment_id, 'order_id', r.razorpay_order_id,
           'mode', r.mode, 'amount_paise', r.amount_paise, 'reason', r.reason,
           'status', r.status, 'refund_attempts', r.attempts, 'last_error', r.last_error,
           'razorpay_refund_id', r.razorpay_refund_id, 'created_at', r.created_at,
           'requested_at', r.requested_at, 'next_attempt_at', r.next_attempt_at)
           ORDER BY u.id), '[]'::jsonb)
    INTO v_out
    FROM upd u JOIN public.billing_refunds r ON r.id = u.refund_id;
  RETURN v_out;
END;
$$;

-- ── Store the send result ──────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.billing_refund_alert_result(
  p_alert_id bigint, p_ok boolean, p_error text DEFAULT NULL, p_message_id text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  a public.billing_refund_alerts%ROWTYPE;
BEGIN
  SELECT * INTO a FROM public.billing_refund_alerts WHERE id = p_alert_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'no_alert');
  END IF;
  IF a.sent_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', true, 'ignored', true, 'sent_at', a.sent_at);
  END IF;
  IF p_ok THEN
    UPDATE public.billing_refund_alerts
       SET sent_at = now(), message_id = p_message_id, last_error = NULL, claimed_at = NULL
     WHERE id = a.id RETURNING * INTO a;
  ELSE
    UPDATE public.billing_refund_alerts
       SET last_error = left(COALESCE(NULLIF(p_error, ''), 'unknown error'), 1000),
           next_attempt_at = now() + least(interval '6 hours',
             make_interval(mins => 10 * power(2, greatest(least(COALESCE(a.attempts, 1), 7) - 1, 0))::int)),
           claimed_at = NULL
     WHERE id = a.id RETURNING * INTO a;
  END IF;
  RETURN jsonb_build_object('ok', true, 'sent', a.sent_at IS NOT NULL, 'next_attempt_at', a.next_attempt_at);
END;
$$;

-- ── Who may call what ──────────────────────────────────────────────────────
REVOKE ALL ON FUNCTION public._billing_refund_alert_holds(public.billing_refunds, text, timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._billing_refund_alert_candidates(timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._billing_refund_alerts_pending(timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.billing_refund_alerts_due(integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.billing_refund_alert_result(bigint, boolean, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._billing_refund_alert_holds(public.billing_refunds, text, timestamptz) TO service_role;
GRANT EXECUTE ON FUNCTION public._billing_refund_alert_candidates(timestamptz) TO service_role;
GRANT EXECUTE ON FUNCTION public._billing_refund_alerts_pending(timestamptz) TO service_role;
GRANT EXECUTE ON FUNCTION public.billing_refund_alerts_due(integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.billing_refund_alert_result(bigint, boolean, text, text) TO service_role;

-- ── The sweep also wakes when only an alert is owed ────────────────────────
-- 20270182 fired the job only when a refund was due, so a refund that is
-- 'manual' or 'requested' for 10 days (nothing due) would never be mailed.
-- Same job name, URL, key and timeout; condition widened.
DO $cron$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron')
     AND EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_net') THEN
    PERFORM cron.unschedule(jobid) FROM cron.job WHERE jobname = 'billing-refund-retry';
    PERFORM cron.schedule(
      'billing-refund-retry', '*/10 * * * *',
      $job$
      select net.http_post(
        url := (select decrypted_secret from vault.decrypted_secrets where name = 'billing_refund_retry_url'),
        headers := jsonb_build_object(
          'Content-Type', 'application/json',
          'x-cron-secret', coalesce((select decrypted_secret from vault.decrypted_secrets where name = 'billing_cron_secret'), '')),
        body := '{"action":"cron"}'::jsonb,
        timeout_milliseconds := 5000)
      where exists (select 1 from vault.decrypted_secrets where name = 'billing_refund_retry_url')
        and (exists (select 1 from public.billing_refunds r where public._billing_refund_is_due(r))
             or public._billing_refund_alerts_pending());
      $job$);
  ELSE
    RAISE NOTICE 'pg_cron / pg_net missing: billing-refund-retry not scheduled';
  END IF;
END
$cron$;

NOTIFY pgrst, 'reload schema';
