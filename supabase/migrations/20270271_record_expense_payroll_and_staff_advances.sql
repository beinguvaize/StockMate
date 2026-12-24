-- ============================================================================
-- Record the expense postings, the pay run and the staff advance tables as
-- production has them
-- ============================================================================
--
-- History, not a change. Staff advances went live from a branch whose
-- migrations never reached this repo. 20270199 recorded eleven of its
-- functions; this file records the rest: four functions that branch edited in
-- place, and the tables and views it made. A database built from this repo
-- without them would post a recovered advance and a stock write-off to the
-- bank, and could not run payroll with advances.
--
--   post_expense_to_ledger         an ADVANCE or ADJUSTMENT expense moves no cash
--   gl_post_expenses               and credits 1300 or 1200 instead of 1000 Cash
--   seed_tenant_chart_of_accounts  a new shop gets the account 1300
--   process_payroll_run            takes advances back from pay (PAY and PAYADV rows)
--   staff_advances, staff_advance_entries; views staff_advance_status,
--   staff_advance_balances, staff_advance_history
--
-- Read from production's catalogue on 24 Dec 2026:
--   public.post_expense_to_ledger()
--     prosrc md5 b93b80d3b3e83e493fe7b8f8949a8dce; plpgsql; VOLATILE; SECURITY DEFINER; settings {search_path=public}; owner postgres; execute: service_role
--   public.gl_post_expenses()
--     prosrc md5 9b263a96f22777519beed1288c282318; plpgsql; VOLATILE; SECURITY DEFINER; settings {search_path=public}; owner postgres; execute: service_role
--   public.seed_tenant_chart_of_accounts()
--     prosrc md5 e17dcad3660f978dbfdfc5ff7b53e22c; plpgsql; VOLATILE; SECURITY DEFINER; settings {search_path=public}; owner postgres; execute: service_role
--   public.process_payroll_run(uuid,text,text,text,jsonb,text,jsonb)
--     prosrc md5 ea4d80518f29b10c6f9293c268d9a1c2; plpgsql; VOLATILE; SECURITY DEFINER; settings {search_path=public}; owner postgres; execute: authenticated, service_role
--   The tables and views: supabase/tests/prod_bodies_20270271/relations.json
--
-- On production nothing changes: the tables and views are there, so that part
-- does nothing, and the functions are written again with the same body,
-- settings and grants. Anywhere else it refuses, before writing, unless each
-- function is the recorded one, this repo's older one, or missing. Checked
-- after: everything equals production's catalogue. No row is written.
--
-- On a new database: 20270199 makes SQL functions that need these tables and
-- views, and 20270205 expects the recorded seed_tenant_chart_of_accounts, so
-- run this file before 20270199 there. It needs tenants, employees, payroll,
-- expenses, current_tenant_id() and has_module_access().
--
-- Test: supabase/tests/record_staff_advances_test.sh
-- ============================================================================

SET LOCAL lock_timeout = '10s';

-- One relation's whole catalogue entry as text, so it can be compared by md5.
CREATE FUNCTION pg_temp.shape_20270271(p_name text) RETURNS text
LANGUAGE sql STABLE SET search_path TO 'public', 'pg_temp' AS $shape$
SELECT jsonb_build_object(
    'name', r.relname, 'kind', r.relkind, 'owner', pg_get_userbyid(r.relowner), 'rls', r.relrowsecurity,
    'force_rls', r.relforcerowsecurity, 'options', r.reloptions, 'replica_identity', r.relreplident,
    'comment', obj_description(r.oid, 'pg_class'),
    'acl', (SELECT jsonb_agg(x::text ORDER BY x::text COLLATE "C") FROM unnest(r.relacl) x),
    'columns', (SELECT jsonb_agg(jsonb_build_object('n', a.attnum, 'name', a.attname, 'type', format_type(a.atttypid, a.atttypmod),
        'not_null', a.attnotnull, 'default', pg_get_expr(d.adbin, d.adrelid), 'generated', a.attgenerated, 'identity', a.attidentity,
        'acl', a.attacl::text, 'comment', col_description(r.oid, a.attnum)) ORDER BY a.attnum)
      FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
     WHERE a.attrelid = r.oid AND a.attnum > 0 AND NOT a.attisdropped),
    'constraints', (SELECT jsonb_agg(jsonb_build_object('name', k.conname, 'type', k.contype, 'def', pg_get_constraintdef(k.oid),
        'valid', k.convalidated) ORDER BY k.conname COLLATE "C") FROM pg_constraint k WHERE k.conrelid = r.oid AND k.contype <> 'n'),
    'indexes', (SELECT jsonb_agg(pg_get_indexdef(i.indexrelid) ORDER BY pg_get_indexdef(i.indexrelid) COLLATE "C") FROM pg_index i WHERE i.indrelid = r.oid),
    'policies', (SELECT jsonb_agg(jsonb_build_object('name', p.polname, 'cmd', p.polcmd, 'permissive', p.polpermissive,
        'roles', (SELECT jsonb_agg(CASE WHEN o = 0 THEN 'public' ELSE pg_get_userbyid(o) END) FROM unnest(p.polroles) o),
        'using', pg_get_expr(p.polqual, p.polrelid), 'check', pg_get_expr(p.polwithcheck, p.polrelid)) ORDER BY p.polname COLLATE "C")
      FROM pg_policy p WHERE p.polrelid = r.oid),
    'triggers', (SELECT jsonb_agg(pg_get_triggerdef(t.oid) ORDER BY t.tgname COLLATE "C") FROM pg_trigger t WHERE t.tgrelid = r.oid AND NOT t.tgisinternal),
    'view_def', CASE WHEN r.relkind = 'v' THEN pg_get_viewdef(r.oid) END)::text
  FROM pg_class r WHERE r.relnamespace = 'public'::regnamespace AND r.relname = p_name
