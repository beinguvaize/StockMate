-- ==============================================================
-- Day Book writes need the Day Book edit permission
-- (migration 20261128_daybook_writes_need_edit)
-- ==============================================================
-- As the `authenticated` role with real JWT claims, for one tenant's user
-- whose roles are rewritten inside this transaction:
--   · OWNER                         may write day_book, bank_transactions
--                                   and a DAY_CLOSE_VARIANCE ledger row
--   · CUSTOM, daybook.edit = false  may do none of those (insert refused,
--                                   update / delete touch 0 rows), and may
--                                   still post any OTHER ledger row
--   · INVENTORY                     refused like the view-only login
--   · CUSTOM, daybook.edit = true   allowed again
--   · can_write_daybook() is STABLE
-- Fixture rows only; triggers and FKs are off (session_replication_role =
-- replica) so no real ids are needed. Ends in ROLLBACK. Over the MCP, swap
-- the closing ROLLBACK for a RAISE so nothing can commit.

BEGIN;
SET LOCAL session_replication_role = replica;

-- Run `sql` as `p_user`; returns rows touched, or -1 when RLS refused it.
CREATE FUNCTION pg_temp.as_user(p_user text, sql text) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
  PERFORM set_config('request.jwt.claims', format('{"sub":"%s","role":"authenticated"}', p_user), true);
  PERFORM set_config('role', 'authenticated', true);
  BEGIN
    EXECUTE sql;
    GET DIAGNOSTICS n = ROW_COUNT;
  EXCEPTION WHEN insufficient_privilege THEN
    n := -1;
  END;
  PERFORM set_config('role', 'postgres', true);
  PERFORM set_config('request.jwt.claims', '', true);
  RETURN n;
END $$;

DO $test$
DECLARE
  u   text;
  t   uuid;
  ok  int := 0;
  got int;
  k   text := 'DBTEST-' || substr(md5(random()::text), 1, 8);

