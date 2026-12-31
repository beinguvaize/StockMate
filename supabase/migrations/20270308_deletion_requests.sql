-- ============================================================================
-- Account deletion, stage 1: ask, see, take back, and tell people
-- ============================================================================
--
-- NOTHING HERE DELETES A SHOP OR A LOGIN. A request is a row with a due day.
-- Closing and erasing (stage 2) are run by a person and are not in this file.
-- Do not apply before the accountant has said how long records are kept and
-- stage 2's preview and close are ready: a request promises a day.
--
--   deletion_requests  one row per request. SHOP (an owner, the whole shop) or
--                      LOGIN (the person's own sign-in). Ids only: no name, no
--                      address. States: WAITING -> TAKEN_BACK, or
--                      WAITING -> CLOSED (the due day) -> ERASED (7 days later).
--                      CLOSED and ERASED are written by stage 2 only.
--   deletion_mails     mails still to be sent: which request, what about, and
--                      the login id it goes to. No address, name or text: they
--                      are read when the mail is handed to the sender.
--   deletion_codes     the 6-digit codes of the public page. Email, connection
--                      and code are kept only as keyed hashes (the key is a
--                      secret of the edge function and never reaches this
--                      database).
--
-- HOW LONG ROWS STAY (deletion_housekeeping, once an hour)
--   deletion_codes     25 hours (the daily limit looks back 24)
--   deletion_mails     gone the moment the mail is accepted; one that cannot be
--                      sent is tried for 7 days, then removed and counted in
--                      deletion_requests.mails_failed
--   deletion_requests  taken back: 90 days. Waiting, closed and erased stay: an
--                      erased row is the proof, and says what to erase again
--                      after an old backup of the database is restored.
--
-- WHO
--   Owner = an active login with OWNER in its roles (the rule of 20270213).
--   Any owner may ask for the shop and any owner may take that back; all are
--   told. A staff login may ask for itself only; the owners are told. An owner
--   may ask for only their own login while another active owner stays. A
--   platform admin cannot ask, so support looking at a shop cannot either.
--   The plan plays no part: a shop whose plan ended or that is on hold can ask.
--
-- deletion_requests has a tenant_id, so it is left out of shop backups here: a
-- restore must neither remove a request nor bring an old one back. It is not a
-- shop table and needs no restore guard. No shop table changes, no trigger.
--
-- Undo: supabase/tests/deletion_requests_undo.sql
-- ============================================================================

SET LOCAL lock_timeout = '10s';

CREATE TABLE public.deletion_requests (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  kind           text NOT NULL CHECK (kind IN ('SHOP', 'LOGIN')),
  tenant_id      uuid REFERENCES public.tenants(id),   -- null: a login that has no shop
  asked_by       text NOT NULL,                        -- users.id; for LOGIN also what goes
  source         text NOT NULL CHECK (source IN ('APP', 'WEB', 'PAGE')),
  op_id          uuid NOT NULL UNIQUE,                 -- one press; sent again it changes nothing
  asked_at       timestamptz NOT NULL DEFAULT now(),
  due_on         date NOT NULL,
  state          text NOT NULL DEFAULT 'WAITING' CHECK (state IN ('WAITING', 'TAKEN_BACK', 'CLOSED', 'ERASED')),
  taken_back_at  timestamptz,
  taken_back_by  text,                                 -- null: by the link in the mail
  closed_at      timestamptz,
  erase_on       date,
  erased_at      timestamptz,
  reminded_7_at  timestamptz,
  reminded_1_at  timestamptz,
  mails_failed   integer NOT NULL DEFAULT 0,
  CHECK (kind = 'LOGIN' OR tenant_id IS NOT NULL),
  CHECK ((state = 'TAKEN_BACK') = (taken_back_at IS NOT NULL)),
  CHECK ((state IN ('CLOSED', 'ERASED')) = (closed_at IS NOT NULL)),
  CHECK ((closed_at IS NULL) = (erase_on IS NULL)),
  CHECK ((state = 'ERASED') = (erased_at IS NOT NULL))
);
CREATE UNIQUE INDEX deletion_requests_one_per_shop  ON public.deletion_requests (tenant_id)
  WHERE kind = 'SHOP' AND state IN ('WAITING', 'CLOSED');
CREATE UNIQUE INDEX deletion_requests_one_per_login ON public.deletion_requests (asked_by)
  WHERE kind = 'LOGIN' AND state IN ('WAITING', 'CLOSED');
CREATE INDEX deletion_requests_asked_by_idx ON public.deletion_requests (asked_by, asked_at);
CREATE INDEX deletion_requests_tenant_idx   ON public.deletion_requests (tenant_id);

CREATE TABLE public.deletion_mails (
  id               bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  request_id       uuid NOT NULL REFERENCES public.deletion_requests(id) ON DELETE CASCADE,
  kind             text NOT NULL CHECK (kind IN ('ASKED', 'TAKEN_BACK', 'IN_7_DAYS', 'IN_1_DAY')),
  to_login         text,                               -- users.id; null: our own copy
  created_at       timestamptz NOT NULL DEFAULT now(),
  attempts         integer NOT NULL DEFAULT 0,
  claimed_at       timestamptz,
  next_attempt_at  timestamptz NOT NULL DEFAULT now(),
  last_error       text,
  UNIQUE NULLS NOT DISTINCT (request_id, kind, to_login)
);

CREATE TABLE public.deletion_codes (
  ticket      uuid PRIMARY KEY DEFAULT gen_random_uuid(),   -- the page holds it: no one else can use up its tries
  email_hash  text NOT NULL,
  ip_hash     text NOT NULL,
  code_hash   text NOT NULL,
  login_id    text,                                         -- null: nothing was mailed
  created_at  timestamptz NOT NULL DEFAULT now(),
  tries       integer NOT NULL DEFAULT 0
);
CREATE INDEX deletion_codes_created_idx ON public.deletion_codes (created_at);
CREATE INDEX deletion_codes_email_idx   ON public.deletion_codes (email_hash, created_at);
CREATE INDEX deletion_codes_ip_idx      ON public.deletion_codes (ip_hash, created_at);
CREATE INDEX deletion_codes_mailed_idx  ON public.deletion_codes (created_at) WHERE login_id IS NOT NULL;

ALTER TABLE public.deletion_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.deletion_mails    ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.deletion_codes    ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.deletion_requests, public.deletion_mails, public.deletion_codes FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.deletion_requests, public.deletion_mails TO service_role;

COMMENT ON TABLE public.deletion_requests IS 'Requests to delete a shop or a login (20270308). Deletes nothing by itself.';
COMMENT ON TABLE public.deletion_mails    IS 'Mails about deletion requests still to be sent (20270308). A sent mail has no row.';
COMMENT ON TABLE public.deletion_codes    IS 'Codes of the public delete-account page, hashed, for 25 hours (20270308).';

-- ── keep the requests out of shop backups ───────────────────────────────────
-- Anchored on the live body, so whatever the list holds today is kept.
DO $p$
DECLARE
  v_src text;
  v_old text := E'\n  ]::text[]';
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc WHERE proname = 'shop_backup_excluded' AND pronamespace = 'public'::regnamespace;
  IF v_src IS NULL OR (length(v_src) - length(replace(v_src, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION '20270308: anchor not found exactly once in shop_backup_excluded; nothing changed';
  END IF;
  EXECUTE format($f$CREATE OR REPLACE FUNCTION public.shop_backup_excluded()
RETURNS text[] LANGUAGE sql IMMUTABLE AS %L$f$, replace(v_src, v_old, ', ''deletion_requests''' || v_old));
  IF EXISTS (SELECT 1 FROM public.shop_backup_tables() WHERE table_name LIKE 'deletion\_%') THEN
    RAISE EXCEPTION '20270308: the deletion tables must not be part of a shop backup';
  END IF;
END $p$;

-- ── small helpers ───────────────────────────────────────────────────────────

CREATE FUNCTION public._deletion_today() RETURNS date
LANGUAGE sql STABLE SET search_path = public AS $f$ SELECT (now() AT TIME ZONE 'Asia/Kolkata')::date $f$;

-- The shop's logins that count as active owners (the rule of 20270213).
CREATE FUNCTION public._deletion_owners(p_tenant_id uuid) RETURNS SETOF text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $f$
  SELECT u.id FROM public.users u
   WHERE u.tenant_id = p_tenant_id AND u.roles @> ARRAY['OWNER']::text[] AND u.deleted_at IS NULL
     AND upper(regexp_replace(coalesce(u.status, ''), '\s', '', 'g')) <> 'INACTIVE'
$f$;

-- The name the shop knows itself by: its profile's, else its account's.
CREATE FUNCTION public._deletion_shop_name(p_tenant_id uuid) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $f$
  SELECT COALESCE(
    (SELECT NULLIF(btrim(b.name), '') FROM public.business_profile b WHERE b.tenant_id = p_tenant_id AND b.deleted_at IS NULL LIMIT 1),
    (SELECT NULLIF(btrim(t.name), '') FROM public.tenants t WHERE t.id = p_tenant_id))
$f$;

CREATE FUNCTION public._deletion_same_name(a text, b text) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = public AS $f$
  SELECT COALESCE(btrim(a), '') <> '' AND lower(regexp_replace(btrim(a), '\s+', ' ', 'g')) = lower(regexp_replace(btrim(b), '\s+', ' ', 'g'))
$f$;

-- One mail for each person concerned, and our own copy. LOGIN: that login and
-- the shop's owners. SHOP: the owners.
CREATE FUNCTION public._deletion_tell(p_request public.deletion_requests, p_kind text) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path = public AS $f$
  INSERT INTO public.deletion_mails (request_id, kind, to_login)
  SELECT p_request.id, p_kind, w.who FROM (
    SELECT o AS who FROM public._deletion_owners(p_request.tenant_id) o
    UNION SELECT p_request.asked_by
    UNION SELECT NULL) w
  ON CONFLICT DO NOTHING
$f$;

-- A request as a screen shows it to p_login.
CREATE FUNCTION public._deletion_view(r public.deletion_requests, p_login text) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $f$
  SELECT jsonb_build_object(
    'id', r.id, 'kind', r.kind, 'state', r.state,
    'asked_on', (r.asked_at AT TIME ZONE 'Asia/Kolkata')::date, 'due_on', r.due_on,
    'asked_by_name', (SELECT u.name FROM public.users u WHERE u.id = r.asked_by),
    'mine', r.asked_by = p_login,
    'can_take_back', r.state = 'WAITING' AND CASE r.kind
        WHEN 'LOGIN' THEN r.asked_by = p_login
        ELSE EXISTS (SELECT 1 FROM public._deletion_owners(r.tenant_id) o WHERE o = p_login) END)
$f$;

-- An answer for a request that is there already. Only one that is waiting is ok:
-- nobody is told "your shop will be deleted" about a request that was taken
-- back, or for a press or a code that asked for the other kind.
CREATE FUNCTION public._deletion_there(r public.deletion_requests, p_login text, p_kind text) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $f$
  SELECT CASE
    WHEN r.kind <> p_kind THEN jsonb_build_object('ok', false, 'code', 'USED',
      'message', 'This was already used for another request. Start again.')
    WHEN r.state = 'WAITING' THEN jsonb_build_object('ok', true, 'already', true, 'request', public._deletion_view(r, p_login))
    WHEN r.state = 'TAKEN_BACK' THEN jsonb_build_object('ok', false, 'code', 'TAKEN_BACK',
      'message', 'This request was taken back. Start again if you still want it.')
    ELSE jsonb_build_object('ok', false, 'code', 'CLOSED', 'message', 'This is closed already. Contact support.') END
$f$;

-- ── ask ─────────────────────────────────────────────────────────────────────
-- For request_deletion (the caller) and the public page (a login whose code was
-- right). Never raises for something a person can put right: {ok: false, code,
-- message}. {ok: true, already, request} otherwise; already = no new request.
CREATE FUNCTION public._deletion_ask(p_login text, p_kind text, p_shop_name text, p_op_id uuid, p_source text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $f$
DECLARE
  u        public.users%ROWTYPE;
  r        public.deletion_requests%ROWTYPE;
  v_active boolean;
  v_owner  boolean;
  v_shop   uuid;
BEGIN
  IF p_login IS NULL OR p_op_id IS NULL OR p_kind IS NULL OR p_kind NOT IN ('SHOP', 'LOGIN') THEN
    RAISE EXCEPTION 'deletion request: login, kind and op id are needed';
  END IF;

  -- the same press again: what became of it
  SELECT * INTO r FROM public.deletion_requests WHERE op_id = p_op_id;
  IF FOUND THEN
    IF r.asked_by <> p_login THEN RAISE EXCEPTION 'deletion request: op id in use'; END IF;
    RETURN public._deletion_there(r, p_login, p_kind);
  END IF;

  SELECT * INTO u FROM public.users WHERE id = p_login;
  IF u.roles @> ARRAY['GLOBAL_ADMIN']::text[] THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SUPPORT_LOGIN', 'message', 'A support login cannot be deleted here.');
  END IF;
  -- the shop, unless it is gone already. Locked: two owners asking for their own
  -- logins at the same moment must not leave the shop without one. NO KEY UPDATE
  -- does not hold up bills being saved.
  SELECT t.id INTO v_shop FROM public.tenants t WHERE t.id = u.tenant_id AND t.deleted_at IS NULL FOR NO KEY UPDATE;
  v_active := u.id IS NOT NULL AND u.deleted_at IS NULL AND upper(regexp_replace(coalesce(u.status, ''), '\s', '', 'g')) <> 'INACTIVE';
  v_owner  := v_shop IS NOT NULL AND v_active AND COALESCE(u.roles @> ARRAY['OWNER']::text[], false);

  IF p_kind = 'SHOP' AND NOT v_owner THEN
    RETURN jsonb_build_object('ok', false, 'code', 'OWNER_ONLY',
      'message', 'Only the shop owner can delete the shop. You can delete your own login.');
  END IF;

  -- one is waiting already: that one, whoever asked
  SELECT * INTO r FROM public.deletion_requests d
   WHERE d.kind = p_kind AND d.state IN ('WAITING', 'CLOSED')
     AND CASE p_kind WHEN 'SHOP' THEN d.tenant_id = v_shop ELSE d.asked_by = p_login END;
  IF FOUND THEN
    RETURN public._deletion_there(r, p_login, p_kind);
  END IF;

  IF p_kind = 'SHOP' AND NOT (public._deletion_same_name(p_shop_name, public._deletion_shop_name(v_shop))
       OR public._deletion_same_name(p_shop_name, (SELECT t.name FROM public.tenants t WHERE t.id = v_shop))) THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SHOP_NAME', 'message', 'The shop name does not match. Type it as it is in the app.');
  END IF;
  IF p_kind = 'LOGIN' AND v_owner AND NOT EXISTS (
       SELECT 1 FROM public._deletion_owners(v_shop) o
        WHERE o <> p_login AND NOT EXISTS (SELECT 1 FROM public.deletion_requests d
                WHERE d.kind = 'LOGIN' AND d.asked_by = o AND d.state IN ('WAITING', 'CLOSED'))) THEN
    RETURN jsonb_build_object('ok', false, 'code', 'LAST_OWNER',
      'message', 'You are the only owner of this shop. Make another login an owner first, or delete the whole shop.');
  END IF;
  -- asking and taking back over and over would mail the other owners each time
  IF (SELECT count(*) FROM public.deletion_requests d WHERE d.asked_by = p_login AND d.asked_at > now() - interval '24 hours') >= 5 THEN
    RETURN jsonb_build_object('ok', false, 'code', 'TOO_MANY', 'message', 'Too many requests today. Try again tomorrow.');
  END IF;

  INSERT INTO public.deletion_requests (kind, tenant_id, asked_by, source, op_id, due_on)
  VALUES (p_kind, v_shop, p_login, p_source, p_op_id, public._deletion_today() + 30)
  ON CONFLICT DO NOTHING
  RETURNING * INTO r;
  IF NOT FOUND THEN
    -- another request for the same thing landed since the look above
    SELECT * INTO r FROM public.deletion_requests d
     WHERE d.op_id = p_op_id
        OR (d.kind = p_kind AND d.state IN ('WAITING', 'CLOSED')
            AND CASE p_kind WHEN 'SHOP' THEN d.tenant_id = v_shop ELSE d.asked_by = p_login END)
     ORDER BY (d.op_id = p_op_id) DESC LIMIT 1;
    IF NOT FOUND THEN
      RETURN jsonb_build_object('ok', false, 'code', 'TRY_AGAIN', 'message', 'Something changed just now. Look again and retry.');
    END IF;
    RETURN public._deletion_there(r, p_login, p_kind);
  END IF;
  PERFORM public._deletion_tell(r, 'ASKED');
  RETURN jsonb_build_object('ok', true, 'already', false, 'request', public._deletion_view(r, p_login));
END $f$;

CREATE FUNCTION public.request_deletion(p_kind text, p_op_id uuid, p_shop_name text DEFAULT NULL, p_source text DEFAULT 'APP')
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $f$
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501'; END IF;
  -- a session that outlived its login being switched off
  IF EXISTS (SELECT 1 FROM public.users u WHERE u.id = (auth.uid())::text
              AND (u.deleted_at IS NOT NULL OR upper(regexp_replace(coalesce(u.status, ''), '\s', '', 'g')) = 'INACTIVE')) THEN
    RAISE EXCEPTION 'This login is switched off' USING ERRCODE = '42501';
  END IF;
  IF p_source IS NULL OR p_source NOT IN ('APP', 'WEB') THEN RAISE EXCEPTION 'deletion request: bad source'; END IF;
  RETURN public._deletion_ask((auth.uid())::text, p_kind, p_shop_name, p_op_id, p_source);
END $f$;

-- ── see ─────────────────────────────────────────────────────────────────────
-- What the caller's Settings row and sheet need. Staff see their own request
-- only; the owners see the shop's request and which of their staff have asked.
CREATE FUNCTION public.my_deletion_state()
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $f$
DECLARE
  v_me    text := (auth.uid())::text;
  u       public.users%ROWTYPE;
  v_shop  uuid;
  v_owner boolean;
BEGIN
  IF v_me IS NULL THEN RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501'; END IF;
  SELECT * INTO u FROM public.users WHERE id = v_me;
  IF u.id IS NOT NULL AND (u.deleted_at IS NOT NULL OR upper(regexp_replace(coalesce(u.status, ''), '\s', '', 'g')) = 'INACTIVE') THEN
    RAISE EXCEPTION 'This login is switched off' USING ERRCODE = '42501';
  END IF;
  SELECT t.id INTO v_shop FROM public.tenants t WHERE t.id = u.tenant_id AND t.deleted_at IS NULL;
  v_owner := v_shop IS NOT NULL AND EXISTS (SELECT 1 FROM public._deletion_owners(v_shop) o WHERE o = v_me);
  RETURN jsonb_build_object(
    'role', CASE WHEN u.roles @> ARRAY['GLOBAL_ADMIN']::text[] THEN 'SUPPORT' WHEN v_owner THEN 'OWNER'
                 WHEN v_shop IS NOT NULL THEN 'STAFF' ELSE 'NO_SHOP' END,
    'shop_name', public._deletion_shop_name(v_shop),
    'login', (SELECT public._deletion_view(d, v_me) FROM public.deletion_requests d
               WHERE d.kind = 'LOGIN' AND d.asked_by = v_me AND d.state IN ('WAITING', 'CLOSED')),
    'shop', CASE WHEN v_owner THEN (SELECT public._deletion_view(d, v_me) FROM public.deletion_requests d
               WHERE d.kind = 'SHOP' AND d.tenant_id = v_shop AND d.state IN ('WAITING', 'CLOSED')) END,
    'staff', CASE WHEN v_owner THEN (SELECT COALESCE(jsonb_agg(public._deletion_view(d, v_me) ORDER BY d.due_on, d.id), '[]'::jsonb)
               FROM public.deletion_requests d
              WHERE d.kind = 'LOGIN' AND d.tenant_id = v_shop AND d.asked_by <> v_me AND d.state IN ('WAITING', 'CLOSED')) ELSE '[]'::jsonb END);
END $f$;

-- ── take back ───────────────────────────────────────────────────────────────
-- p_login null: by the link in our mail (the edge function has checked it).
CREATE FUNCTION public._deletion_take_back(p_request_id uuid, p_login text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $f$
DECLARE r public.deletion_requests%ROWTYPE;
BEGIN
  SELECT * INTO r FROM public.deletion_requests WHERE id = p_request_id FOR UPDATE;
  -- someone else's request is answered like one that does not exist
  IF NOT FOUND OR (p_login IS NOT NULL AND NOT CASE r.kind
       WHEN 'LOGIN' THEN r.asked_by = p_login
       ELSE EXISTS (SELECT 1 FROM public._deletion_owners(r.tenant_id) o WHERE o = p_login) END) THEN
    RETURN jsonb_build_object('ok', false, 'code', 'NOT_FOUND', 'message', 'There is no request to take back.');
  END IF;
  IF r.state = 'TAKEN_BACK' THEN
    RETURN jsonb_build_object('ok', true, 'already', true, 'kind', r.kind);
  END IF;
  IF r.state <> 'WAITING' THEN
    RETURN jsonb_build_object('ok', false, 'code', 'TOO_LATE', 'message', 'The day has passed. Contact support.');
  END IF;
  UPDATE public.deletion_requests SET state = 'TAKEN_BACK', taken_back_at = now(), taken_back_by = p_login
   WHERE id = r.id RETURNING * INTO r;
  DELETE FROM public.deletion_mails WHERE request_id = r.id;   -- "will be deleted" must not arrive after this
  PERFORM public._deletion_tell(r, 'TAKEN_BACK');
  RETURN jsonb_build_object('ok', true, 'already', false, 'kind', r.kind);
END $f$;

CREATE FUNCTION public.take_back_deletion(p_request_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $f$
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501'; END IF;
  IF EXISTS (SELECT 1 FROM public.users u WHERE u.id = (auth.uid())::text
              AND (u.deleted_at IS NOT NULL OR upper(regexp_replace(coalesce(u.status, ''), '\s', '', 'g')) = 'INACTIVE')) THEN
    RAISE EXCEPTION 'This login is switched off' USING ERRCODE = '42501';
  END IF;
  RETURN public._deletion_take_back(p_request_id, (auth.uid())::text);
END $f$;

CREATE FUNCTION public.deletion_take_back_by_link(p_request_id uuid)
RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path = public AS $f$ SELECT public._deletion_take_back(p_request_id, NULL) $f$;

-- ── the public page's code ──────────────────────────────────────────────────
-- {status: ok, ticket, send, held}: send and held are for the edge function
-- only, never for the page. An email with no login gets a row and a ticket like
-- any other, so the answer, the limits and the work done are the same for both.
--   minute      one code a minute for an email
--   day         5 in 24 hours for an email. A stranger can use these up for
--               someone else, so each mail also has a link that works for a day
--               whatever a stranger does: whoever is told "day" has one.
--   connection  10 in an hour from one connection
-- Codes go to at most 200 people in 24 hours. Past that the answer is still ok,
-- nothing is mailed (held), and our log says so: any other answer would tell
-- that the email has a login.
CREATE FUNCTION public.deletion_code_start(p_email text, p_email_hash text, p_ip_hash text, p_code_hash text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $f$
DECLARE
  v_now   timestamptz;
  v_held  boolean;
  v_login text;
  v_id    uuid;
BEGIN
  IF COALESCE(p_email, '') = '' OR COALESCE(p_email_hash, '') = '' OR COALESCE(p_ip_hash, '') = '' OR COALESCE(p_code_hash, '') = '' THEN
    RAISE EXCEPTION 'deletion code: a value is missing';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('deletion_code', 0));
  v_now := clock_timestamp();
  IF EXISTS (SELECT 1 FROM public.deletion_codes c WHERE c.email_hash = p_email_hash AND c.created_at > v_now - interval '1 minute') THEN
    RETURN jsonb_build_object('status', 'minute');
  ELSIF (SELECT count(*) FROM public.deletion_codes c WHERE c.email_hash = p_email_hash AND c.created_at > v_now - interval '24 hours') >= 5 THEN
    RETURN jsonb_build_object('status', 'day');
  ELSIF (SELECT count(*) FROM public.deletion_codes c WHERE c.ip_hash = p_ip_hash AND c.created_at > v_now - interval '1 hour') >= 10 THEN
    RETURN jsonb_build_object('status', 'connection');
  END IF;

  -- the sign-in record keeps emails in small letters. min() does the same work
  -- whether or not there is one
  SELECT min(a.id::text) INTO v_login FROM auth.users a WHERE a.email = lower(btrim(p_email));
  v_held := (SELECT count(DISTINCT c.login_id) FROM public.deletion_codes c
              WHERE c.login_id IS NOT NULL AND c.login_id IS DISTINCT FROM v_login AND c.created_at > v_now - interval '24 hours') >= 200
            AND v_login IS NOT NULL
            AND NOT EXISTS (SELECT 1 FROM public.deletion_codes c WHERE c.login_id = v_login AND c.created_at > v_now - interval '24 hours');
  IF v_held THEN v_login := NULL; END IF;
  INSERT INTO public.deletion_codes (email_hash, ip_hash, code_hash, login_id, created_at)
  VALUES (p_email_hash, p_ip_hash, p_code_hash, v_login, v_now) RETURNING ticket INTO v_id;
  RETURN jsonb_build_object('status', 'ok', 'ticket', v_id, 'send', v_login IS NOT NULL, 'held', v_held);
END $f$;

-- 'wrong' for a wrong code, one over 10 minutes old, more than 5 tries, an
-- unknown ticket and an email with no login: the page says one thing for all.
-- p_by_link: the link in the mail. The edge function has checked its signature,
-- which only the mail holds, so no code or tries: good for 24 hours.
-- A right code may be sent again (a lost answer, or the shop name put right):
-- the ticket is the op id, so it makes one request at most.
CREATE FUNCTION public.deletion_code_confirm(p_ticket uuid, p_email_hash text, p_code_hash text, p_kind text, p_shop_name text, p_by_link boolean DEFAULT false)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $f$
DECLARE
  c   public.deletion_codes%ROWTYPE;
  v   jsonb;
BEGIN
  SELECT * INTO c FROM public.deletion_codes WHERE ticket = p_ticket FOR UPDATE;
  IF NOT FOUND OR c.created_at <= clock_timestamp() - (CASE WHEN p_by_link THEN interval '24 hours' ELSE interval '10 minutes' END) THEN
    RETURN jsonb_build_object('status', 'wrong');
  END IF;
  IF p_by_link THEN
    IF c.login_id IS NULL THEN RETURN jsonb_build_object('status', 'wrong'); END IF;
  ELSIF c.tries >= 5 THEN
    RETURN jsonb_build_object('status', 'wrong');
  ELSIF c.login_id IS NULL OR c.email_hash IS DISTINCT FROM p_email_hash OR c.code_hash IS DISTINCT FROM p_code_hash THEN
    UPDATE public.deletion_codes SET tries = tries + 1 WHERE ticket = c.ticket;
    RETURN jsonb_build_object('status', 'wrong');
  END IF;
  v := public._deletion_ask(c.login_id, p_kind, p_shop_name, c.ticket, 'PAGE');
  IF (v->>'ok')::boolean THEN
    RETURN jsonb_build_object('status', 'ok', 'kind', v->'request'->'kind', 'due_on', v->'request'->'due_on', 'state', v->'request'->'state',
      'shop_name', CASE WHEN p_kind = 'SHOP' THEN (SELECT public._deletion_shop_name(u.tenant_id) FROM public.users u WHERE u.id = c.login_id) END);
  END IF;
  RETURN jsonb_build_object('status', 'refused', 'code', v->'code', 'message', v->'message');
END $f$;

-- ── mails ───────────────────────────────────────────────────────────────────
-- Hands out what to send now, with the address and names read at this moment.
-- One sender at a time holds a mail (5 minutes). The address is the one in the
-- sign-in record; users.email is typed by hand and may be someone else's. A login
-- with none has its mail removed and counted.
--
-- Lock order, here and in the hourly job: the request, then its mails, as the
-- take back does. A request someone else holds is left for the next run.
CREATE FUNCTION public.deletion_mails_due(p_limit integer DEFAULT 20)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $f$
DECLARE
  m     record;
  r     public.deletion_requests%ROWTYPE;
  v_to  text;
  v_out jsonb := '[]'::jsonb;
BEGIN
  FOR m IN
    SELECT d.id, d.request_id FROM public.deletion_mails d
     WHERE d.next_attempt_at <= now() AND (d.claimed_at IS NULL OR d.claimed_at <= now() - interval '5 minutes')
     ORDER BY d.id LIMIT greatest(1, least(COALESCE(p_limit, 20), 50))
  LOOP
    SELECT * INTO r FROM public.deletion_requests WHERE id = m.request_id FOR NO KEY UPDATE SKIP LOCKED;
    CONTINUE WHEN NOT FOUND;
    SELECT * INTO m FROM public.deletion_mails d
     WHERE d.id = m.id AND d.next_attempt_at <= now() AND (d.claimed_at IS NULL OR d.claimed_at <= now() - interval '5 minutes')
       FOR UPDATE SKIP LOCKED;
    CONTINUE WHEN NOT FOUND;
    v_to := NULL;
    IF m.to_login IS NOT NULL THEN
      SELECT NULLIF(btrim(a.email), '') INTO v_to FROM auth.users a
       WHERE a.id = CASE WHEN m.to_login ~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' THEN m.to_login::uuid END;
      IF v_to IS NULL OR position('@' IN v_to) = 0 THEN
        DELETE FROM public.deletion_mails WHERE id = m.id;
        UPDATE public.deletion_requests SET mails_failed = mails_failed + 1 WHERE id = r.id;
        CONTINUE;
      END IF;
    END IF;
    UPDATE public.deletion_mails SET claimed_at = now(), attempts = attempts + 1 WHERE id = m.id;
    v_out := v_out || (jsonb_build_object(
      'mail_id', m.id, 'kind', m.kind, 'request_id', r.id, 'request_kind', r.kind, 'due_on', r.due_on,
      'ours', m.to_login IS NULL)
      -- our own copy carries no name and no address
      || CASE WHEN m.to_login IS NULL THEN '{}'::jsonb ELSE jsonb_build_object(
        'to', v_to, 'mine', m.to_login = r.asked_by,
        'shop_name', public._deletion_shop_name(r.tenant_id),
        'asked_by_name', (SELECT u.name FROM public.users u WHERE u.id = r.asked_by),
        'can_take_back', (public._deletion_view(r, m.to_login)->'can_take_back')) END);
  END LOOP;
  RETURN v_out;
END $f$;

-- Sent: the row goes. Not sent: tried again after 10 minutes, doubling to 6
-- hours. Whatever looks like an address is taken out of the reason.
CREATE FUNCTION public.deletion_mail_result(p_mail_id bigint, p_ok boolean, p_error text DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $f$
BEGIN
  IF p_ok THEN
    DELETE FROM public.deletion_mails WHERE id = p_mail_id;
  ELSE
    UPDATE public.deletion_mails
       SET claimed_at = NULL,
           last_error = left(regexp_replace(COALESCE(NULLIF(p_error, ''), 'unknown error'), '[^\s@<>"'']+@[^\s@<>"'']+', '(address)', 'g'), 500),
           next_attempt_at = now() + least(interval '6 hours', make_interval(mins => 10 * power(2, least(attempts, 7) - 1)::int))
     WHERE id = p_mail_id;
  END IF;
END $f$;

CREATE FUNCTION public._deletion_mails_waiting() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $f$
  SELECT EXISTS (SELECT 1 FROM public.deletion_mails d
    WHERE d.next_attempt_at <= now() AND (d.claimed_at IS NULL OR d.claimed_at <= now() - interval '5 minutes'))
$f$;

-- ── once an hour: reminders, and rows past their time ───────────────────────
CREATE FUNCTION public.deletion_housekeeping()
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $f$
DECLARE
  r       public.deletion_requests%ROWTYPE;
  v_today date := public._deletion_today();
  v_kind  text;
  v_n     integer;
BEGIN
  DELETE FROM public.deletion_codes WHERE created_at <= now() - interval '25 hours';
  FOR r IN SELECT * FROM public.deletion_requests d
            WHERE d.state = 'WAITING' AND d.due_on BETWEEN v_today AND v_today + 7
              AND d.reminded_1_at IS NULL AND (d.reminded_7_at IS NULL OR d.due_on <= v_today + 1)
            FOR UPDATE SKIP LOCKED LOOP
    v_kind := CASE WHEN r.due_on <= v_today + 1 THEN 'IN_1_DAY' ELSE 'IN_7_DAYS' END;
    UPDATE public.deletion_requests
       SET reminded_7_at = COALESCE(reminded_7_at, now()), reminded_1_at = CASE WHEN v_kind = 'IN_1_DAY' THEN now() END
     WHERE id = r.id;
    PERFORM public._deletion_tell(r, v_kind);
  END LOOP;

  FOR r IN SELECT * FROM public.deletion_requests d
            WHERE EXISTS (SELECT 1 FROM public.deletion_mails m WHERE m.request_id = d.id AND m.created_at <= now() - interval '7 days')
            FOR UPDATE SKIP LOCKED LOOP
    DELETE FROM public.deletion_mails WHERE request_id = r.id AND created_at <= now() - interval '7 days';
    GET DIAGNOSTICS v_n = ROW_COUNT;
    UPDATE public.deletion_requests SET mails_failed = mails_failed + v_n WHERE id = r.id;
  END LOOP;
  DELETE FROM public.deletion_requests WHERE id IN (SELECT d.id FROM public.deletion_requests d
    WHERE d.state = 'TAKEN_BACK' AND d.taken_back_at <= now() - interval '90 days' FOR UPDATE SKIP LOCKED);
END $f$;

CREATE FUNCTION public.deletion_cron_secret_ok(p_secret text) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $f$
  SELECT p_secret IS NOT NULL AND length(p_secret) >= 32 AND EXISTS (
    SELECT 1 FROM vault.decrypted_secrets WHERE name = 'account_deletion_cron_secret' AND decrypted_secret = p_secret)
$f$;

-- ── who may call what ───────────────────────────────────────────────────────
DO $g$
DECLARE f record;
BEGIN
  FOR f IN SELECT p.oid::regprocedure AS sig, p.proname FROM pg_proc p
            WHERE p.pronamespace = 'public'::regnamespace
              AND (p.proname LIKE 'deletion\_%' OR p.proname LIKE '\_deletion\_%'
                   OR p.proname IN ('request_deletion', 'my_deletion_state', 'take_back_deletion')) LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated, service_role', f.sig);
    IF f.proname IN ('request_deletion', 'my_deletion_state', 'take_back_deletion') THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', f.sig);
    ELSIF f.proname LIKE 'deletion\_%' THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f.sig);
    END IF;
  END LOOP;
END $g$;

-- ── jobs ────────────────────────────────────────────────────────────────────
-- The mail job does nothing until account_deletion_url is in the vault.
DO $cron$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') AND EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_net') THEN
    PERFORM cron.schedule('deletion-housekeeping', '17 * * * *', 'SELECT public.deletion_housekeeping()');
    PERFORM cron.schedule('deletion-mails', '*/5 * * * *', $job$
      select net.http_post(
        url := (select decrypted_secret from vault.decrypted_secrets where name = 'account_deletion_url'),
        headers := jsonb_build_object(
          'Content-Type', 'application/json',
          'x-cron-secret', coalesce((select decrypted_secret from vault.decrypted_secrets where name = 'account_deletion_cron_secret'), '')),
        body := '{"action":"cron"}'::jsonb,
        timeout_milliseconds := 5000)
      where exists (select 1 from vault.decrypted_secrets where name = 'account_deletion_url')
        and public._deletion_mails_waiting();
      $job$);
  ELSE
    RAISE NOTICE 'pg_cron / pg_net missing: the deletion jobs are not scheduled';
  END IF;
END $cron$;

NOTIFY pgrst, 'reload schema';
