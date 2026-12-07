-- ==============================================================
-- Purchases are deleted only through delete_purchase (20270152)
-- ==============================================================
-- As the signed-in API role (authenticated):
--   * the old desktop's bare PATCH deleted_at       -> refused, SRV-03 message
--   * a bare DELETE (soft-delete trigger behind it) -> refused, row untouched
--   * delete_purchase (whole bill and one line)     -> goes through
--   * edit_purchase_bill removing a line            -> goes through
--   * status changes, edits, un-delete              -> go through
-- Service role, postgres (cron / migrations) and a restore -> go through.
-- anon is refused the same way.
--
-- Self-contained: one DO block that ends in RAISE EXCEPTION (ALL OK or the
-- first failure), so nothing it writes can persist.

DO $test$
DECLARE
  t uuid := gen_random_uuid();
  n int;
  pass int := 0;
  v text;
BEGIN
  INSERT INTO public.purchases (id, tenant_id, bill_id, status, total_amount) VALUES
    ('P1', t, 'B1', 'RECEIVED', 100), ('P2', t, 'B1', 'RECEIVED', 50), ('P3', t, 'B2', 'RECEIVED', 70),
    ('P4', t, 'B3', 'RECEIVED', 10), ('P5', t, 'B3', 'RECEIVED', 10), ('P6', t, 'B4', 'RECEIVED', 10),
    ('P7', t, 'B5', 'RECEIVED', 10), ('P8', t, 'B6', 'RECEIVED', 10);

  -- run q as role r; '' when it went through, else 'hint|message'
  CREATE OR REPLACE FUNCTION pg_temp.as_role(r text, q text) RETURNS text LANGUAGE plpgsql AS $f$
  DECLARE m text; h text;
  BEGIN
    EXECUTE format('SET LOCAL ROLE %I', r);
    EXECUTE q;
    RESET ROLE;
    RETURN '';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS m = MESSAGE_TEXT, h = PG_EXCEPTION_HINT;
    RETURN COALESCE(h, '') || '|' || m;
  END $f$;
  CREATE OR REPLACE FUNCTION pg_temp.refused(label text, got text) RETURNS void LANGUAGE plpgsql AS $f$
  BEGIN
    IF got <> 'APP_UPDATE_REQUIRED|Update the app to delete a purchase. (Support code SRV-03)' THEN
      RAISE EXCEPTION 'FAIL %: want the update-the-app refusal, got "%"', label, got;
    END IF;
  END $f$;
  CREATE OR REPLACE FUNCTION pg_temp.ok(label text, got text) RETURNS void LANGUAGE plpgsql AS $f$
  BEGIN
    IF got <> '' THEN RAISE EXCEPTION 'FAIL %: want it to go through, got "%"', label, got; END IF;
  END $f$;
  CREATE OR REPLACE FUNCTION pg_temp.live(p text) RETURNS boolean LANGUAGE sql AS $f$
    SELECT deleted_at IS NULL FROM public.purchases WHERE id = p;
  $f$;

  -- ── the old way: refused ────────────────────────────────────────────────
  PERFORM pg_temp.refused('desktop 1.6.30 PATCH deleted_at',
    pg_temp.as_role('authenticated', format('UPDATE public.purchases SET deleted_at = now() WHERE id = ''P1'' AND tenant_id = %L', t)));
  PERFORM pg_temp.refused('bare DELETE',
    pg_temp.as_role('authenticated', 'DELETE FROM public.purchases WHERE id = ''P1'''));
  PERFORM pg_temp.refused('anon PATCH deleted_at',
    pg_temp.as_role('anon', 'UPDATE public.purchases SET deleted_at = now() WHERE id = ''P1'''));
  IF NOT pg_temp.live('P1') THEN RAISE EXCEPTION 'FAIL P1 should still be live'; END IF;
  SELECT count(*) INTO n FROM public.purchases WHERE id = 'P1';
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL P1 row should still exist'; END IF;
  pass := pass + 5;

  -- ── the server way: goes through ────────────────────────────────────────
  PERFORM pg_temp.ok('delete_purchase whole bill (web, desktop 1.6.31, phone 1.7.44+)',
    pg_temp.as_role('authenticated', format('SELECT public.delete_purchase(%L, ''P1'', true)', t)));
  PERFORM pg_temp.ok('delete_purchase one line',
    pg_temp.as_role('authenticated', format('SELECT public.delete_purchase(%L, ''P3'', false)', t)));
  PERFORM pg_temp.ok('delete_purchase, p_whole_bill left out (1.7.43+161 test APK sends it; default true)',
    pg_temp.as_role('authenticated', format('SELECT public.delete_purchase(%L, ''P6'')', t)));
  PERFORM pg_temp.ok('edit_purchase_bill removes a line',
    pg_temp.as_role('authenticated', format('SELECT public.edit_purchase_bill(%L, ''B3'', ''P4'', null, null, null, ''[]''::jsonb, null, null)', t)));
  IF pg_temp.live('P1') OR pg_temp.live('P3') OR pg_temp.live('P4') OR pg_temp.live('P6') THEN
    RAISE EXCEPTION 'FAIL server-side deletes should have soft-deleted P1, P3, P4, P6';
  END IF;
  pass := pass + 5;

  -- ── everything else a signed-in app does: untouched ─────────────────────
  PERFORM pg_temp.ok('status to CANCELLED', pg_temp.as_role('authenticated', 'UPDATE public.purchases SET status = ''CANCELLED'' WHERE id = ''P2'''));
  PERFORM pg_temp.ok('edit a field', pg_temp.as_role('authenticated', 'UPDATE public.purchases SET total_amount = 55 WHERE id = ''P2'''));
  PERFORM pg_temp.ok('un-delete', pg_temp.as_role('authenticated', 'UPDATE public.purchases SET deleted_at = NULL WHERE id = ''P1'''));
  PERFORM pg_temp.ok('insert', pg_temp.as_role('authenticated', format('INSERT INTO public.purchases (id, tenant_id) VALUES (''P9'', %L)', t)));
  pass := pass + 4;

  -- ── service role, postgres, restore ─────────────────────────────────────
  PERFORM pg_temp.ok('service role', pg_temp.as_role('service_role', 'UPDATE public.purchases SET deleted_at = now() WHERE id = ''P5'''));
  PERFORM pg_temp.ok('postgres (cron, migrations)', pg_temp.as_role('postgres', 'DELETE FROM public.purchases WHERE id = ''P7'''));
  IF pg_temp.live('P5') OR pg_temp.live('P7') THEN RAISE EXCEPTION 'FAIL service role / postgres deletes should land'; END IF;
  PERFORM set_config('app.restoring', 'on', true);
  PERFORM pg_temp.ok('restore', pg_temp.as_role('authenticated', 'DELETE FROM public.purchases WHERE id = ''P8'''));
  SELECT count(*) INTO n FROM public.purchases WHERE id = 'P8';
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL a restore deletes the row outright'; END IF;
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.refused('rule back after restore',
    pg_temp.as_role('authenticated', 'UPDATE public.purchases SET deleted_at = now() WHERE id = ''P2'''));
  pass := pass + 6;

  RAISE EXCEPTION 'ALL OK (% checks)', pass;
END
$test$;
