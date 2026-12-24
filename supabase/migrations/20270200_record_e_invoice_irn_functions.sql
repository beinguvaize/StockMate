-- ============================================================================
-- Record the e-invoice (IRN) job functions as production runs them
-- ============================================================================
--
-- History, not a change. These functions run on production but no migration
-- in this repo creates them (they were applied straight to the database).
-- This file re-creates each exactly as production has it, in the style of
-- 20270197_record_convert_sale_to_invoice. Functions only: the tables,
-- views and triggers they use are not created here (see the PR).
--
-- Needs (not in any migration): table e_invoice_irn, business_profile,
-- invoices; trigger trg_invoices_auto_irn on invoices (tg_auto_enqueue_irn).
--
-- Production on 14 Dec 2026 (read from its catalog, pg_get_functiondef):
--   public.claim_next_irn_jobs(integer,integer)
--     prosrc md5 e0b61d8fbb71c1591a94b9ca13c1134b; plpgsql; VOLATILE; SECURITY DEFINER; settings {search_path=public}; owner postgres
--     proacl {postgres=X/postgres,service_role=X/postgres}
--   public.complete_irn_job(text,boolean,text,text,text,text,text,text,text,jsonb,integer)
--     prosrc md5 9f7698b2a07e8394ee14205c5527e1a4; plpgsql; VOLATILE; SECURITY DEFINER; settings {search_path=public}; owner postgres
--     proacl {postgres=X/postgres,service_role=X/postgres}
--   public.requeue_stalled_irn_jobs()
--     prosrc md5 e957011a159819e0067e1fa762571037; plpgsql; VOLATILE; SECURITY DEFINER; settings {search_path=public}; owner postgres
--     proacl {postgres=X/postgres,service_role=X/postgres}
--   public.tg_auto_enqueue_irn()
--     prosrc md5 2a5a21bffa09be0c043f426e14846121; plpgsql; VOLATILE; SECURITY DEFINER; settings {search_path=public}; owner postgres
--     proacl {postgres=X/postgres,service_role=X/postgres}
--
-- Safe on production: it refuses (and changes nothing) unless every live
-- body is byte-for-byte the one recorded here and is the only signature of
-- its name; when it is, CREATE OR REPLACE writes the same body, settings and
-- grants, so nothing changes in effect. On a database that lacks one of
-- them it creates it (as 20270197). Checked after: body md5, volatility,
-- SECURITY DEFINER, settings, owner, language, grants, one signature each.
-- ============================================================================

DO $guard$
DECLARE
  r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('claim_next_irn_jobs', 'public.claim_next_irn_jobs(integer,integer)', 'e0b61d8fbb71c1591a94b9ca13c1134b'),
    ('complete_irn_job', 'public.complete_irn_job(text,boolean,text,text,text,text,text,text,text,jsonb,integer)', '9f7698b2a07e8394ee14205c5527e1a4'),
    ('requeue_stalled_irn_jobs', 'public.requeue_stalled_irn_jobs()', 'e957011a159819e0067e1fa762571037'),
    ('tg_auto_enqueue_irn', 'public.tg_auto_enqueue_irn()', '2a5a21bffa09be0c043f426e14846121')
  ) AS x(fn, sig, md5) LOOP
    IF (SELECT count(*) FROM pg_proc WHERE proname = r.fn AND pronamespace = 'public'::regnamespace) > 1 THEN
      RAISE EXCEPTION '% has more than one signature: resolve that first, nothing changed', r.fn;
    END IF;
    IF (SELECT count(*) FROM pg_proc WHERE proname = r.fn AND pronamespace = 'public'::regnamespace) = 1
       AND to_regprocedure(r.sig) IS NULL THEN
      RAISE EXCEPTION '% exists with a different signature: not the recorded one, nothing changed', r.fn;
    END IF;
    IF to_regprocedure(r.sig) IS NOT NULL
       AND (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(r.sig)) <> r.md5 THEN
      RAISE EXCEPTION '% differs from the body recorded on 14 Dec 2026 (md5 %); re-record it, nothing changed',
        r.fn, (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(r.sig));
    END IF;
  END LOOP;
END $guard$;

