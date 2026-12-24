-- Every function Postgres runs on behalf of a writer or reader (index
-- predicate or expression, CHECK, generated column, default, RLS policy,
-- trigger WHEN, view) must be executable by each API role that can use the
-- table; otherwise that role's writes fail with 42501, some of the time only
-- (an update that touches no index passes). Found with _bill_date_odd
-- (20270207). Rolled back (the final RAISE). DEV only.
--   1  the sweep: no such function is missing EXECUTE, but for the accepted
--      cases named below
--   2  a signed-in owner writes sales, invoices and estimates directly, as the
--      phone and the web do, three times each, normal and odd dates
CREATE FUNCTION pg_temp.go(p_user uuid, p_sql text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE r text; n int;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true),
          set_config('request.jwt.claim.sub', p_user::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    EXECUTE p_sql;
    GET DIAGNOSTICS n = ROW_COUNT;
    r := n || ' row';
  EXCEPTION WHEN OTHERS THEN r := SQLSTATE || ' ' || SQLERRM;
  END;
  EXECUTE 'RESET ROLE';
  RETURN r;
END $$;

CREATE TEMP VIEW _sweep AS
WITH dep AS (
  SELECT 'index ' || ic.relname AS place, i.indrelid AS tab, d.refobjid AS fn, NULL::oid[] AS roles, 'w' AS need
    FROM pg_index i JOIN pg_class ic ON ic.oid = i.indexrelid
    JOIN pg_depend d ON d.classid = 'pg_class'::regclass AND d.objid = i.indexrelid AND d.refclassid = 'pg_proc'::regclass
  UNION
  SELECT 'check ' || c.conname, c.conrelid, d.refobjid, NULL, 'w'
    FROM pg_constraint c
    JOIN pg_depend d ON d.classid = 'pg_constraint'::regclass AND d.objid = c.oid AND d.refclassid = 'pg_proc'::regclass
   WHERE c.contype IN ('c', 'x') AND c.conrelid <> 0
  UNION
  SELECT CASE WHEN a.attgenerated <> '' THEN 'generated ' ELSE 'default ' END || a.attname, ad.adrelid, d.refobjid, NULL,
         CASE WHEN a.attgenerated <> '' THEN 'w' ELSE 'a' END
    FROM pg_attrdef ad JOIN pg_attribute a ON a.attrelid = ad.adrelid AND a.attnum = ad.adnum
    JOIN pg_depend d ON d.classid = 'pg_attrdef'::regclass AND d.objid = ad.oid AND d.refclassid = 'pg_proc'::regclass
  UNION
  SELECT 'policy ' || p.polname, p.polrelid, d.refobjid, p.polroles,
         CASE p.polcmd WHEN 'r' THEN 'r' WHEN 'a' THEN 'a' WHEN 'w' THEN 'u' WHEN 'd' THEN 'd' ELSE '*' END
    FROM pg_policy p
    JOIN pg_depend d ON d.classid = 'pg_policy'::regclass AND d.objid = p.oid AND d.refclassid = 'pg_proc'::regclass
  UNION
  SELECT 'trigger when ' || t.tgname, t.tgrelid, d.refobjid, NULL, 'w'
    FROM pg_trigger t
    JOIN pg_depend d ON d.classid = 'pg_trigger'::regclass AND d.objid = t.oid AND d.refclassid = 'pg_proc'::regclass
   WHERE NOT t.tgisinternal AND t.tgqual IS NOT NULL AND d.refobjid <> t.tgfoid
  UNION
  SELECT 'view', r.ev_class, d.refobjid, NULL, 'r'
    FROM pg_rewrite r JOIN pg_class v ON v.oid = r.ev_class AND v.relkind = 'v'
    JOIN pg_depend d ON d.classid = 'pg_rewrite'::regclass AND d.objid = r.oid AND d.refclassid = 'pg_proc'::regclass
), x AS (
  SELECT DISTINCT dep.place, c.relname, dep.fn, ro.rolname, has_function_privilege(ro.oid, dep.fn, 'EXECUTE') AS ok
    FROM dep JOIN pg_class c ON c.oid = dep.tab AND c.relnamespace = 'public'::regnamespace
    JOIN pg_roles ro ON ro.rolname IN ('anon', 'authenticated', 'service_role')
   WHERE (dep.roles IS NULL OR 0 = ANY (dep.roles) OR ro.oid = ANY (dep.roles))
     AND NOT (dep.place LIKE 'policy %' AND ro.rolbypassrls)
     AND CASE dep.need
           WHEN 'r' THEN has_table_privilege(ro.oid, c.oid, 'SELECT')
           WHEN 'a' THEN has_table_privilege(ro.oid, c.oid, 'INSERT')
           WHEN 'u' THEN has_table_privilege(ro.oid, c.oid, 'UPDATE')
           WHEN 'd' THEN has_table_privilege(ro.oid, c.oid, 'DELETE')
           WHEN 'w' THEN has_table_privilege(ro.oid, c.oid, 'INSERT') OR has_table_privilege(ro.oid, c.oid, 'UPDATE')
           ELSE has_table_privilege(ro.oid, c.oid, 'SELECT') OR has_table_privilege(ro.oid, c.oid, 'INSERT')
             OR has_table_privilege(ro.oid, c.oid, 'UPDATE') OR has_table_privilege(ro.oid, c.oid, 'DELETE') END
)
SELECT x.fn::regprocedure::text AS function, split_part(x.place, ' ', 1) AS used_in, x.rolname AS role, x.ok AS can_execute,
       count(*) AS places,
       CASE WHEN x.ok THEN left(string_agg(DISTINCT x.relname, ', '), 60) ELSE string_agg(DISTINCT x.relname || ' (' || x.place || ')', ', ') END AS where_used
  FROM x GROUP BY 1, 2, 3, 4 ORDER BY x.ok, 1, 2, 3;

DO $t$
DECLARE
  k text := 'SG' || substr(md5(gen_random_uuid()::text), 1, 6) || '-';
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid();
  v text; q record; i int; n int := 0; ok text[] := '{}';
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  SELECT string_agg(format('%s (%s) for %s: %s', s.function, s.used_in, s.role, s.where_used), E'\n  ') INTO v
    FROM _sweep s
   WHERE NOT s.can_execute
     -- accepted: anon has the default table grants but no policy lets it see
     -- or write a row of these tables, so it is refused either way
     AND (s.function, s.used_in, s.role) NOT IN (
       ('_bill_date_odd(text)',  'index',  'anon'),
       ('can_write_daybook()',   'policy', 'anon'));
  IF v IS NOT NULL THEN
    RAISE EXCEPTION E'FAIL 1: no EXECUTE on a function the table needs:\n  %', v;
  END IF;
  ok := ok || format('1: %s function uses checked', (SELECT count(*) FROM _sweep));
  IF (SELECT count(*) FROM pg_indexes WHERE schemaname = 'public' AND indexdef LIKE '%_bill_date_odd(%') <> 3 THEN
    RAISE EXCEPTION 'FAIL 2: the three odd-date indexes are not here, so part 2 would prove nothing';
  END IF;

  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'grants ' || k, lower(k) || 'x');
  INSERT INTO public.users (id, name, tenant_id, roles, permissions) VALUES (u::text, 'owner', t, ARRAY['OWNER'], '{}'::jsonb);
  INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'C', t, 'client');
  FOR q IN SELECT * FROM (VALUES
      ('sales insert',            format('INSERT INTO public.sales (id, tenant_id, "shopId", date, "paymentMethod", "paymentStatus", "totalAmount", "paidAmount", items) VALUES (%L || $i$ @ $i$, %L, %L, ''2026-12-10'', ''CASH'', ''UNPAID'', 100, 0, ''[]'')', k || 'S', t, k || 'C')),
      ('sales insert, odd date',  format('INSERT INTO public.sales (id, tenant_id, date, "paymentMethod", "paymentStatus", "totalAmount", "paidAmount", items) VALUES (%L || $i$ @ $i$, %L, ''10-12-2026'', ''CREDIT'', ''UNPAID'', 100, 0, ''[]'')', k || 'O', t)),
      ('sales paid + status',     format('UPDATE public.sales SET "paidAmount" = 10 * @, "paymentStatus" = ''PARTIAL'' WHERE id = %L', k || 'S 1 ')),
      ('sales date',              format('UPDATE public.sales SET date = ''2026-12-1'' || @ WHERE id = %L', k || 'S 1 ')),
      ('sales soft delete',       format('UPDATE public.sales SET deleted_at = now() WHERE id = %L || $i$ @ $i$', k || 'S')),
      ('invoices insert',         format('INSERT INTO public.invoices (id, tenant_id, invoice_number, invoice_date, grand_total, payment_status) VALUES (%L || $i$ @ $i$, %L, %L || $i$@$i$, ''2026-12-10'', 100, ''PENDING'')', k || 'I', t, k || 'N')),
      ('invoices payment_status', format('UPDATE public.invoices SET payment_status = (ARRAY[''PARTIAL'', ''PAID'', ''PENDING''])[@] WHERE id = %L', k || 'I 1 ')),
      ('invoices date',           format('UPDATE public.invoices SET invoice_date = ''2026-12-1'' || @ WHERE id = %L', k || 'I 1 ')),
      ('estimates insert',        format('INSERT INTO public.estimates (id, tenant_id, estimate_number, estimate_date, doc_type, status) VALUES (gen_random_uuid(), %L, %L || $i$@$i$, ''2026-12-10'', ''MANUAL_INVOICE'', ''SENT'')', t, k || 'E')),
      ('estimates date',          format('UPDATE public.estimates SET estimate_date = ''2026-12-1'' || @ WHERE tenant_id = %L AND estimate_number = %L', t, k || 'E1')),
      ('estimates soft delete',   format('UPDATE public.estimates SET deleted_at = now() WHERE tenant_id = %L AND estimate_number = %L || $i$@$i$', t, k || 'E'))) x(what, stmt)
  LOOP
    FOR i IN 1..3 LOOP
      v := pg_temp.go(u, replace(q.stmt, '@', i::text));
      IF v <> '1 row' THEN RAISE EXCEPTION 'FAIL 2 % (%): %', q.what, i, v; END IF;
      n := n + 1;
    END LOOP;
    ok := ok || ('2: ' || q.what || ' ok');
  END LOOP;
  RAISE EXCEPTION 'ALL OK (rolled back, % writes):%', n, E'\n  ' || array_to_string(ok, E'\n  ');
END
$t$;
