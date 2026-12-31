-- client_payment_row_rules (20270241). Rolled back (the final RAISE). DEV only.
-- Every write runs as the role authenticated, sent three times.
--   both paths (direct INSERT, settle_client_payment), a login with no
--   permission at all: a good payment is recorded under that login whatever
--   recorded_by says; another shop's client, no client, a deleted client,
--   0, negative, NaN, a date in 2020 / 2030 / the day after tomorrow / not a
--   date: refused with a sentence, nothing written
--   dates that pass: tomorrow, 40 days late (offline phone), the first day
--   the phone's calendar offers, exactly 3 years, before the shop was made,
--   none
--   old phones' rows (1.5.47 to 1.7.38) as they send them, upsert included
--   an edit: recorded_by cannot be changed; bad values refused; an old bad
--   row can still be noted, corrected and deleted
--   the bill's counter payment: a wrong device clock and a deleted client
--   still save; booked by the bill's login; a direct INSERT cannot pass as it
--   settle_sale_payment on a bill of a deleted client
--   forged in the bill's own transaction (direct, settle_client_payment):
--   judged as any payment
--   a login of another shop, an off login, anon: one and the same refusal for
--   a live, a deleted and an unknown client
--   a resend (upsert) of a saved payment after its client was deleted passes
--   when nothing changed; a changed amount, date or client is judged
--   a restore and a server job (no login) keep the row as it is
CREATE OR REPLACE FUNCTION pg_temp.as_user(p_user uuid) RETURNS void
LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims', CASE WHEN p_user IS NULL THEN '' ELSE json_build_object('sub', p_user, 'role', 'authenticated')::text END, true),
         set_config('request.jwt.claim.sub', COALESCE(p_user::text, ''), true);
$$;
CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want;
  END IF;