CREATE OR REPLACE FUNCTION public.claim_next_irn_jobs(p_limit integer DEFAULT 10, p_lease_seconds integer DEFAULT 120)
 RETURNS SETOF e_invoice_irn
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  RETURN QUERY
  WITH claimed AS (
    SELECT id FROM public.e_invoice_irn
     WHERE status='PENDING' AND next_attempt_at <= now()
     ORDER BY next_attempt_at ASC FOR UPDATE SKIP LOCKED LIMIT p_limit)
  UPDATE public.e_invoice_irn j
     SET status='PROCESSING', attempts=attempts+1, last_attempt_at=now(),
         leased_until = now() + (p_lease_seconds || ' seconds')::interval, updated_at=now()
    FROM claimed WHERE j.id=claimed.id RETURNING j.*;
END; $function$;

ALTER FUNCTION public.claim_next_irn_jobs(integer,integer) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.claim_next_irn_jobs(integer,integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_next_irn_jobs(integer,integer) TO service_role;

CREATE OR REPLACE FUNCTION public.complete_irn_job(p_job_id text, p_success boolean, p_irn text DEFAULT NULL::text, p_ack_no text DEFAULT NULL::text, p_ack_date text DEFAULT NULL::text, p_signed_qr text DEFAULT NULL::text, p_signed_invoice text DEFAULT NULL::text, p_error_code text DEFAULT NULL::text, p_error_message text DEFAULT NULL::text, p_response_payload jsonb DEFAULT NULL::jsonb, p_max_attempts integer DEFAULT 5)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_job record; v_should_retry boolean; v_backoff_secs int;
BEGIN
  SELECT * INTO v_job FROM public.e_invoice_irn WHERE id=p_job_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Job % not found', p_job_id; END IF;
  IF p_success THEN
    UPDATE public.e_invoice_irn
       SET status='SUCCESS', irn=p_irn, ack_no=p_ack_no, ack_date=p_ack_date,
           signed_qr=p_signed_qr, signed_invoice=p_signed_invoice,
           response_payload=p_response_payload, error_code=NULL, error_message=NULL,
           leased_until=NULL, updated_at=now() WHERE id=p_job_id;
    UPDATE public.invoices SET irn=p_irn, ack_no=p_ack_no, ack_date=p_ack_date,
           signed_qr=p_signed_qr, irn_status='SUCCESS' WHERE id=v_job.invoice_id;
    RETURN;
  END IF;
  v_should_retry := v_job.attempts < p_max_attempts;
  v_backoff_secs := LEAST(60 * (2 ^ GREATEST(v_job.attempts - 1, 0))::int, 3600);
  UPDATE public.e_invoice_irn
     SET status = CASE WHEN v_should_retry THEN 'PENDING' ELSE 'FAILED' END,
         error_code=p_error_code, error_message=p_error_message,
         response_payload=p_response_payload,
         next_attempt_at = CASE WHEN v_should_retry THEN now()+(v_backoff_secs||' seconds')::interval ELSE next_attempt_at END,
         leased_until=NULL, updated_at=now()
   WHERE id=p_job_id;
  UPDATE public.invoices SET irn_status = CASE WHEN v_should_retry THEN 'PENDING' ELSE 'FAILED' END
   WHERE id=v_job.invoice_id;
END; $function$;

ALTER FUNCTION public.complete_irn_job(text,boolean,text,text,text,text,text,text,text,jsonb,integer) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.complete_irn_job(text,boolean,text,text,text,text,text,text,text,jsonb,integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.complete_irn_job(text,boolean,text,text,text,text,text,text,text,jsonb,integer) TO service_role;

CREATE OR REPLACE FUNCTION public.requeue_stalled_irn_jobs()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_count int;
BEGIN
  UPDATE public.e_invoice_irn
     SET status='PENDING', next_attempt_at=now(), leased_until=NULL, updated_at=now()
   WHERE status='PROCESSING' AND leased_until IS NOT NULL AND leased_until < now();
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END; $function$;

ALTER FUNCTION public.requeue_stalled_irn_jobs() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.requeue_stalled_irn_jobs() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.requeue_stalled_irn_jobs() TO service_role;

CREATE OR REPLACE FUNCTION public.tg_auto_enqueue_irn()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_auto boolean; v_job_id text;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  IF NEW.irn IS NOT NULL OR NEW.irn_status='SUCCESS' THEN RETURN NEW; END IF;
  SELECT COALESCE(auto_irn_enabled, false) INTO v_auto
    FROM public.business_profile WHERE tenant_id=NEW.tenant_id LIMIT 1;
  IF NOT COALESCE(v_auto, false) THEN RETURN NEW; END IF;
  v_job_id := 'IRN-' || REPLACE(gen_random_uuid()::text,'-','');
  INSERT INTO public.e_invoice_irn (id, tenant_id, invoice_id, status, next_attempt_at, request_payload)
  VALUES (v_job_id, NEW.tenant_id, NEW.id, 'PENDING', now(),
    jsonb_build_object('invoice_id', NEW.id, 'invoice_number', NEW.invoice_number,
      'invoice_date', NEW.invoice_date, 'grand_total', NEW.grand_total,
      'taxable_amount', NEW.taxable_amount, 'items', NEW.items,
      'client_id', NEW.client_id, 'client_name', NEW.client_name))
  ON CONFLICT DO NOTHING;
  NEW.irn_status := 'PENDING';
  RETURN NEW;
END; $function$;

ALTER FUNCTION public.tg_auto_enqueue_irn() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.tg_auto_enqueue_irn() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.tg_auto_enqueue_irn() TO service_role;

DO $check$
DECLARE
  r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('claim_next_irn_jobs', 'public.claim_next_irn_jobs(integer,integer)', 'e0b61d8fbb71c1591a94b9ca13c1134b', 'v|true|{search_path=public}|postgres|plpgsql', ARRAY['postgres=X/postgres', 'service_role=X/postgres']),
    ('complete_irn_job', 'public.complete_irn_job(text,boolean,text,text,text,text,text,text,text,jsonb,integer)', '9f7698b2a07e8394ee14205c5527e1a4', 'v|true|{search_path=public}|postgres|plpgsql', ARRAY['postgres=X/postgres', 'service_role=X/postgres']),
    ('requeue_stalled_irn_jobs', 'public.requeue_stalled_irn_jobs()', 'e957011a159819e0067e1fa762571037', 'v|true|{search_path=public}|postgres|plpgsql', ARRAY['postgres=X/postgres', 'service_role=X/postgres']),
    ('tg_auto_enqueue_irn', 'public.tg_auto_enqueue_irn()', '2a5a21bffa09be0c043f426e14846121', 'v|true|{search_path=public}|postgres|plpgsql', ARRAY['postgres=X/postgres', 'service_role=X/postgres'])
  ) AS x(fn, sig, md5, settings, acl) LOOP
    IF (SELECT count(*) FROM pg_proc WHERE proname = r.fn AND pronamespace = 'public'::regnamespace) <> 1 THEN
      RAISE EXCEPTION '%: not exactly one signature', r.fn;
    END IF;
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = r.sig::regprocedure) <> r.md5 THEN
      RAISE EXCEPTION '%: recorded body does not reproduce production''s (md5 %)',
        r.fn, (SELECT md5(prosrc) FROM pg_proc WHERE oid = r.sig::regprocedure);
    END IF;
    IF (SELECT provolatile::text || '|' || prosecdef::text || '|' || COALESCE(proconfig::text, '') || '|'
               || pg_get_userbyid(proowner)::text || '|' || (SELECT lanname::text FROM pg_language WHERE oid = prolang)
          FROM pg_proc WHERE oid = r.sig::regprocedure) IS DISTINCT FROM r.settings THEN
      RAISE EXCEPTION '%: volatility, SECURITY DEFINER, settings, owner or language differ', r.fn;
    END IF;
    IF (SELECT array_agg(x::text ORDER BY x::text) FROM pg_proc p, unnest(p.proacl) x WHERE p.oid = r.sig::regprocedure)
       IS DISTINCT FROM r.acl THEN
      RAISE EXCEPTION '%: grants differ from production''s', r.fn;
    END IF;
  END LOOP;
END $check$;

NOTIFY pgrst, 'reload schema';
