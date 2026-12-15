-- ============================================================================
-- Record the payroll and staff-advance functions as production runs them
-- ============================================================================
--
-- History, not a change. These functions run on production but no migration
-- in this repo creates them (they were applied straight to the database).
-- This file re-creates each exactly as production has it, in the style of
-- 20270197_record_convert_sale_to_invoice. Functions only: the tables,
-- views and triggers they use are not created here (see the PR).
--
-- Needs (not in any migration): tables staff_advances, staff_advance_entries,
-- payroll, employees, expenses, accounts, account_transactions, users;
-- views staff_advance_status, staff_advance_balances.
--
-- Production on 14 Dec 2026 (read from its catalog, pg_get_functiondef):
--   public.can_edit_payroll()
--     prosrc md5 b4bee1644f4d61ce1b4b13dc315c24e1; sql; STABLE; SECURITY DEFINER; settings {search_path=public}; owner postgres
--     proacl {authenticated=X/postgres,postgres=X/postgres,service_role=X/postgres}
--   public._payroll_run_guard(uuid)
--     prosrc md5 13150466e11a0c6055f47ba756cfc80d; plpgsql; STABLE; SECURITY DEFINER; settings {search_path=public}; owner postgres
--     proacl {postgres=X/postgres,service_role=X/postgres}
--   public._staff_advance_guard(uuid)
--     prosrc md5 0daab6d53054daba5c7c0e0a75dbea0f; plpgsql; STABLE; SECURITY DEFINER; settings {search_path=public}; owner postgres
--     proacl {postgres=X/postgres,service_role=X/postgres}
--   public._staff_advance_json(text)
--     prosrc md5 0fa400c75d7f0bcce5570b3e4c4b121e; sql; STABLE; SECURITY DEFINER; settings {search_path=public}; owner postgres
--     proacl {postgres=X/postgres,service_role=X/postgres}
--   public._staff_advance_post_given(text)
--     prosrc md5 5e9be0428e121254c9e3e6d764f97717; plpgsql; VOLATILE; SECURITY DEFINER; settings {search_path=public}; owner postgres
--     proacl {postgres=X/postgres,service_role=X/postgres}
--   public._staff_advance_refresh_status(uuid,text[])
--     prosrc md5 7afe2f70ca7d6acaca540d3c62d0dd22; sql; VOLATILE; SECURITY DEFINER; settings {search_path=public}; owner postgres
--     proacl {postgres=X/postgres,service_role=X/postgres}
--   public.give_staff_advance(uuid,text,text,numeric,text,date,numeric,text)
--     prosrc md5 33fece3eb77af79b7ccecd6a249c34dd; plpgsql; VOLATILE; SECURITY DEFINER; settings {search_path=public}; owner postgres
--     proacl {authenticated=X/postgres,postgres=X/postgres,service_role=X/postgres}
--   public.update_staff_advance(uuid,text,numeric,text,date,numeric,text)
--     prosrc md5 732dfcc88d7d715fd8d0308368626280; plpgsql; VOLATILE; SECURITY DEFINER; settings {search_path=public}; owner postgres
--     proacl {authenticated=X/postgres,postgres=X/postgres,service_role=X/postgres}
--   public.cancel_staff_advance(uuid,text)
--     prosrc md5 6b82318397ca42743f3fdebf0a226fa9; plpgsql; VOLATILE; SECURITY DEFINER; settings {search_path=public}; owner postgres
--     proacl {authenticated=X/postgres,postgres=X/postgres,service_role=X/postgres}
--   public.settle_staff_advance(uuid,text,text,text,numeric,text,date)
--     prosrc md5 d1fe0d4edfa2dbe26891fcfc2dc67bc5; plpgsql; VOLATILE; SECURITY DEFINER; settings {search_path=public}; owner postgres
--     proacl {authenticated=X/postgres,postgres=X/postgres,service_role=X/postgres}
--   public.delete_payroll_run(uuid,text)
--     prosrc md5 fd6dbc3ae8fffa31c7532ac05e5144f9; plpgsql; VOLATILE; SECURITY DEFINER; settings {search_path=public}; owner postgres
--     proacl {authenticated=X/postgres,postgres=X/postgres,service_role=X/postgres}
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
    ('can_edit_payroll', 'public.can_edit_payroll()', 'b4bee1644f4d61ce1b4b13dc315c24e1'),
    ('_payroll_run_guard', 'public._payroll_run_guard(uuid)', '13150466e11a0c6055f47ba756cfc80d'),
    ('_staff_advance_guard', 'public._staff_advance_guard(uuid)', '0daab6d53054daba5c7c0e0a75dbea0f'),
    ('_staff_advance_json', 'public._staff_advance_json(text)', '0fa400c75d7f0bcce5570b3e4c4b121e'),
    ('_staff_advance_post_given', 'public._staff_advance_post_given(text)', '5e9be0428e121254c9e3e6d764f97717'),
    ('_staff_advance_refresh_status', 'public._staff_advance_refresh_status(uuid,text[])', '7afe2f70ca7d6acaca540d3c62d0dd22'),
    ('give_staff_advance', 'public.give_staff_advance(uuid,text,text,numeric,text,date,numeric,text)', '33fece3eb77af79b7ccecd6a249c34dd'),
    ('update_staff_advance', 'public.update_staff_advance(uuid,text,numeric,text,date,numeric,text)', '732dfcc88d7d715fd8d0308368626280'),
    ('cancel_staff_advance', 'public.cancel_staff_advance(uuid,text)', '6b82318397ca42743f3fdebf0a226fa9'),
    ('settle_staff_advance', 'public.settle_staff_advance(uuid,text,text,text,numeric,text,date)', 'd1fe0d4edfa2dbe26891fcfc2dc67bc5'),
    ('delete_payroll_run', 'public.delete_payroll_run(uuid,text)', 'fd6dbc3ae8fffa31c7532ac05e5144f9')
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