$shape$;

-- ── 1. refuse before writing anything ──────────────────────────────────────
DO $guard$
DECLARE
  r record;
  v_md5 text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('post_expense_to_ledger', 'public.post_expense_to_ledger()', 'b93b80d3b3e83e493fe7b8f8949a8dce', ARRAY['927d23207ce3b28b7149423fc91cc29b']),
    ('gl_post_expenses', 'public.gl_post_expenses()', '9b263a96f22777519beed1288c282318', ARRAY['44d2bf6194a707feccde548045104be7']),
    ('seed_tenant_chart_of_accounts', 'public.seed_tenant_chart_of_accounts()', 'e17dcad3660f978dbfdfc5ff7b53e22c', ARRAY['80dd1195b22831e5bd3a07e0c89b68c1', 'e9f2c46ab513039d470a2a04baac9427']),
    ('process_payroll_run', 'public.process_payroll_run(uuid,text,text,text,jsonb,text,jsonb)', 'ea4d80518f29b10c6f9293c268d9a1c2', ARRAY['6665511759c04c17261b0e847082634d'])
  ) AS x(fn, sig, md5, older) LOOP
    IF (SELECT count(*) FROM pg_proc WHERE proname = r.fn AND pronamespace = 'public'::regnamespace) > 1 THEN
      RAISE EXCEPTION '% has more than one signature: resolve that first, nothing changed', r.fn;
    END IF;
    SELECT md5(prosrc) INTO v_md5 FROM pg_proc WHERE proname = r.fn AND pronamespace = 'public'::regnamespace;
    IF v_md5 <> r.md5 AND NOT v_md5 = ANY (r.older) THEN
      RAISE EXCEPTION '% is neither the recorded body nor this repo''s older one (md5 %): re-record it, nothing changed', r.fn, v_md5;
    END IF;
    IF v_md5 = r.md5 AND to_regprocedure(r.sig) IS NULL THEN
      RAISE EXCEPTION '% exists with a different signature: not the recorded one, nothing changed', r.fn;
    END IF;
  END LOOP;

  IF (SELECT count(*) FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relname IN
       ('staff_advances', 'staff_advance_entries', 'staff_advance_status', 'staff_advance_balances', 'staff_advance_history')) NOT IN (0, 5) THEN
    RAISE EXCEPTION 'some of the staff advance tables and views are here and some are not: resolve that first, nothing changed';
  END IF;
END $guard$;