BEGIN
  SELECT id, tenant_id INTO u, t FROM public.users
   WHERE tenant_id IS NOT NULL AND roles @> ARRAY['OWNER']::text[]
     AND NOT roles @> ARRAY['GLOBAL_ADMIN']::text[] LIMIT 1;
  IF u IS NULL THEN RAISE EXCEPTION 'FAIL: no OWNER user to test with'; END IF;

  IF (SELECT provolatile FROM pg_proc WHERE oid = 'public.can_write_daybook()'::regprocedure) <> 's' THEN
    RAISE EXCEPTION 'FAIL: can_write_daybook() is not STABLE';
  END IF;

  -- Fixture rows, written as postgres.
  INSERT INTO public.day_book (id, tenant_id, date, location_id, opening_balance)
       VALUES (k || '-db', t, '1999-01-02', '00000000-0000-0000-0000-000000000000', 10);
  INSERT INTO public.bank_transactions (id, tenant_id, bank_account_id, type, amount, date)
       VALUES (k || '-bt', t, k || '-ba', 'credit', 10, '1999-01-02');
  INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, mode, ref_type)
       VALUES (k || '-at', t, k || '-acc', '1999-01-02', 'IN', 1, 'CASH', 'DAY_CLOSE_VARIANCE');

  -- ── View-only CUSTOM login ────────────────────────────────────────────────
  UPDATE public.users SET roles = ARRAY['CUSTOM'], permissions = '{"daybook":{"view":true,"edit":false}}' WHERE id = u;

  got := pg_temp.as_user(u, format($q$INSERT INTO public.day_book (id, tenant_id, date, location_id, physical_cash)
    VALUES (%L, %L, '1999-01-03', '00000000-0000-0000-0000-000000000000', 5)$q$, k || '-db2', t));
  IF got <> -1 THEN RAISE EXCEPTION 'FAIL: view-only inserted a day_book row (%)', got; END IF; ok := ok + 1;

  got := pg_temp.as_user(u, format($q$UPDATE public.day_book SET physical_cash = 1, is_closed = true WHERE id = %L$q$, k || '-db'));
  IF got <> 0 THEN RAISE EXCEPTION 'FAIL: view-only updated day_book (%)', got; END IF; ok := ok + 1;

  got := pg_temp.as_user(u, format($q$INSERT INTO public.bank_transactions (id, tenant_id, bank_account_id, type, amount, date)
    VALUES (%L, %L, 'x', 'credit', 1, '1999-01-03')$q$, k || '-bt2', t));
  IF got <> -1 THEN RAISE EXCEPTION 'FAIL: view-only inserted bank_transactions (%)', got; END IF; ok := ok + 1;

  got := pg_temp.as_user(u, format($q$UPDATE public.bank_transactions SET amount = 11 WHERE id = %L$q$, k || '-bt'));
  IF got <> 0 THEN RAISE EXCEPTION 'FAIL: view-only changed a bank match (%)', got; END IF; ok := ok + 1;

  got := pg_temp.as_user(u, format($q$DELETE FROM public.bank_transactions WHERE id = %L$q$, k || '-bt'));
  IF got <> 0 THEN RAISE EXCEPTION 'FAIL: view-only deleted bank_transactions (%)', got; END IF; ok := ok + 1;

  got := pg_temp.as_user(u, format($q$INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, mode, ref_type)
    VALUES (%L, %L, 'x', '1999-01-03', 'OUT', 5, 'CASH', 'DAY_CLOSE_VARIANCE')$q$, k || '-at2', t));
  IF got <> -1 THEN RAISE EXCEPTION 'FAIL: view-only posted a DAY_CLOSE_VARIANCE row (%)', got; END IF; ok := ok + 1;

  got := pg_temp.as_user(u, format($q$UPDATE public.account_transactions SET amount = 999 WHERE id = %L$q$, k || '-at'));
  IF got <> 0 THEN RAISE EXCEPTION 'FAIL: view-only changed a DAY_CLOSE_VARIANCE row (%)', got; END IF; ok := ok + 1;

  got := pg_temp.as_user(u, format($q$INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, mode, ref_type)
    VALUES (%L, %L, 'x', '1999-01-03', 'IN', 5, 'CASH', 'MANUAL')$q$, k || '-at3', t));
  IF got <> 1 THEN RAISE EXCEPTION 'FAIL: other ledger rows must stay writable (%)', got; END IF; ok := ok + 1;

  -- ── INVENTORY login ───────────────────────────────────────────────────────
  UPDATE public.users SET roles = ARRAY['INVENTORY'], permissions = NULL WHERE id = u;
  got := pg_temp.as_user(u, format($q$UPDATE public.day_book SET physical_cash = 1 WHERE id = %L$q$, k || '-db'));
  IF got <> 0 THEN RAISE EXCEPTION 'FAIL: INVENTORY updated day_book (%)', got; END IF; ok := ok + 1;

  -- ── CUSTOM with daybook.edit ──────────────────────────────────────────────
  UPDATE public.users SET roles = ARRAY['CUSTOM'], permissions = '{"daybook":{"view":true,"edit":true}}' WHERE id = u;
  got := pg_temp.as_user(u, format($q$UPDATE public.day_book SET physical_cash = 2 WHERE id = %L$q$, k || '-db'));
  IF got <> 1 THEN RAISE EXCEPTION 'FAIL: CUSTOM with daybook.edit refused (%)', got; END IF; ok := ok + 1;

  -- ── OWNER ─────────────────────────────────────────────────────────────────
  UPDATE public.users SET roles = ARRAY['OWNER'], permissions = NULL WHERE id = u;
  got := pg_temp.as_user(u, format($q$INSERT INTO public.day_book (id, tenant_id, date, location_id, physical_cash)
    VALUES (%L, %L, '1999-01-03', '00000000-0000-0000-0000-000000000000', 5)$q$, k || '-db3', t));
  IF got <> 1 THEN RAISE EXCEPTION 'FAIL: OWNER day_book insert (%)', got; END IF; ok := ok + 1;
  got := pg_temp.as_user(u, format($q$UPDATE public.bank_transactions SET amount = 11 WHERE id = %L$q$, k || '-bt'));
  IF got <> 1 THEN RAISE EXCEPTION 'FAIL: OWNER bank match (%)', got; END IF; ok := ok + 1;
  got := pg_temp.as_user(u, format($q$INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, mode, ref_type)
    VALUES (%L, %L, 'x', '1999-01-03', 'OUT', 5, 'CASH', 'DAY_CLOSE_VARIANCE')$q$, k || '-at4', t));
  IF got <> 1 THEN RAISE EXCEPTION 'FAIL: OWNER variance row (%)', got; END IF; ok := ok + 1;

  RAISE NOTICE 'OK: day book write permission — %/13 assertions pass', ok;
END $test$;

ROLLBACK;