CREATE OR REPLACE FUNCTION public.can_edit_payroll()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT EXISTS (
    SELECT 1 FROM public.users u
     WHERE u.id = (auth.uid())::text
       AND u.deleted_at IS NULL
       AND (
         u.roles && ARRAY['OWNER', 'GLOBAL_ADMIN']::text[]
         OR (NOT (coalesce(u.roles, '{}') && ARRAY['STAFF', 'SALES', 'INVENTORY', 'DRIVER']::text[])
             AND coalesce(u.permissions -> 'payroll' ->> 'edit', '') = 'true')
       )
  );
$function$;

ALTER FUNCTION public.can_edit_payroll() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.can_edit_payroll() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_edit_payroll() TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public._payroll_run_guard(p_tenant_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Sign in again.' USING ERRCODE = '42501';
  END IF;
  IF NOT public.has_module_access('payroll') THEN
    RAISE EXCEPTION 'Payroll is not on this shop''s plan.' USING ERRCODE = '42501';
  END IF;
  IF NOT ((COALESCE(p_tenant_id = public.current_tenant_id(), false) AND public.is_tenant_admin()) OR public.is_global_admin()) THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = '42501';
  END IF;
END $function$;

ALTER FUNCTION public._payroll_run_guard(uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public._payroll_run_guard(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._payroll_run_guard(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public._staff_advance_guard(p_tenant_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Sign in again.' USING ERRCODE = '42501';
  END IF;
  IF p_tenant_id IS NULL OR NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = '42501';
  END IF;
  IF NOT public.has_module_access('payroll') THEN
    RAISE EXCEPTION 'Payroll is not on this shop''s plan.' USING ERRCODE = '42501';
  END IF;
  IF NOT public.can_edit_payroll() THEN
    RAISE EXCEPTION 'You do not have permission to change payroll.' USING ERRCODE = '42501';
  END IF;
END $function$;

ALTER FUNCTION public._staff_advance_guard(uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public._staff_advance_guard(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._staff_advance_guard(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public._staff_advance_json(p_id text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT to_jsonb(a)
         || jsonb_build_object(
              'outstanding', coalesce(s.outstanding, 0),
              'recovered',   coalesce(s.recovered, 0),
              'collected',   coalesce(s.collected, 0),
              'written_off', coalesce(s.written_off, 0))
    FROM public.staff_advances a
    LEFT JOIN public.staff_advance_status s ON s.advance_id = a.id
   WHERE a.id = p_id;
$function$;

ALTER FUNCTION public._staff_advance_json(text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public._staff_advance_json(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._staff_advance_json(text) TO service_role;

CREATE OR REPLACE FUNCTION public._staff_advance_post_given(p_id text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_adv  public.staff_advances%ROWTYPE;
  v_acc  public.accounts%ROWTYPE;
  v_name text;
  v_jid  uuid;
BEGIN
  SELECT * INTO v_adv FROM public.staff_advances WHERE id = p_id;
  DELETE FROM public.account_transactions
   WHERE tenant_id = v_adv.tenant_id AND ref_type = 'STAFF_ADVANCE' AND ref_id = p_id;
  PERFORM public.gl_drop_source_journal(v_adv.tenant_id, 'STAFF_ADVANCE', p_id);
  IF v_adv.deleted_at IS NOT NULL OR v_adv.status = 'CANCELLED' THEN
    RETURN;
  END IF;

  SELECT * INTO v_acc FROM public.accounts WHERE id = v_adv.account_id;
  SELECT name INTO v_name FROM public.employees WHERE id = v_adv.employee_id;

  INSERT INTO public.account_transactions
    (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note)
  VALUES ('ATX-ADVGIV-' || p_id, v_adv.tenant_id,
          COALESCE(v_acc.linked_bank_account_id, v_acc.id),
          v_adv.given_on, 'OUT', v_adv.amount, v_adv.method, 'STAFF_ADVANCE', p_id,
          'Staff advance — ' || coalesce(v_name, ''));

  INSERT INTO public.gl_journals (tenant_id, date, reference_type, reference_id, description)
  VALUES (v_adv.tenant_id, v_adv.given_on, 'STAFF_ADVANCE', p_id, 'Staff advance — ' || coalesce(v_name, ''))
  RETURNING id INTO v_jid;
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
  VALUES (v_adv.tenant_id, v_jid, public.gl_account_id(v_adv.tenant_id, '1300'), v_adv.amount);
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
  VALUES (v_adv.tenant_id, v_jid, public.gl_account_id(v_adv.tenant_id, '1000'), v_adv.amount);
END $function$;

ALTER FUNCTION public._staff_advance_post_given(text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public._staff_advance_post_given(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._staff_advance_post_given(text) TO service_role;

CREATE OR REPLACE FUNCTION public._staff_advance_refresh_status(p_tenant_id uuid, p_ids text[])
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  UPDATE public.staff_advances a
     SET status = s.status, updated_at = now()
    FROM public.staff_advance_status s
   WHERE s.advance_id = a.id AND a.tenant_id = p_tenant_id AND a.id = ANY (p_ids)
     AND a.status <> 'CANCELLED' AND a.status IS DISTINCT FROM s.status;
$function$;

ALTER FUNCTION public._staff_advance_refresh_status(uuid,text[]) OWNER TO postgres;
REVOKE ALL ON FUNCTION public._staff_advance_refresh_status(uuid,text[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._staff_advance_refresh_status(uuid,text[]) TO service_role;

CREATE OR REPLACE FUNCTION public.give_staff_advance(p_tenant_id uuid, p_id text, p_employee_id text, p_amount numeric, p_account_id text, p_given_on date, p_recovery_per_run numeric, p_note text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_adv public.staff_advances%ROWTYPE;
  v_acc public.accounts%ROWTYPE;
  v_rec numeric := round(coalesce(p_recovery_per_run, 0), 2);
  v_amt numeric := round(p_amount, 2);
BEGIN
  PERFORM public._staff_advance_guard(p_tenant_id);
  IF coalesce(trim(p_id), '') = '' THEN
    RAISE EXCEPTION 'An advance needs an id.' USING ERRCODE = '22023';
  END IF;

  -- Sent before? Hand back what is saved and write nothing.
  SELECT * INTO v_adv FROM public.staff_advances WHERE id = p_id;
  IF FOUND THEN
    IF v_adv.tenant_id IS DISTINCT FROM p_tenant_id THEN
      RAISE EXCEPTION 'That advance id belongs to another shop.' USING ERRCODE = '42501';
    END IF;
    RETURN public._staff_advance_json(p_id) || jsonb_build_object('replayed', true);
  END IF;

  IF v_amt IS NULL OR v_amt <= 0 THEN
    RAISE EXCEPTION 'An advance must be more than ₹0.' USING ERRCODE = '22023';
  END IF;
  IF v_rec < 0 THEN
    RAISE EXCEPTION 'The amount taken back each pay run cannot be negative.' USING ERRCODE = '22023';
  END IF;
  IF p_given_on IS NULL THEN
    RAISE EXCEPTION 'An advance needs the date it was given.' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.employees
                  WHERE id = p_employee_id AND tenant_id = p_tenant_id AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'That employee is not in this shop.' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_acc FROM public.accounts
   WHERE id = p_account_id AND tenant_id = p_tenant_id AND deleted_at IS NULL AND type <> 'LOAN';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Choose the cash, UPI or bank account the advance was paid from.' USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.staff_advances
    (id, tenant_id, employee_id, given_on, amount, account_id, method, recovery_per_run, note, status, created_by)
  VALUES (p_id, p_tenant_id, p_employee_id, p_given_on, v_amt, v_acc.id,
          CASE upper(v_acc.type) WHEN 'CASH' THEN 'CASH' WHEN 'UPI' THEN 'UPI' ELSE 'BANK' END,
          v_rec, nullif(trim(p_note), ''), 'OPEN', (auth.uid())::text)
  ON CONFLICT (id) DO NOTHING;
  IF NOT FOUND THEN
    -- The same id arrived twice at once and the other one won.
    RETURN public._staff_advance_json(p_id) || jsonb_build_object('replayed', true);
  END IF;

  INSERT INTO public.staff_advance_entries
    (id, tenant_id, advance_id, employee_id, kind, amount, account_id, on_date, note, created_by)
  VALUES ('ADVGIV-' || p_id, p_tenant_id, p_id, p_employee_id, 'GIVEN', v_amt, v_acc.id, p_given_on,
          nullif(trim(p_note), ''), (auth.uid())::text);

  PERFORM public._staff_advance_post_given(p_id);
  RETURN public._staff_advance_json(p_id) || jsonb_build_object('replayed', false);
END $function$;

ALTER FUNCTION public.give_staff_advance(uuid,text,text,numeric,text,date,numeric,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.give_staff_advance(uuid,text,text,numeric,text,date,numeric,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.give_staff_advance(uuid,text,text,numeric,text,date,numeric,text) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.update_staff_advance(p_tenant_id uuid, p_id text, p_amount numeric, p_account_id text, p_given_on date, p_recovery_per_run numeric, p_note text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_adv   public.staff_advances%ROWTYPE;
  v_acc   public.accounts%ROWTYPE;
  v_done  numeric;
  v_amt   numeric := round(p_amount, 2);
  v_rec   numeric := round(coalesce(p_recovery_per_run, 0), 2);
  v_money boolean;
BEGIN
  PERFORM public._staff_advance_guard(p_tenant_id);
  SELECT * INTO v_adv FROM public.staff_advances
   WHERE id = p_id AND tenant_id = p_tenant_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'That advance is not in this shop.' USING ERRCODE = '22023';
  END IF;
  IF v_adv.deleted_at IS NOT NULL OR v_adv.status = 'CANCELLED' THEN
    RAISE EXCEPTION 'That advance was cancelled.' USING ERRCODE = '22023';
  END IF;
  IF v_amt IS NULL OR v_amt <= 0 THEN
    RAISE EXCEPTION 'An advance must be more than ₹0.' USING ERRCODE = '22023';
  END IF;
  IF v_rec < 0 THEN
    RAISE EXCEPTION 'The amount taken back each pay run cannot be negative.' USING ERRCODE = '22023';
  END IF;
  IF p_given_on IS NULL THEN
    RAISE EXCEPTION 'An advance needs the date it was given.' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_acc FROM public.accounts
   WHERE id = p_account_id AND tenant_id = p_tenant_id AND deleted_at IS NULL AND type <> 'LOAN';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Choose the cash, UPI or bank account the advance was paid from.' USING ERRCODE = '22023';
  END IF;

  v_money := v_amt <> v_adv.amount OR v_acc.id IS DISTINCT FROM v_adv.account_id OR p_given_on <> v_adv.given_on;
  IF v_money THEN
    SELECT recovered + collected + written_off INTO v_done
      FROM public.staff_advance_status WHERE advance_id = p_id;
    IF coalesce(v_done, 0) > 0 THEN
      RAISE EXCEPTION 'Part of this advance has already been taken back, so its amount, account and date can no longer change.'
        USING ERRCODE = '22023';
    END IF;
  END IF;

  UPDATE public.staff_advances
     SET amount = v_amt, account_id = v_acc.id, given_on = p_given_on,
         method = CASE upper(v_acc.type) WHEN 'CASH' THEN 'CASH' WHEN 'UPI' THEN 'UPI' ELSE 'BANK' END,
         recovery_per_run = v_rec, note = nullif(trim(p_note), ''), updated_at = now()
   WHERE id = p_id;

  IF v_money THEN
    UPDATE public.staff_advance_entries
       SET amount = v_amt, account_id = v_acc.id, on_date = p_given_on
     WHERE id = 'ADVGIV-' || p_id;
    PERFORM public._staff_advance_post_given(p_id);
  END IF;
  PERFORM public._staff_advance_refresh_status(p_tenant_id, ARRAY[p_id]);
  RETURN public._staff_advance_json(p_id);
END $function$;

ALTER FUNCTION public.update_staff_advance(uuid,text,numeric,text,date,numeric,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.update_staff_advance(uuid,text,numeric,text,date,numeric,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_staff_advance(uuid,text,numeric,text,date,numeric,text) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.cancel_staff_advance(p_tenant_id uuid, p_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_adv  public.staff_advances%ROWTYPE;
  v_done numeric;
BEGIN
  PERFORM public._staff_advance_guard(p_tenant_id);
  SELECT * INTO v_adv FROM public.staff_advances
   WHERE id = p_id AND tenant_id = p_tenant_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'That advance is not in this shop.' USING ERRCODE = '22023';
  END IF;
  IF v_adv.deleted_at IS NOT NULL OR v_adv.status = 'CANCELLED' THEN
    RETURN public._staff_advance_json(p_id) || jsonb_build_object('replayed', true);
  END IF;

  SELECT recovered + collected + written_off INTO v_done
    FROM public.staff_advance_status WHERE advance_id = p_id;
  IF coalesce(v_done, 0) > 0 THEN
    RAISE EXCEPTION 'Part of this advance has already been taken back, so it cannot be cancelled. Collect or write off what is left instead.'
      USING ERRCODE = '22023';
  END IF;

  UPDATE public.staff_advances
     SET status = 'CANCELLED', deleted_at = now(), updated_at = now()
   WHERE id = p_id;
  UPDATE public.staff_advance_entries SET deleted_at = now()
   WHERE advance_id = p_id AND deleted_at IS NULL;
  PERFORM public._staff_advance_post_given(p_id);   -- removes the OUT row and journal
  RETURN public._staff_advance_json(p_id) || jsonb_build_object('replayed', false);
END $function$;

ALTER FUNCTION public.cancel_staff_advance(uuid,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.cancel_staff_advance(uuid,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cancel_staff_advance(uuid,text) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.settle_staff_advance(p_tenant_id uuid, p_op_id text, p_employee_id text, p_mode text, p_amount numeric, p_account_id text, p_on date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_mode  text := upper(coalesce(trim(p_mode), ''));
  v_amt   numeric := round(p_amount, 2);
  v_on    date := coalesce(p_on, current_date);
  v_acc   public.accounts%ROWTYPE;
  v_owed  numeric;
  v_left  numeric;
  v_take  numeric;
  v_name  text;
  v_jid   uuid;
  v_ref   text;
  v_ids   text[] := '{}';
  r       record;
BEGIN
  PERFORM public._staff_advance_guard(p_tenant_id);
  IF coalesce(trim(p_op_id), '') = '' THEN
    RAISE EXCEPTION 'A settlement needs an id.' USING ERRCODE = '22023';
  END IF;

  -- Claim the op first: a replay finds it taken and writes nothing.
  INSERT INTO public.processed_ops (fn, op_id, tenant_id)
  VALUES ('settle_staff_advance', p_op_id, p_tenant_id)
  ON CONFLICT DO NOTHING;
  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'replayed', true,
      'entries', coalesce((SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.staff_advance_entries e
                            WHERE e.tenant_id = p_tenant_id AND e.op_id = p_op_id), '[]'::jsonb),
      'outstanding', coalesce((SELECT outstanding FROM public.staff_advance_balances
                                WHERE tenant_id = p_tenant_id AND employee_id = p_employee_id), 0));
  END IF;

  IF v_mode NOT IN ('COLLECT', 'WRITE_OFF') THEN
    RAISE EXCEPTION 'Settle by COLLECT or WRITE_OFF, not "%".', p_mode USING ERRCODE = '22023';
  END IF;
  IF v_amt IS NULL OR v_amt <= 0 THEN
    RAISE EXCEPTION 'The amount must be more than ₹0.' USING ERRCODE = '22023';
  END IF;
  IF v_mode = 'COLLECT' THEN
    SELECT * INTO v_acc FROM public.accounts
     WHERE id = p_account_id AND tenant_id = p_tenant_id AND deleted_at IS NULL AND type <> 'LOAN';
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Choose the cash, UPI or bank account the money came into.' USING ERRCODE = '22023';
    END IF;
  END IF;

  -- Lock this person's advances (same order as process_payroll_run: by id).
  PERFORM 1 FROM public.staff_advances
   WHERE tenant_id = p_tenant_id AND employee_id = p_employee_id
     AND deleted_at IS NULL AND status <> 'CANCELLED'
   ORDER BY id FOR UPDATE;

  SELECT coalesce(sum(outstanding), 0) INTO v_owed FROM public.staff_advance_status
   WHERE tenant_id = p_tenant_id AND employee_id = p_employee_id AND outstanding > 0;
  IF v_amt > v_owed THEN
    RAISE EXCEPTION 'That is more than is owed (₹%).', v_owed USING ERRCODE = '22023';
  END IF;

  SELECT name INTO v_name FROM public.employees WHERE id = p_employee_id AND tenant_id = p_tenant_id;
  v_ref := CASE v_mode WHEN 'COLLECT' THEN 'ADVCOL-' ELSE 'ADVWO-' END || p_op_id;

  IF v_mode = 'COLLECT' THEN
    INSERT INTO public.account_transactions
      (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note)
    VALUES ('ATX-' || v_ref, p_tenant_id, COALESCE(v_acc.linked_bank_account_id, v_acc.id), v_on, 'IN', v_amt,
            CASE upper(v_acc.type) WHEN 'CASH' THEN 'CASH' WHEN 'UPI' THEN 'UPI' ELSE 'BANK' END,
            'STAFF_ADVANCE', v_ref, 'Staff advance paid back — ' || coalesce(v_name, ''));
    INSERT INTO public.gl_journals (tenant_id, date, reference_type, reference_id, description)
    VALUES (p_tenant_id, v_on, 'STAFF_ADVANCE', v_ref, 'Staff advance paid back — ' || coalesce(v_name, ''))
    RETURNING id INTO v_jid;
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
    VALUES (p_tenant_id, v_jid, public.gl_account_id(p_tenant_id, '1000'), v_amt);
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (p_tenant_id, v_jid, public.gl_account_id(p_tenant_id, '1300'), v_amt);
  ELSE
    -- A loss: an expense (Dr 5200) that credits Staff Advances, moving no cash.
    INSERT INTO public.expenses (id, tenant_id, category, amount, note, date, payment_method)
    VALUES (v_ref, p_tenant_id, 'Staff advance written off', v_amt,
            'Staff advance written off — ' || coalesce(v_name, ''), to_char(v_on, 'YYYY-MM-DD'), 'ADVANCE');
  END IF;

  -- Oldest advance first.
  v_left := v_amt;
  FOR r IN SELECT advance_id, outstanding FROM public.staff_advance_status
            WHERE tenant_id = p_tenant_id AND employee_id = p_employee_id AND outstanding > 0
            ORDER BY given_on, created_at, advance_id LOOP
    EXIT WHEN v_left <= 0;
    v_take := least(v_left, r.outstanding);
    INSERT INTO public.staff_advance_entries
      (id, tenant_id, advance_id, employee_id, kind, amount, expense_id, account_id, op_id, on_date, created_by)
    VALUES (v_ref || '-' || r.advance_id, p_tenant_id, r.advance_id, p_employee_id,
            CASE v_mode WHEN 'COLLECT' THEN 'COLLECTION' ELSE 'WRITE_OFF' END, v_take,
            CASE WHEN v_mode = 'WRITE_OFF' THEN v_ref END,
            CASE WHEN v_mode = 'COLLECT' THEN v_acc.id END,
            p_op_id, v_on, (auth.uid())::text);
    v_ids := v_ids || r.advance_id;
    v_left := v_left - v_take;
  END LOOP;

  PERFORM public._staff_advance_refresh_status(p_tenant_id, v_ids);
  RETURN jsonb_build_object(
    'replayed', false,
    'mode', v_mode,
    'amount', v_amt,
    'entries', coalesce((SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.staff_advance_entries e
                          WHERE e.tenant_id = p_tenant_id AND e.op_id = p_op_id), '[]'::jsonb),
    'outstanding', coalesce((SELECT outstanding FROM public.staff_advance_balances
                              WHERE tenant_id = p_tenant_id AND employee_id = p_employee_id), 0));
END $function$;

ALTER FUNCTION public.settle_staff_advance(uuid,text,text,text,numeric,text,date) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.settle_staff_advance(uuid,text,text,text,numeric,text,date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.settle_staff_advance(uuid,text,text,text,numeric,text,date) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.delete_payroll_run(p_tenant_id uuid, p_run_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_run     public.payroll%ROWTYPE;
  v_ids     text[];
  v_exp     integer;
  v_entries integer;
BEGIN
  PERFORM public._payroll_run_guard(p_tenant_id);
  SELECT * INTO v_run FROM public.payroll WHERE id = p_run_id FOR UPDATE;
  IF NOT FOUND OR v_run.tenant_id IS DISTINCT FROM p_tenant_id THEN
    RAISE EXCEPTION 'That pay run is not in this shop.' USING ERRCODE = '22023';
  END IF;

  SELECT coalesce(array_agg(DISTINCT advance_id), '{}') INTO v_ids
    FROM public.staff_advance_entries
   WHERE tenant_id = p_tenant_id AND payroll_id = p_run_id AND kind = 'RECOVERY';
  PERFORM 1 FROM public.staff_advances WHERE id = ANY (v_ids) ORDER BY id FOR UPDATE;

  UPDATE public.expenses SET deleted_at = now()
   WHERE tenant_id = p_tenant_id AND payroll_id = p_run_id AND deleted_at IS NULL;
  GET DIAGNOSTICS v_exp = ROW_COUNT;
  UPDATE public.staff_advance_entries SET deleted_at = now()
   WHERE tenant_id = p_tenant_id AND payroll_id = p_run_id AND kind = 'RECOVERY' AND deleted_at IS NULL;
  GET DIAGNOSTICS v_entries = ROW_COUNT;
  UPDATE public.payroll SET deleted_at = now()
   WHERE id = p_run_id AND deleted_at IS NULL;

  PERFORM public._staff_advance_refresh_status(p_tenant_id, v_ids);
  RETURN jsonb_build_object('run_id', p_run_id, 'already_deleted', v_run.deleted_at IS NOT NULL,
                            'expenses_reversed', v_exp, 'recoveries_reversed', v_entries);
END $function$;

ALTER FUNCTION public.delete_payroll_run(uuid,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.delete_payroll_run(uuid,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_payroll_run(uuid,text) TO authenticated, service_role;

DO $check$
DECLARE
  r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('can_edit_payroll', 'public.can_edit_payroll()', 'b4bee1644f4d61ce1b4b13dc315c24e1', 's|true|{search_path=public}|postgres|sql', ARRAY['authenticated=X/postgres', 'postgres=X/postgres', 'service_role=X/postgres']),
    ('_payroll_run_guard', 'public._payroll_run_guard(uuid)', '13150466e11a0c6055f47ba756cfc80d', 's|true|{search_path=public}|postgres|plpgsql', ARRAY['postgres=X/postgres', 'service_role=X/postgres']),
    ('_staff_advance_guard', 'public._staff_advance_guard(uuid)', '0daab6d53054daba5c7c0e0a75dbea0f', 's|true|{search_path=public}|postgres|plpgsql', ARRAY['postgres=X/postgres', 'service_role=X/postgres']),
    ('_staff_advance_json', 'public._staff_advance_json(text)', '0fa400c75d7f0bcce5570b3e4c4b121e', 's|true|{search_path=public}|postgres|sql', ARRAY['postgres=X/postgres', 'service_role=X/postgres']),
    ('_staff_advance_post_given', 'public._staff_advance_post_given(text)', '5e9be0428e121254c9e3e6d764f97717', 'v|true|{search_path=public}|postgres|plpgsql', ARRAY['postgres=X/postgres', 'service_role=X/postgres']),
    ('_staff_advance_refresh_status', 'public._staff_advance_refresh_status(uuid,text[])', '7afe2f70ca7d6acaca540d3c62d0dd22', 'v|true|{search_path=public}|postgres|sql', ARRAY['postgres=X/postgres', 'service_role=X/postgres']),
    ('give_staff_advance', 'public.give_staff_advance(uuid,text,text,numeric,text,date,numeric,text)', '33fece3eb77af79b7ccecd6a249c34dd', 'v|true|{search_path=public}|postgres|plpgsql', ARRAY['authenticated=X/postgres', 'postgres=X/postgres', 'service_role=X/postgres']),
    ('update_staff_advance', 'public.update_staff_advance(uuid,text,numeric,text,date,numeric,text)', '732dfcc88d7d715fd8d0308368626280', 'v|true|{search_path=public}|postgres|plpgsql', ARRAY['authenticated=X/postgres', 'postgres=X/postgres', 'service_role=X/postgres']),
    ('cancel_staff_advance', 'public.cancel_staff_advance(uuid,text)', '6b82318397ca42743f3fdebf0a226fa9', 'v|true|{search_path=public}|postgres|plpgsql', ARRAY['authenticated=X/postgres', 'postgres=X/postgres', 'service_role=X/postgres']),
    ('settle_staff_advance', 'public.settle_staff_advance(uuid,text,text,text,numeric,text,date)', 'd1fe0d4edfa2dbe26891fcfc2dc67bc5', 'v|true|{search_path=public}|postgres|plpgsql', ARRAY['authenticated=X/postgres', 'postgres=X/postgres', 'service_role=X/postgres']),
    ('delete_payroll_run', 'public.delete_payroll_run(uuid,text)', 'fd6dbc3ae8fffa31c7532ac05e5144f9', 'v|true|{search_path=public}|postgres|plpgsql', ARRAY['authenticated=X/postgres', 'postgres=X/postgres', 'service_role=X/postgres'])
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