-- ── 2. the tables and views, where they do not exist (not on production) ───
DO $make$
BEGIN
  IF to_regclass('public.staff_advances') IS NOT NULL THEN RETURN; END IF;

  CREATE TABLE public.staff_advances (
    id text NOT NULL,
    tenant_id uuid NOT NULL,
    employee_id text NOT NULL,
    given_on date NOT NULL,
    amount numeric NOT NULL,
    account_id text,
    method text NOT NULL,
    recovery_per_run numeric NOT NULL DEFAULT 0,
    note text,
    status text NOT NULL DEFAULT 'OPEN'::text,
    created_by text,
    created_at timestamp with time zone NOT NULL DEFAULT now(),
    updated_at timestamp with time zone NOT NULL DEFAULT now(),
    deleted_at timestamp with time zone,
    CONSTRAINT staff_advances_amount_check CHECK ((amount > (0)::numeric)),
    CONSTRAINT staff_advances_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES employees(id),
    CONSTRAINT staff_advances_pkey PRIMARY KEY (id),
    CONSTRAINT staff_advances_recovery_per_run_check CHECK ((recovery_per_run >= (0)::numeric)),
    CONSTRAINT staff_advances_status_check CHECK ((status = ANY (ARRAY['OPEN'::text, 'CLEARED'::text, 'SETTLED'::text, 'CANCELLED'::text]))),
    CONSTRAINT staff_advances_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES tenants(id)
  );
  CREATE INDEX idx_staff_advances_tenant_employee ON public.staff_advances USING btree (tenant_id, employee_id);
  ALTER TABLE public.staff_advances ENABLE ROW LEVEL SECURITY;
  CREATE POLICY staff_advances_select ON public.staff_advances FOR SELECT TO authenticated
    USING ((tenant_id = ( SELECT current_tenant_id() AS current_tenant_id)) AND ( SELECT has_module_access('payroll'::text) AS has_module_access));
  COMMENT ON TABLE public.staff_advances IS 'Money given to an employee ahead of pay. Written only by give_staff_advance / update_staff_advance / cancel_staff_advance; status is refreshed by every function that touches it. What is owed is staff_advance_status.outstanding, not status.';
  CREATE TABLE public.staff_advance_entries (
    id text NOT NULL,
    tenant_id uuid NOT NULL,
    advance_id text NOT NULL,
    employee_id text NOT NULL,
    kind text NOT NULL,
    amount numeric NOT NULL,
    payroll_id text,
    expense_id text,
    account_id text,
    op_id text,
    on_date date NOT NULL,
    note text,
    created_by text,
    created_at timestamp with time zone NOT NULL DEFAULT now(),
    deleted_at timestamp with time zone,
    CONSTRAINT staff_advance_entries_advance_id_fkey FOREIGN KEY (advance_id) REFERENCES staff_advances(id),
    CONSTRAINT staff_advance_entries_amount_check CHECK ((amount > (0)::numeric)),
    CONSTRAINT staff_advance_entries_kind_check CHECK ((kind = ANY (ARRAY['GIVEN'::text, 'RECOVERY'::text, 'COLLECTION'::text, 'WRITE_OFF'::text]))),
    CONSTRAINT staff_advance_entries_pkey PRIMARY KEY (id),
    CONSTRAINT staff_advance_entries_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES tenants(id)
  );
  CREATE INDEX idx_staff_advance_entries_advance ON public.staff_advance_entries USING btree (advance_id);
  CREATE INDEX idx_staff_advance_entries_payroll ON public.staff_advance_entries USING btree (tenant_id, payroll_id) WHERE (payroll_id IS NOT NULL);
  CREATE INDEX idx_staff_advance_entries_tenant_employee ON public.staff_advance_entries USING btree (tenant_id, employee_id);
  CREATE UNIQUE INDEX staff_advance_entries_one_recovery_per_run ON public.staff_advance_entries USING btree (advance_id, payroll_id) WHERE ((kind = 'RECOVERY'::text) AND (deleted_at IS NULL));
  ALTER TABLE public.staff_advance_entries ENABLE ROW LEVEL SECURITY;
  CREATE POLICY staff_advance_entries_select ON public.staff_advance_entries FOR SELECT TO authenticated
    USING ((tenant_id = ( SELECT current_tenant_id() AS current_tenant_id)) AND ( SELECT has_module_access('payroll'::text) AS has_module_access));
  COMMENT ON TABLE public.staff_advance_entries IS 'Movements on an advance: GIVEN, RECOVERY (from a pay run), COLLECTION (cash back), WRITE_OFF. A RECOVERY counts only while its pay run and its PAYADV expense are live.';

  CREATE VIEW public.staff_advance_status WITH (security_invoker = true) AS
 SELECT a.id AS advance_id,
    a.tenant_id,
    a.employee_id,
    a.given_on,
    a.created_at,
    a.amount,
    a.recovery_per_run,
    a.account_id,
    a.method,
    a.note,
    COALESCE(x.recovered, (0)::numeric) AS recovered,
    COALESCE(x.collected, (0)::numeric) AS collected,
    COALESCE(x.written_off, (0)::numeric) AS written_off,
    (((a.amount - COALESCE(x.recovered, (0)::numeric)) - COALESCE(x.collected, (0)::numeric)) - COALESCE(x.written_off, (0)::numeric)) AS outstanding,
        CASE
            WHEN ((((a.amount - COALESCE(x.recovered, (0)::numeric)) - COALESCE(x.collected, (0)::numeric)) - COALESCE(x.written_off, (0)::numeric)) > (0)::numeric) THEN 'OPEN'::text
            WHEN ((COALESCE(x.collected, (0)::numeric) + COALESCE(x.written_off, (0)::numeric)) > (0)::numeric) THEN 'SETTLED'::text
            ELSE 'CLEARED'::text
        END AS status,
    ((COALESCE(x.recovered, (0)::numeric) + COALESCE(x.collected, (0)::numeric)) + COALESCE(x.written_off, (0)::numeric)) AS taken_back,
        CASE
            WHEN ((((a.amount - COALESCE(x.recovered, (0)::numeric)) - COALESCE(x.collected, (0)::numeric)) - COALESCE(x.written_off, (0)::numeric)) <= (0)::numeric) THEN 0
            WHEN (a.recovery_per_run <= (0)::numeric) THEN NULL::integer
            ELSE (ceil(((((a.amount - COALESCE(x.recovered, (0)::numeric)) - COALESCE(x.collected, (0)::numeric)) - COALESCE(x.written_off, (0)::numeric)) / a.recovery_per_run)))::integer
        END AS runs_to_clear,
    (((COALESCE(x.recovered, (0)::numeric) + COALESCE(x.collected, (0)::numeric)) + COALESCE(x.written_off, (0)::numeric)) = (0)::numeric) AS editable,
    (((COALESCE(x.recovered, (0)::numeric) + COALESCE(x.collected, (0)::numeric)) + COALESCE(x.written_off, (0)::numeric)) = (0)::numeric) AS cancellable
   FROM (staff_advances a
     LEFT JOIN LATERAL ( SELECT sum(e.amount) FILTER (WHERE (e.kind = 'RECOVERY'::text)) AS recovered,
            sum(e.amount) FILTER (WHERE (e.kind = 'COLLECTION'::text)) AS collected,
            sum(e.amount) FILTER (WHERE (e.kind = 'WRITE_OFF'::text)) AS written_off
           FROM staff_advance_entries e
          WHERE ((e.advance_id = a.id) AND (e.tenant_id = a.tenant_id) AND (e.deleted_at IS NULL) AND ((e.kind <> 'RECOVERY'::text) OR ((EXISTS ( SELECT 1
                   FROM payroll p
                  WHERE ((p.id = e.payroll_id) AND (p.tenant_id = e.tenant_id) AND (p.deleted_at IS NULL)))) AND ((e.expense_id IS NULL) OR (EXISTS ( SELECT 1
                   FROM expenses x_1
                  WHERE ((x_1.id = e.expense_id) AND (x_1.tenant_id = e.tenant_id) AND (x_1.deleted_at IS NULL))))))))) x ON (true))
  WHERE ((a.deleted_at IS NULL) AND (a.status <> 'CANCELLED'::text));
  COMMENT ON COLUMN public.staff_advance_status.runs_to_clear IS 'ceil(outstanding / recovery_per_run); 0 when nothing is owed; NULL when recovery_per_run is 0 (nothing is taken automatically). A run with too little net pay takes less, so this is a minimum.';
  COMMENT ON COLUMN public.staff_advance_status.editable IS 'Amount, account and date can still change (nothing recovered, collected or written off). The per-run amount and note can always change.';
  COMMENT ON COLUMN public.staff_advance_status.cancellable IS 'cancel_staff_advance would succeed: nothing recovered, collected or written off.';
  CREATE VIEW public.staff_advance_balances WITH (security_invoker = true) AS
 SELECT tenant_id,
    employee_id,
    count(*) FILTER (WHERE (outstanding > (0)::numeric)) AS open_advances,
    sum(amount) AS given,
    sum(recovered) AS recovered,
    sum(collected) AS collected,
    sum(written_off) AS written_off,
    sum(outstanding) AS outstanding,
    COALESCE(sum(LEAST(recovery_per_run, outstanding)) FILTER (WHERE (outstanding > (0)::numeric)), (0)::numeric) AS due_per_run,
    min(given_on) FILTER (WHERE (outstanding > (0)::numeric)) AS oldest_open_on
   FROM staff_advance_status s
  GROUP BY tenant_id, employee_id;
  CREATE VIEW public.staff_advance_history WITH (security_invoker = true) AS
 SELECT e.id AS event_id,
    e.tenant_id,
    e.advance_id,
    e.employee_id,
    e.kind AS event,
    e.amount,
    e.on_date,
    e.created_at AS recorded_at,
    e.account_id,
    e.payroll_id,
    p.period AS run_period,
        CASE
            WHEN (p.period ~ '^\d{4}-\d{2}-\d{2}/\d{4}-\d{2}-\d{2}$'::text) THEN (LEAST(split_part(p.period, '/'::text, 1), split_part(p.period, '/'::text, 2)))::date
            WHEN (p.period ~ '^\d{4}-(0[1-9]|1[0-2])$'::text) THEN to_date((p.period || '-01'::text), 'YYYY-MM-DD'::text)
            ELSE NULL::date
        END AS run_from,
        CASE
            WHEN (p.period ~ '^\d{4}-\d{2}-\d{2}/\d{4}-\d{2}-\d{2}$'::text) THEN (GREATEST(split_part(p.period, '/'::text, 1), split_part(p.period, '/'::text, 2)))::date
            WHEN (p.period ~ '^\d{4}-(0[1-9]|1[0-2])$'::text) THEN ((to_date((p.period || '-01'::text), 'YYYY-MM-DD'::text) + '1 mon -1 days'::interval))::date
            ELSE NULL::date
        END AS run_to,
    p.processed_at AS run_processed_at,
    e.op_id,
    e.expense_id,
    e.note,
    a.given_on AS advance_given_on,
    a.amount AS advance_amount,
    a.status AS advance_status
   FROM ((staff_advance_entries e
     JOIN staff_advances a ON (((a.id = e.advance_id) AND (a.tenant_id = e.tenant_id))))
     LEFT JOIN payroll p ON (((p.id = e.payroll_id) AND (p.tenant_id = e.tenant_id))))
  WHERE (((a.deleted_at IS NULL) OR (a.status = 'CANCELLED'::text)) AND ((e.deleted_at IS NULL) OR ((e.kind = 'GIVEN'::text) AND (a.status = 'CANCELLED'::text))) AND ((e.kind <> 'RECOVERY'::text) OR ((p.id IS NOT NULL) AND (p.deleted_at IS NULL) AND ((e.expense_id IS NULL) OR (EXISTS ( SELECT 1
           FROM expenses x
          WHERE ((x.id = e.expense_id) AND (x.tenant_id = e.tenant_id) AND (x.deleted_at IS NULL))))))))