END $$;
-- one statement as the role authenticated: 'ok', or hint|message
CREATE OR REPLACE FUNCTION pg_temp.go(p_user uuid, p_sql text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE r text := 'ok'; h text; m text;
BEGIN
  PERFORM pg_temp.as_user(p_user);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS h = PG_EXCEPTION_HINT, m = MESSAGE_TEXT;
    r := COALESCE(NULLIF(h, ''), SQLSTATE) || '|' || m;
  END;
  EXECUTE 'RESET ROLE';
  RETURN r;
END $$;
-- the row, and the shop's books: owed and cash
CREATE OR REPLACE FUNCTION pg_temp.st(p_id text, p_tenant uuid) RETURNS text
LANGUAGE sql AS $$
  SELECT COALESCE((SELECT format('%s %s by %s', amount, COALESCE(date, '-'), COALESCE((SELECT name FROM public.users WHERE id = recorded_by), recorded_by, '-'))
                     FROM public.client_payments WHERE id = p_id), 'no row')
      || format(' | rows %s cash %s', (SELECT count(*) FROM public.client_payments WHERE tenant_id = p_tenant),
                (SELECT COALESCE(SUM(amount), 0) FROM public.account_transactions WHERE tenant_id = p_tenant));
$$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t uuid := gen_random_uuid(); t2 uuid := gen_random_uuid();
  uo uuid := gen_random_uuid(); un uuid := gen_random_uuid(); ux uuid := gen_random_uuid(); ua uuid := gen_random_uuid(); uf uuid := gen_random_uuid();
  d date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  k text; ok text[] := '{}'; q record; p text; v text; a text; b text; sq text; pid text; i int := 0; n int; s0 text;
BEGIN
  ALTER TABLE public.users DROP CONSTRAINT IF EXISTS users_status_allowed;  -- 20270248: this test stores other spellings; rolled back
  PERFORM set_config('lock_timeout', '10s', true);
  k := 'PR' || tag || '-';
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'rules ' || tag, 'pr-' || tag), (t2, 'rules other ' || tag, 'pr2-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles, permissions) VALUES
    (uo::text, 'owner',   t,  ARRAY['OWNER'],        '{}'::jsonb),
    (un::text, 'nothing', t,  ARRAY['CUSTOM'],       '{}'::jsonb),
    (ua::text, 'admin',   t2, ARRAY['GLOBAL_ADMIN'], '{}'::jsonb),
    (ux::text, 'other',   t2, ARRAY['OWNER'],        '{}'::jsonb),
    (uf::text, 'off',     t,  ARRAY['OWNER'],        '{}'::jsonb);
  UPDATE public.users SET status = 'inactive' WHERE id = uf::text;
  PERFORM pg_temp.as_user(uo);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.clients (id, tenant_id, name, deleted_at) VALUES
    (k || 'C', t, 'client', NULL), (k || 'G', t, 'gone', now()), (k || 'X', t2, 'other shop client', NULL);

  -- both paths, one table; the login has no permission at all
  FOR q IN SELECT * FROM (VALUES
      ('good',               k||'C', '100',    d::text,                     'ok'),
      ('tomorrow',           k||'C', '1',      (d+1)::text,                 'ok'),
      ('40 days late',       k||'C', '2',      (d-40)::text,                'ok'),
      ('phone calendar start', k||'C', '3',    (extract(year FROM d)::int - 2)::text || '-01-01', 'ok'),
      ('3 years',            k||'C', '4',      (d - interval '3 years')::date::text, 'ok'),
      ('no date',            k||'C', '5',      NULL,                        'ok'),
      ('other shop client',  k||'X', '100',    d::text,                     'PAYMENT_CLIENT_NOT_FOUND'),
      ('unknown client',     k||'Z', '100',    d::text,                     'PAYMENT_CLIENT_NOT_FOUND'),
      ('no client',          NULL,   '100',    d::text,                     'PAYMENT_CLIENT_NOT_FOUND'),
      ('deleted client',     k||'G', '100',    d::text,                     'PAYMENT_CLIENT_DELETED'),
      ('zero',               k||'C', '0',      d::text,                     'AMOUNT'),
      ('negative',           k||'C', '-5',     d::text,                     'AMOUNT'),
      ('no amount',          k||'C', NULL,     d::text,                     'AMOUNT'),
      ('NaN',                k||'C', 'NaN',    d::text,                     'PAYMENT_AMOUNT_BAD'),
      ('Infinity',           k||'C', 'Infinity', d::text,                   'PAYMENT_AMOUNT_BAD'),
      ('2020',               k||'C', '100',    '2020-01-01',                'PAYMENT_DATE_OLD'),
      ('3 years and a day',  k||'C', '100',    ((d - interval '3 years')::date - 1)::text, 'PAYMENT_DATE_OLD'),
      ('day after tomorrow', k||'C', '100',    (d+2)::text,                 'PAYMENT_DATE_FUTURE'),
      ('2030',               k||'C', '100',    '2030-01-01',                'PAYMENT_DATE_FUTURE')) x(what, client, amount, dt, want)
  LOOP
    FOREACH p IN ARRAY ARRAY['direct', 'settle'] LOOP
      i := i + 1; pid := k || 'P' || i;
      sq := CASE p WHEN 'direct' THEN format('INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date, payment_method, recorded_by) VALUES (%L, %L, %L, %L, %L, ''CASH'', %L)', pid, t, q.client, q.amount, q.dt, uo)
                   ELSE format('SELECT public.settle_client_payment(p_id => %L, p_tenant_id => %L, p_client_id => %L, p_amount => %L, p_date => %L, p_method => ''CASH'', p_notes => NULL, p_recorded_by => %L)', pid, t, q.client, q.amount, q.dt, uo) END;
      s0 := pg_temp.st(pid, t);
      v := pg_temp.go(un, sq); a := pg_temp.st(pid, t);
      b := pg_temp.go(un, sq) || ' / ' || pg_temp.go(un, sq);
      PERFORM pg_temp.eqt(p || ' resend ' || q.what, pg_temp.st(pid, t), a);
      IF q.want = 'ok' THEN
        PERFORM pg_temp.eqt(p || ' ' || q.what, v, 'ok');
        PERFORM pg_temp.eqt(p || ' row ' || q.what, split_part(a, ' | ', 1), format('%s %s by nothing', q.amount, COALESCE(q.dt, '-')));
      ELSE
        PERFORM pg_temp.eqt(p || ' ' || q.what, CASE WHEN q.want = 'AMOUNT' THEN (v ~* 'amount must be')::text ELSE split_part(v, '|', 1) END,
                            CASE WHEN q.want = 'AMOUNT' THEN 'true' ELSE q.want END);
        PERFORM pg_temp.eqt(p || ' resent refusal ' || q.what, b, v || ' / ' || v);
        PERFORM pg_temp.eqt(p || ' nothing written ' || q.what, a, s0);
      END IF;
      IF p = 'direct' OR v NOT LIKE 'ok%' THEN ok := ok || format('%s %s: %s', p, q.what, v); END IF;
    END LOOP;
  END LOOP;
  FOREACH v IN ARRAY ARRAY['soon', '2026-13-45', 'infinity', '0000-01-01', '12026-01-01', '026-01-01', d || ' BC', d || 'T10:20:30 BC', d || 'T99:00', d || 'T10:00+99:00', d || ' x'] LOOP
    PERFORM pg_temp.eqt('date ' || v, split_part(pg_temp.go(un, format('INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date) VALUES (%L, %L, %L, 5, %L)', k || 'BD', t, k || 'C', v)), '|', 1), 'PAYMENT_DATE_BAD');
  END LOOP;

  -- old phones, as they send it: 1.5.47 upsert with no recorded_by, a time in the date
  sq := format('INSERT INTO public.client_payments (id, tenant_id, client_id, amount, payment_method, date) VALUES (%L, %L, %L, 10, ''CASH'', %L)'
            || ' ON CONFLICT (id) DO UPDATE SET tenant_id = EXCLUDED.tenant_id, client_id = EXCLUDED.client_id, amount = EXCLUDED.amount, payment_method = EXCLUDED.payment_method, date = EXCLUDED.date',
            k || 'UP', t, k || 'C', d);
  PERFORM pg_temp.eqt('upsert', pg_temp.go(uo, sq) || pg_temp.go(uo, sq) || pg_temp.go(uo, sq), 'okokok');
  PERFORM pg_temp.eqt('upsert row', split_part(pg_temp.st(k || 'UP', t), ' | ', 1), format('10 %s by owner', d));
  PERFORM pg_temp.eqt('iso dates', pg_temp.go(un, format('INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date) VALUES (%L, %L, %L, 1, %L), (%L, %L, %L, 1, %L), (%L, %L, %L, 1, %L)',
      k || 'T1', t, k || 'C', d || 'T10:20:30.123456Z', k || 'T2', t, k || 'C', d || ' 10:20:30+05:30', k || 'T3', t, k || 'C', d || 'T10:20:30.123456')), 'ok');
  PERFORM pg_temp.eqt('timestamp date', pg_temp.go(un, format('INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date, notes) VALUES (%L, %L, %L, 5, %L, '''')', k || 'TS', t, k || 'C', d || 'T10:20:30.123')), 'ok');
  ok := ok || 'old phone: upsert x3 ok, recorded by the login; date with a time ok'::text;
  -- a global admin collecting for the shop is recorded as himself
  PERFORM pg_temp.eqt('admin', pg_temp.go(ua, format('INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date, recorded_by) VALUES (%L, %L, %L, 6, %L, %L)', k || 'AD', t, k || 'C', d, uo)), 'ok');
  PERFORM pg_temp.eqt('admin row', split_part(pg_temp.st(k || 'AD', t), ' | ', 1), format('6 %s by admin', d));

  -- sent again after the client was deleted (the phone never heard the first answer)
  INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'L', t, 'left later');
  sq := 'INSERT INTO public.client_payments (id, tenant_id, client_id, amount, payment_method, date%s) VALUES (%L, %L, %L, %s, ''CASH'', %L%s)'
     || ' ON CONFLICT (id) DO UPDATE SET tenant_id = EXCLUDED.tenant_id, client_id = EXCLUDED.client_id, amount = EXCLUDED.amount, payment_method = EXCLUDED.payment_method, date = EXCLUDED.date%s';
  PERFORM pg_temp.eqt('late first', pg_temp.go(uo, format(sq, '', k || 'LT', t, k || 'L', '10', d, '', '')), 'ok');
  PERFORM pg_temp.eqt('late settle first', pg_temp.go(uo, format('SELECT public.settle_client_payment(p_id => %L, p_tenant_id => %L, p_client_id => %L, p_amount => 3, p_date => %L, p_method => ''CASH'', p_notes => NULL, p_recorded_by => %L)', k || 'LS', t, k || 'L', d, uo)), 'ok');
  -- settled, so the client can be deleted: 13 billed, 13 received
  PERFORM pg_temp.eqt('late bill', pg_temp.go(uo, format('SELECT public.process_sale(p_id => %L, p_shop_id => %L, p_items => ''[]''::jsonb, p_total_amount => 13, p_payment_method => ''CREDIT'', p_payment_status => ''UNPAID'', p_date => %L, p_user_id => %L, p_tenant_id => %L, p_paid_amount => 0)', k || 'LB', k || 'L', d, uo, t)), 'ok');
  UPDATE public.clients SET deleted_at = now() WHERE id = k || 'L';
  s0 := pg_temp.st(k || 'LT', t);
  FOR i IN 1..3 LOOP
    PERFORM pg_temp.eqt('late resend', pg_temp.go(uo, format(sq, '', k || 'LT', t, k || 'L', '10', d, '', '')), 'ok');
    PERFORM pg_temp.eqt('late resend, other recorder', pg_temp.go(uo, format(sq, ', recorded_by', k || 'LT', t, k || 'L', '10', d, format(', %L', ux), ', recorded_by = EXCLUDED.recorded_by')), 'ok');
    PERFORM pg_temp.eqt('late do nothing', pg_temp.go(un, format('INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date) VALUES (%L, %L, %L, 10, %L) ON CONFLICT (id) DO NOTHING', k || 'LT', t, k || 'L', d)), 'ok');
    PERFORM pg_temp.eqt('late plain insert', split_part(pg_temp.go(un, format('INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date) VALUES (%L, %L, %L, 10, %L)', k || 'LT', t, k || 'L', d)), '|', 1), '23505');
    v := pg_temp.go(uo, format('SELECT public.settle_client_payment(p_id => %L, p_tenant_id => %L, p_client_id => %L, p_amount => 3, p_date => %L, p_method => ''CASH'', p_notes => NULL, p_recorded_by => %L)', k || 'LS', t, k || 'L', d, uo));
    PERFORM pg_temp.eqt('late settle resend', v, 'ok');
  END LOOP;
  PERFORM pg_temp.eqt('late resend books', pg_temp.st(k || 'LT', t), s0);
  PERFORM pg_temp.eqt('late, changed amount', split_part(pg_temp.go(uo, format(sq, '', k || 'LT', t, k || 'L', '0', d, '', '')), '|', 1), 'PAYMENT_AMOUNT_BAD');
  PERFORM pg_temp.eqt('late, changed date', split_part(pg_temp.go(uo, format(sq, '', k || 'LT', t, k || 'L', '10', '2030-01-01', '', '')), '|', 1), 'PAYMENT_DATE_FUTURE');
  PERFORM pg_temp.eqt('late, changed client', split_part(pg_temp.go(uo, format(sq, '', k || 'LT', t, k || 'G', '10', d, '', '')), '|', 1), 'PAYMENT_CLIENT_DELETED');
  PERFORM pg_temp.eqt('late, new id', split_part(pg_temp.go(uo, format(sq, '', k || 'LN', t, k || 'L', '10', d, '', '')), '|', 1), 'PAYMENT_CLIENT_DELETED');
  PERFORM pg_temp.eqt('late refusals wrote nothing', pg_temp.st(k || 'LT', t), s0);
  ok := ok || 'resend of a saved payment after its client was deleted: upsert, DO NOTHING, settle ok x3, books unchanged; plain insert 23505; changed amount / date / client and a new id refused'::text;

  -- whose shop comes first: the same answer for a live, a deleted and an unknown client
  FOR q IN SELECT * FROM (VALUES ('live', k || 'C'), ('deleted', k || 'G'), ('unknown', k || 'Z'), ('own', k || 'X')) x(what, client) LOOP
    sq := format('INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date) VALUES (%L, %L, %L, 1, %L)', k || 'SPY', t, q.client, d);
    a := '42501|new row violates row-level security policy for table "client_payments"';
    PERFORM pg_temp.eqt('other shop ' || q.what, pg_temp.go(ux, sq), a);
    PERFORM pg_temp.eqt('off login ' || q.what, pg_temp.go(uf, sq), a);
    PERFORM set_config('request.jwt.claims', '{"role": "anon"}', true), set_config('request.jwt.claim.sub', '', true);
    EXECUTE 'SET LOCAL ROLE anon';
    BEGIN
      EXECUTE sq; v := 'ok';
    EXCEPTION WHEN OTHERS THEN v := SQLSTATE || '|' || SQLERRM;
    END;
    EXECUTE 'RESET ROLE';
    PERFORM pg_temp.eqt('anon ' || q.what, v, a);
  END LOOP;
  ok := ok || 'other shop, off login, anon: the same 42501 for a live, deleted and unknown client'::text;

  -- edits
  PERFORM pg_temp.eqt('edit recorded_by', pg_temp.go(uo, format('UPDATE public.client_payments SET recorded_by = %L, amount = 11 WHERE id = %L', ux, k || 'UP')), 'ok');
  PERFORM pg_temp.eqt('edit recorded_by row', split_part(pg_temp.st(k || 'UP', t), ' | ', 1), format('11 %s by owner', d));
  FOR q IN SELECT * FROM (VALUES ('amount = 0', 'PAYMENT_AMOUNT_BAD'), ('amount = ''NaN''', 'PAYMENT_AMOUNT_BAD'), ('date = ''2030-01-01''', 'PAYMENT_DATE_FUTURE'),
      ('date = ''2020-01-01''', 'PAYMENT_DATE_OLD'), (format('client_id = %L', k || 'X'), 'PAYMENT_CLIENT_NOT_FOUND'), (format('client_id = %L', k || 'G'), 'PAYMENT_CLIENT_DELETED')) x(what, want) LOOP
    PERFORM pg_temp.eqt('edit ' || q.what, split_part(pg_temp.go(uo, format('UPDATE public.client_payments SET %s WHERE id = %L', q.what, k || 'UP')), '|', 1), q.want);
  END LOOP;
  PERFORM pg_temp.eqt('edit function', split_part(pg_temp.go(uo, format('SELECT public.edit_client_payment(%L, %L, 12, ''CASH'', ''2030-01-01'')', t, k || 'UP')), '|', 1), 'PAYMENT_DATE_FUTURE');
  -- a row from before the rules (put in as a restore does): note, amount, delete
  PERFORM pg_temp.as_user(uo);
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date, recorded_by) VALUES (k || 'OLD', t, k || 'G', 7, '2030-01-01', 'someone'), (k || 'ZERO', t, k || 'C', 0, '2019-01-01', NULL);
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.eqt('restore exact', (SELECT string_agg(format('%s %s %s', amount, date, COALESCE(recorded_by, '-')), ', ' ORDER BY id) FROM public.client_payments WHERE id IN (k || 'OLD', k || 'ZERO')), '7 2030-01-01 someone, 0 2019-01-01 -');
  PERFORM pg_temp.eqt('old row note', pg_temp.go(uo, format('UPDATE public.client_payments SET notes = ''x'' WHERE id = %L', k || 'OLD')), 'ok');
  PERFORM pg_temp.eqt('old row amount', pg_temp.go(uo, format('SELECT public.edit_client_payment(%L, %L, 8)', t, k || 'OLD')), 'ok');
  PERFORM pg_temp.eqt('old row delete', pg_temp.go(uo, format('SELECT public.delete_client_payment(%L, %L)', t, k || 'OLD')), 'ok');
  PERFORM pg_temp.eqt('old row deleted', (SELECT (deleted_at IS NOT NULL)::text FROM public.client_payments WHERE id = k || 'OLD'), 'true');
  ok := ok || 'edit: recorded_by kept, bad values refused; an old bad row: note, amount, delete ok; restore exact'::text;

  -- the bill's own counter payment
  FOR q IN SELECT * FROM (VALUES ('B1', k || 'C', d::text), ('B2', k || 'C', '2031-05-05'), ('B3', k || 'C', '2001-01-01'), ('B4', k || 'G', d::text)) x(id, client, dt) LOOP
    sq := format('SELECT public.process_sale(p_id => %L, p_shop_id => %L, p_items => ''[]''::jsonb, p_total_amount => 100, p_payment_method => ''CREDIT'', p_payment_status => ''PARTIAL'', p_date => %L, p_user_id => %L, p_tenant_id => %L, p_paid_amount => 30)', k || q.id, q.client, q.dt, uo, t);
    PERFORM pg_temp.eqt('bill ' || q.id, pg_temp.go(un, sq) || pg_temp.go(un, sq) || pg_temp.go(un, sq), 'okokok');
    PERFORM pg_temp.eqt('bill row ' || q.id, split_part(pg_temp.st('CP-' || k || q.id, t), ' | ', 1), format('30.00 %s by owner', q.dt));
  END LOOP;
  -- a payment on the bill of a deleted client
  v := pg_temp.go(un, format('SELECT public.settle_sale_payment(p_sale_id => %L, p_amount => 20, p_tenant_id => %L, p_method => ''CASH'', p_date => %L, p_op_id => %L)', k || 'B4', t, d, k || 'op'));
  PERFORM pg_temp.eqt('settle_sale deleted client', v, 'ok');
  PERFORM pg_temp.eqt('settle_sale row', (SELECT format('%s by %s', amount, u.name) FROM public.client_payments cp JOIN public.users u ON u.id = cp.recorded_by WHERE cp.id LIKE 'CP-' || k || 'B4-%'), '20.00 by nothing');
  -- dressed as a server row, in the bill's own transaction (created_at = now())
  FOR q IN SELECT * FROM (VALUES ('F1', k || 'C', '2030-01-01', 'PAYMENT_DATE_FUTURE'), ('F2', k || 'F', d::text, 'PAYMENT_CLIENT_DELETED'), ('F3', k || 'C', d::text, 'ok')) x(id, client, dt, want) LOOP
    IF q.id = 'F2' THEN INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'F', t, 'forged'); END IF;
    PERFORM pg_temp.eqt('forge bill ' || q.id, pg_temp.go(un, format('SELECT public.process_sale(p_id => %L, p_shop_id => %L, p_items => ''[]''::jsonb, p_total_amount => 100, p_payment_method => ''CREDIT'', p_payment_status => ''UNPAID'', p_date => %L, p_user_id => %L, p_tenant_id => %L, p_paid_amount => 0)', k || q.id, q.client, d, uo, t)), 'ok');
    PERFORM pg_temp.eqt('forge same transaction', (SELECT (created_at = now())::text FROM public.sales WHERE id = k || q.id), 'true');
    IF q.id = 'F2' THEN   -- it owes 100: only a restore could leave it deleted
      PERFORM set_config('app.restoring', 'on', true);
      UPDATE public.clients SET deleted_at = now() WHERE id = k || 'F';
      PERFORM set_config('app.restoring', '', true);
    END IF;
    FOREACH b IN ARRAY ARRAY['', '-0123456789'] LOOP
      pid := 'CP-' || k || q.id || b;
      PERFORM pg_temp.eqt('forged settle ' || pid, split_part(pg_temp.go(un, format('SELECT public.settle_client_payment(p_id => %L, p_tenant_id => %L, p_client_id => %L, p_amount => 5, p_date => %L, p_method => ''CASH'', p_notes => NULL, p_recorded_by => %L)', pid, t, q.client, q.dt, uo)), '|', 1), q.want);
      IF q.want = 'ok' THEN
        PERFORM pg_temp.eqt('forged recorder, settle', split_part(pg_temp.st(pid, t), ' | ', 1), format('5 %s by nothing', q.dt));
        pid := 'CP-' || k || q.id || '-9' || substr(b, 3);
        CONTINUE WHEN b = '';
      END IF;
      PERFORM pg_temp.eqt('forged direct ' || pid, split_part(pg_temp.go(un, format('INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date, recorded_by) VALUES (%L, %L, %L, 5, %L, %L)', pid, t, q.client, q.dt, uo)), '|', 1), q.want);
      IF q.want = 'ok' THEN PERFORM pg_temp.eqt('forged recorder, direct', split_part(pg_temp.st(pid, t), ' | ', 1), format('5 %s by nothing', q.dt)); END IF;
    END LOOP;
  END LOOP;
  -- and dressed on a bill saved earlier
  v := pg_temp.go(un, format('SELECT public.process_sale(p_id => %L, p_shop_id => %L, p_items => ''[]''::jsonb, p_total_amount => 100, p_payment_method => ''CREDIT'', p_payment_status => ''UNPAID'', p_date => %L, p_user_id => %L, p_tenant_id => %L, p_paid_amount => 0)', k || 'B5', k || 'C', d, uo, t));
  UPDATE public.sales SET created_at = now() - interval '1 second' WHERE id = k || 'B5';
  sq := 'INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date, recorded_by) VALUES (%L, %L, %L, 5, %L, %L)';
  PERFORM pg_temp.eqt('dressed date', split_part(pg_temp.go(un, format(sq, 'CP-' || k || 'B5', t, k || 'C', '2030-01-01', uo)), '|', 1), 'PAYMENT_DATE_FUTURE');
  PERFORM pg_temp.eqt('dressed', pg_temp.go(un, format(sq, 'CP-' || k || 'B5', t, k || 'C', d, uo)), 'ok');
  PERFORM pg_temp.eqt('dressed row', split_part(pg_temp.st('CP-' || k || 'B5', t), ' | ', 1), format('5 %s by nothing', d));
  ok := ok || 'counter payment of a bill: 2031, 2001 and a deleted client still save, booked by the bill''s login; a direct INSERT cannot pass as one'::text;

  -- a server job: no login
  PERFORM pg_temp.as_user(NULL);
  INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date, recorded_by) VALUES (k || 'JOB', t, k || 'C', 9, d::text, uo::text);
  PERFORM pg_temp.eqt('job row', split_part(pg_temp.st(k || 'JOB', t), ' | ', 1), format('9 %s by owner', d));
  -- nothing reached the other shop; the function is not callable
  PERFORM pg_temp.eqt('other shop', (SELECT count(*)::text FROM public.client_payments WHERE client_id = k || 'X' OR tenant_id = t2), '0');
  PERFORM pg_temp.eqt('execute', concat(has_function_privilege('anon', 'public.tg_client_payment_row_rules()', 'EXECUTE'), has_function_privilege('authenticated', 'public.tg_client_payment_row_rules()', 'EXECUTE')), 'ff');

  RAISE EXCEPTION 'ALL OK (rolled back):%', E'\n  ' || array_to_string(ok, E'\n  ');
END
$t$;