UNION ALL
 SELECT ('ADVCAN-'::text || a.id) AS event_id,
    a.tenant_id,
    a.id AS advance_id,
    a.employee_id,
    'CANCELLED'::text AS event,
    a.amount,
    ((COALESCE(a.deleted_at, a.updated_at) AT TIME ZONE 'Asia/Kolkata'::text))::date AS on_date,
    COALESCE(a.deleted_at, a.updated_at) AS recorded_at,
    a.account_id,
    NULL::text AS payroll_id,
    NULL::text AS run_period,
    NULL::date AS run_from,
    NULL::date AS run_to,
    NULL::text AS run_processed_at,
    NULL::text AS op_id,
    NULL::text AS expense_id,
    NULL::text AS note,
    a.given_on AS advance_given_on,
    a.amount AS advance_amount,
    a.status AS advance_status
   FROM staff_advances a
  WHERE (a.status = 'CANCELLED'::text);
  COMMENT ON VIEW public.staff_advance_history IS 'Every event on a staff advance, cancelled ones included: GIVEN, RECOVERY (run_period/run_from/run_to of its pay run), COLLECTION, WRITE_OFF, CANCELLED. Order by on_date, recorded_at, event_id. Filter payroll_id + event=RECOVERY for a saved pay line''s split per advance. Reversed recoveries (pay run deleted) are left out.';

  -- Supabase grants new tables to anon and authenticated by default.
  REVOKE ALL ON public.staff_advances, public.staff_advance_entries, public.staff_advance_status, public.staff_advance_balances, public.staff_advance_history
    FROM PUBLIC, anon, authenticated;
  GRANT SELECT ON public.staff_advances, public.staff_advance_entries, public.staff_advance_status, public.staff_advance_balances, public.staff_advance_history
    TO authenticated;
  GRANT ALL ON public.staff_advances, public.staff_advance_entries, public.staff_advance_status, public.staff_advance_balances, public.staff_advance_history
    TO service_role;
END $make$;

-- ── 3. the functions ───────────────────────────────────────────────────────
-- The run without p_options, if this database still has it: two signatures
-- would make every call "not unique". Production has not had it since the
-- advances went live.
DROP FUNCTION IF EXISTS public.process_payroll_run(uuid,text,text,text,jsonb,text);

CREATE OR REPLACE FUNCTION public.post_expense_to_ledger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_method text := UPPER(COALESCE(NEW.payment_method, 'CASH'));
  v_want   text;
  v_acc    record;
  v_amount numeric := COALESCE(NEW.amount, 0);
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF NEW.deleted_at IS NOT NULL THEN
      DELETE FROM account_transactions
       WHERE ref_type='EXPENSE' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id;
      RETURN NEW;
    END IF;
    IF COALESCE(OLD.amount,0) = v_amount
       AND UPPER(COALESCE(OLD.payment_method,'CASH')) = v_method
       AND OLD.date IS NOT DISTINCT FROM NEW.date THEN
      RETURN NEW;
    END IF;
    DELETE FROM account_transactions
     WHERE ref_type='EXPENSE' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id;
  END IF;

  -- staff advance: a recovered or written-off advance moves no cash.
  -- The money left the till when the advance was given.
  IF v_method = 'ADVANCE' THEN RETURN NEW; END IF;
  -- stock write-off: an ADJUSTMENT expense is stock lost, not money paid.
  IF v_method = 'ADJUSTMENT' THEN RETURN NEW; END IF;

  IF v_amount <= 0 THEN RETURN NEW; END IF;

  IF EXISTS (SELECT 1 FROM account_transactions
             WHERE ref_type='EXPENSE' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id) THEN
    RETURN NEW;
  END IF;

  v_want := CASE v_method WHEN 'CASH' THEN 'CASH'
                          WHEN 'UPI'  THEN 'UPI'
                          ELSE 'BANK' END;

  SELECT * INTO v_acc FROM accounts
   WHERE tenant_id = NEW.tenant_id AND deleted_at IS NULL AND type = v_want
   ORDER BY is_default DESC, created_at ASC LIMIT 1;
  IF v_acc IS NULL THEN
    SELECT * INTO v_acc FROM accounts
     WHERE tenant_id = NEW.tenant_id AND deleted_at IS NULL AND type <> 'LOAN'
     ORDER BY is_default DESC, created_at ASC LIMIT 1;
  END IF;
  IF v_acc IS NULL THEN RETURN NEW; END IF;

  INSERT INTO account_transactions
    (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note)
  VALUES (
    'ATX-' || substr(md5(NEW.id || now()::text), 1, 12),
    NEW.tenant_id,
    COALESCE(v_acc.linked_bank_account_id, v_acc.id),
    COALESCE(NULLIF(NEW.date, '')::date, CURRENT_DATE),
    'OUT', v_amount, v_method, 'EXPENSE', NEW.id,
    COALESCE(NEW.note, NEW.category, 'Expense')
  );
  RETURN NEW;
END $function$;

ALTER FUNCTION public.post_expense_to_ledger() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.post_expense_to_ledger() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.post_expense_to_ledger() TO service_role;

CREATE OR REPLACE FUNCTION public.gl_post_expenses()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_src record; v_tenant_id uuid; v_ref_id text;
  v_amount numeric; v_cat text; v_desc text;
  v_journal_id uuid; v_debit_code text; v_date date;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  v_src := COALESCE(NEW, OLD);
  v_tenant_id := v_src.tenant_id;
  v_ref_id := v_src.id::text;
  PERFORM public.gl_drop_source_journal(v_tenant_id, 'EXPENSE', v_ref_id);
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;

  v_amount := COALESCE(NEW.amount, 0);
  IF v_amount = 0 OR NEW.deleted_at IS NOT NULL THEN RETURN NEW; END IF;

  v_cat := COALESCE(NEW.category, '');
  v_desc := COALESCE(NEW.note, 'Expense');

  BEGIN
    v_date := COALESCE(NEW.date::date, CURRENT_DATE);
  EXCEPTION WHEN OTHERS THEN
    v_date := CURRENT_DATE;
  END;

  v_debit_code := CASE WHEN upper(v_cat) LIKE '%PAYROLL%' THEN '5100' ELSE '5200' END;

  INSERT INTO public.gl_journals (tenant_id, date, reference_type, reference_id, description)
  VALUES (v_tenant_id, v_date, 'EXPENSE', v_ref_id, v_desc) RETURNING id INTO v_journal_id;

  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
  VALUES (v_tenant_id, v_journal_id, public.gl_account_id(v_tenant_id, v_debit_code), v_amount);
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
  VALUES (v_tenant_id, v_journal_id, public.gl_account_id(v_tenant_id,
    -- staff advance: recovered / written-off advances credit 1300, not cash.
    CASE upper(COALESCE(NEW.payment_method, ''))
      WHEN 'ADVANCE' THEN '1300'
      -- stock write-off: an ADJUSTMENT expense credits 1200 Inventory, not cash.
      WHEN 'ADJUSTMENT' THEN '1200'
      ELSE '1000' END), v_amount);
  RETURN NEW;
END;
$function$;

ALTER FUNCTION public.gl_post_expenses() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.gl_post_expenses() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.gl_post_expenses() TO service_role;

CREATE OR REPLACE FUNCTION public.seed_tenant_chart_of_accounts()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
    INSERT INTO gl_accounts (tenant_id, code, name, type, category, normal_balance) VALUES
        (NEW.id, '1000', 'Cash & Bank', 'ASSET', 'Current Assets', 'DEBIT'),
        (NEW.id, '1100', 'Accounts Receivable', 'ASSET', 'Current Assets', 'DEBIT'),
        (NEW.id, '1200', 'Inventory', 'ASSET', 'Current Assets', 'DEBIT'),
        (NEW.id, '1250', 'Input GST Receivable', 'ASSET', 'Current Assets', 'DEBIT'),
        (NEW.id, '1300', 'Staff Advances', 'ASSET', 'Current Assets', 'DEBIT'),
        (NEW.id, '1500', 'Fixed Assets (Vehicles)', 'ASSET', 'Non-Current Assets', 'DEBIT'),
        (NEW.id, '2000', 'Accounts Payable', 'LIABILITY', 'Current Liabilities', 'CREDIT'),
        (NEW.id, '2100', 'Accrued Payroll', 'LIABILITY', 'Current Liabilities', 'CREDIT'),
        (NEW.id, '2200', 'Tax Payable (GST)', 'LIABILITY', 'Current Liabilities', 'CREDIT'),
        (NEW.id, '3000', 'Owner Equity', 'EQUITY', 'Equity', 'CREDIT'),
        (NEW.id, '3100', 'Retained Earnings', 'EQUITY', 'Equity', 'CREDIT'),
        (NEW.id, '4000', 'Sales Revenue', 'REVENUE', 'Operating Revenue', 'CREDIT'),
        (NEW.id, '5000', 'Cost of Goods Sold', 'EXPENSE', 'Operating Expenses', 'DEBIT'),
        (NEW.id, '5100', 'Payroll Expense', 'EXPENSE', 'Operating Expenses', 'DEBIT'),
        (NEW.id, '5200', 'Operating Expenses', 'EXPENSE', 'Operating Expenses', 'DEBIT'),
        (NEW.id, '5300', 'Fleet & Logistics', 'EXPENSE', 'Operating Expenses', 'DEBIT');
    RETURN NEW;
END;
$function$;

ALTER FUNCTION public.seed_tenant_chart_of_accounts() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.seed_tenant_chart_of_accounts() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.seed_tenant_chart_of_accounts() TO service_role;

CREATE OR REPLACE FUNCTION public.process_payroll_run(p_tenant_id uuid, p_run_id text, p_period text, p_payment_method text, p_items jsonb, p_processed_at text DEFAULT NULL::text, p_options jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_existing  public.payroll%ROWTYPE;
  v_method    text := upper(coalesce(nullif(trim(p_payment_method), ''), 'CASH'));
  v_pay_date  text;
  v_item      jsonb;
  v_net       numeric;
  v_expenses  integer := 0;
  -- advance
  v_opts      jsonb := CASE WHEN jsonb_typeof(p_options) = 'object' THEN p_options ELSE '{}'::jsonb END;
  v_aware     boolean;
  v_skip      text[];
  v_all       text[];
  v_items     jsonb := '[]'::jsonb;
  v_plan      jsonb := '[]'::jsonb;
  v_emp       text;
  v_rec       numeric;
  v_left      numeric;
  v_take      numeric;
  v_total_rec numeric := 0;
  v_ids       text[] := '{}';
  a           record;
BEGIN
  IF p_tenant_id IS NULL OR coalesce(trim(p_run_id), '') = '' THEN
    RAISE EXCEPTION 'A pay run needs a shop and a run id.' USING ERRCODE = '22023';
  END IF;
  -- advance: SECURITY DEFINER now, so the gate RLS used to apply is checked here.
  PERFORM public._payroll_run_guard(p_tenant_id);
  IF jsonb_typeof(p_items) IS DISTINCT FROM 'array' OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'A pay run needs at least one person in it.' USING ERRCODE = '22023';
  END IF;
  IF v_method NOT IN ('CASH', 'UPI', 'BANK', 'CARD') THEN
    RAISE EXCEPTION 'Unknown way of paying: %', p_payment_method USING ERRCODE = '22023';
  END IF;

  -- The pay date is the last day the run covers. The period is 'YYYY-MM' for
  -- a month or 'YYYY-MM-DD/YYYY-MM-DD' for any other window.
  IF p_period ~ '^\d{4}-\d{2}-\d{2}/\d{4}-\d{2}-\d{2}$' THEN
    v_pay_date := greatest(split_part(p_period, '/', 1), split_part(p_period, '/', 2));
    PERFORM v_pay_date::date, split_part(p_period, '/', 1)::date;
  ELSIF p_period ~ '^\d{4}-(0[1-9]|1[0-2])$' THEN
    v_pay_date := to_char((to_date(p_period || '-01', 'YYYY-MM-DD') + interval '1 month - 1 day')::date, 'YYYY-MM-DD');
  ELSE
    RAISE EXCEPTION 'Cannot read the pay period "%".', p_period USING ERRCODE = '22023';
  END IF;

  -- Sent before? Hand back what is already saved and write nothing.
  SELECT * INTO v_existing FROM public.payroll WHERE id = p_run_id;
  IF FOUND THEN
    IF v_existing.tenant_id IS DISTINCT FROM p_tenant_id THEN
      RAISE EXCEPTION 'That run id belongs to another shop.' USING ERRCODE = '42501';
    END IF;
    RETURN jsonb_build_object('run', to_jsonb(v_existing), 'expenses', 0, 'replayed', true);
  END IF;

  -- advance: work out each person's recovery BEFORE anything is written. The
  -- client's own recovery figures, if any, are ignored: netPay as sent is what
  -- the person earned for this run.
  v_aware := coalesce(v_opts ->> 'advance_aware', '') = 'true';
  v_skip  := ARRAY(SELECT jsonb_array_elements_text(CASE WHEN jsonb_typeof(v_opts -> 'skip_advance') = 'array'
                                                         THEN v_opts -> 'skip_advance' ELSE '[]'::jsonb END));
  v_all   := ARRAY(SELECT jsonb_array_elements_text(CASE WHEN jsonb_typeof(v_opts -> 'recover_all') = 'array'
                                                         THEN v_opts -> 'recover_all' ELSE '[]'::jsonb END));

  -- advance: lock every open advance of everyone in the run, in one fixed
  -- order (by id), so two runs at once queue here instead of both taking the
  -- same money, and cannot deadlock each other.
  PERFORM 1 FROM public.staff_advances
   WHERE tenant_id = p_tenant_id AND deleted_at IS NULL AND status <> 'CANCELLED'
     AND employee_id IN (SELECT i ->> 'employeeId' FROM jsonb_array_elements(p_items) AS i)
   ORDER BY id FOR UPDATE;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    v_net := coalesce((v_item->>'netPay')::numeric, 0);
    IF v_net < 0 THEN
      RAISE EXCEPTION 'Net pay cannot be negative (%).', v_item->>'employeeName' USING ERRCODE = '22023';
    END IF;
    v_emp := v_item->>'employeeId';
    v_rec := 0;
    IF v_net > 0 AND coalesce(v_emp, '') <> '' AND NOT (v_emp = ANY (v_skip)) THEN
      v_left := v_net;
      FOR a IN SELECT advance_id, outstanding, recovery_per_run FROM public.staff_advance_status
                WHERE tenant_id = p_tenant_id AND employee_id = v_emp AND outstanding > 0
                ORDER BY given_on, created_at, advance_id LOOP
        EXIT WHEN v_left <= 0;
        v_take := least(v_left, a.outstanding,
                        CASE WHEN v_emp = ANY (v_all) THEN a.outstanding ELSE a.recovery_per_run END);
        CONTINUE WHEN v_take <= 0;
        v_plan := v_plan || jsonb_build_object('advance_id', a.advance_id, 'employee_id', v_emp, 'amount', v_take);
        v_ids := v_ids || a.advance_id;
        v_rec := v_rec + v_take;
        v_left := v_left - v_take;
      END LOOP;
    END IF;
    IF v_rec > 0 AND NOT v_aware THEN
      RAISE EXCEPTION 'APP_UPDATE_REQUIRED: % has a staff advance to take back from this pay. Update the app to run payroll.',
        coalesce(v_item->>'employeeName', 'Someone') USING ERRCODE = 'P0001';
    END IF;
    IF v_aware OR v_rec > 0 OR v_item ? 'advanceRecovered' OR v_item ? 'earnedNet' THEN
      v_item := v_item || jsonb_build_object('earnedNet', v_net, 'advanceRecovered', v_rec, 'netPay', v_net - v_rec);
    END IF;
    v_total_rec := v_total_rec + v_rec;
    v_items := v_items || jsonb_build_array(v_item);
  END LOOP;

  INSERT INTO public.payroll (
    id, tenant_id, period, items,
    total_base, total_net, total_overtime, total_commission, total_bonus, total_deductions,
    processed_at
  )
  SELECT
    p_run_id, p_tenant_id, p_period, v_items,
    coalesce(sum((i->>'basePay')::numeric), 0),
    coalesce(sum((i->>'netPay')::numeric), 0),
    coalesce(sum((i->>'overtime')::numeric), 0),
    coalesce(sum((i->>'commission')::numeric), 0),
    coalesce(sum((i->>'bonus')::numeric), 0),
    coalesce(sum((i->>'deductions')::numeric), 0),
    coalesce(p_processed_at, to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'))
  FROM jsonb_array_elements(v_items) AS i
  RETURNING * INTO v_existing;

  -- One salary expense per person paid. This is what puts the payout in
  -- DayBook and the P&L, and on the Cash / UPI / Bank account.
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items) LOOP
    v_net := coalesce((v_item->>'netPay')::numeric, 0);
    IF v_net < 0 THEN
      RAISE EXCEPTION 'Net pay cannot be negative (%).', v_item->>'employeeName' USING ERRCODE = '22023';
    END IF;
    -- advance: the recovered part, so the salary expense stays gross. Method
    -- ADVANCE: no cash moves, and the GL credits 1300.
    IF coalesce((v_item->>'advanceRecovered')::numeric, 0) > 0 THEN
      INSERT INTO public.expenses (id, tenant_id, category, amount, note, date, payment_method, payroll_id)
      VALUES (
        'PAYADV-' || p_run_id || '-' || (v_item->>'employeeId'),
        p_tenant_id, 'Salary', (v_item->>'advanceRecovered')::numeric,
        'Payroll ' || p_period || ' — ' || coalesce(v_item->>'employeeName', '') || ' (advance taken back)',
        v_pay_date, 'ADVANCE', p_run_id
      );
      v_expenses := v_expenses + 1;
    END IF;
    CONTINUE WHEN v_net = 0;
    IF coalesce(v_item->>'employeeId', '') = '' THEN
      RAISE EXCEPTION 'A pay line has no employee.' USING ERRCODE = '22023';
    END IF;
    INSERT INTO public.expenses (id, tenant_id, category, amount, note, date, payment_method, payroll_id)
    VALUES (
      'PAY-' || p_run_id || '-' || (v_item->>'employeeId'),
      p_tenant_id, 'Salary', v_net,
      'Payroll ' || p_period || ' — ' || coalesce(v_item->>'employeeName', ''),
      v_pay_date, v_method, p_run_id
    );
    v_expenses := v_expenses + 1;
  END LOOP;

  -- advance: one RECOVERY entry per advance taken from.
  INSERT INTO public.staff_advance_entries
    (id, tenant_id, advance_id, employee_id, kind, amount, payroll_id, expense_id, on_date, created_by)
  SELECT 'ADVREC-' || p_run_id || '-' || (x ->> 'advance_id'), p_tenant_id, x ->> 'advance_id', x ->> 'employee_id',
         'RECOVERY', (x ->> 'amount')::numeric, p_run_id, 'PAYADV-' || p_run_id || '-' || (x ->> 'employee_id'),
         v_pay_date::date, (auth.uid())::text
    FROM jsonb_array_elements(v_plan) AS x;
  PERFORM public._staff_advance_refresh_status(p_tenant_id, v_ids);

  RETURN jsonb_build_object('run', to_jsonb(v_existing), 'expenses', v_expenses, 'replayed', false,
                            'advance_recovered', v_total_rec, 'recoveries', v_plan);
END;
$function$;

ALTER FUNCTION public.process_payroll_run(uuid,text,text,text,jsonb,text,jsonb) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.process_payroll_run(uuid,text,text,text,jsonb,text,jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.process_payroll_run(uuid,text,text,text,jsonb,text,jsonb) TO authenticated, service_role;

-- ── 4. check: everything is as production has it ───────────────────────────
DO $check$
DECLARE
  r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('post_expense_to_ledger', 'public.post_expense_to_ledger()', 'b93b80d3b3e83e493fe7b8f8949a8dce', ARRAY['postgres=X/postgres', 'service_role=X/postgres']),
    ('gl_post_expenses', 'public.gl_post_expenses()', '9b263a96f22777519beed1288c282318', ARRAY['postgres=X/postgres', 'service_role=X/postgres']),
    ('seed_tenant_chart_of_accounts', 'public.seed_tenant_chart_of_accounts()', 'e17dcad3660f978dbfdfc5ff7b53e22c', ARRAY['postgres=X/postgres', 'service_role=X/postgres']),
    ('process_payroll_run', 'public.process_payroll_run(uuid,text,text,text,jsonb,text,jsonb)', 'ea4d80518f29b10c6f9293c268d9a1c2', ARRAY['authenticated=X/postgres', 'postgres=X/postgres', 'service_role=X/postgres'])
  ) AS x(fn, sig, md5, acl) LOOP
    IF (SELECT count(*) FROM pg_proc WHERE proname = r.fn AND pronamespace = 'public'::regnamespace) <> 1 THEN
      RAISE EXCEPTION '%: not exactly one signature', r.fn;
    END IF;
    IF (SELECT md5(prosrc) || '|' || provolatile::text || '|' || prosecdef::text || '|' || proconfig::text || '|' || pg_get_userbyid(proowner)::text
          FROM pg_proc WHERE oid = r.sig::regprocedure) IS DISTINCT FROM r.md5 || '|v|true|{search_path=public}|postgres' THEN
      RAISE EXCEPTION '%: body, volatility, SECURITY DEFINER, settings or owner differ from production''s', r.fn;
    END IF;
    IF (SELECT array_agg(x::text ORDER BY x::text COLLATE "C") FROM pg_proc p, unnest(p.proacl) x WHERE p.oid = r.sig::regprocedure) IS DISTINCT FROM r.acl THEN
      RAISE EXCEPTION '%: grants differ from production''s', r.fn;
    END IF;
  END LOOP;

  FOR r IN SELECT * FROM (VALUES
    ('staff_advances', 'a3b93506f1dad35c8f46534283fce48e'),
    ('staff_advance_entries', 'e50c1e1db81fdc678da60f5a0a2445db'),
    ('staff_advance_status', 'ff50de3273445f942c0b66433f2e9305'),
    ('staff_advance_balances', 'ea31757b2f60e6d641d3881d138cda31'),
    ('staff_advance_history', '73c7f5dea0fbf0c7675dea66ee2979cb')
  ) AS x(name, md5) LOOP
    IF md5(pg_temp.shape_20270271(r.name)) IS DISTINCT FROM r.md5 THEN
      RAISE EXCEPTION '%: columns, constraints, indexes, policies, definition or grants differ from production''s', r.name;
    END IF;
  END LOOP;
END $check$;

DROP FUNCTION pg_temp.shape_20270271(text);

NOTIFY pgrst, 'reload schema';
