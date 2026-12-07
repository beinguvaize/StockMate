-- ==============================================================
-- Marking a purchase Cancelled is refused (20270156)
-- ==============================================================
-- As the signed-in API role: status -> CANCELLED (any case, spaces) refused
-- with the plain message; Pending / Ordered / Received and Restore order go
-- through; anon refused too. A SECURITY DEFINER function, the service role,
-- postgres and a restore pass. One DO block ending in RAISE EXCEPTION, so
-- nothing persists.

DO $test$
DECLARE
  t uuid := gen_random_uuid();
  pass int := 0;
BEGIN
  INSERT INTO public.purchases (id, tenant_id, status, total_amount) VALUES
    ('P1', t, 'RECEIVED', 100), ('P2', t, 'ORDERED', 10), ('P3', t, NULL, 10), ('P4', t, 'CANCELLED', 10),
    ('P5', t, 'RECEIVED', 10), ('P6', t, 'RECEIVED', 10), ('P7', t, 'RECEIVED', 10), ('P8', t, 'RECEIVED', 10);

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
    IF got <> 'PURCHASE_CANCEL_IS_DELETE|To cancel a purchase, delete it. Deleting takes its stock back out and what it added to the supplier. (Support code DB-06)' THEN
      RAISE EXCEPTION 'FAIL %: want the cancel refusal, got "%"', label, got;
    END IF;
  END $f$;
  CREATE OR REPLACE FUNCTION pg_temp.ok(label text, got text) RETURNS void LANGUAGE plpgsql AS $f$
  BEGIN
    IF got <> '' THEN RAISE EXCEPTION 'FAIL %: want it to go through, got "%"', label, got; END IF;
  END $f$;
  CREATE OR REPLACE FUNCTION pg_temp.st(p text) RETURNS text LANGUAGE sql AS $f$
    SELECT status FROM public.purchases WHERE id = p;
  $f$;

  -- refused: phone 1.7.43 "Cancel", web/desktop "Mark as > Cancelled"
  PERFORM pg_temp.refused('received -> CANCELLED', pg_temp.as_role('authenticated', 'UPDATE public.purchases SET status = ''CANCELLED'' WHERE id = ''P1'''));
  PERFORM pg_temp.refused('ordered -> cancelled (lower case)', pg_temp.as_role('authenticated', 'UPDATE public.purchases SET status = ''cancelled'' WHERE id = ''P2'''));
  PERFORM pg_temp.refused('no status -> " Cancelled "', pg_temp.as_role('authenticated', 'UPDATE public.purchases SET status = '' Cancelled '' WHERE id = ''P3'''));
  PERFORM pg_temp.refused('anon', pg_temp.as_role('anon', 'UPDATE public.purchases SET status = ''CANCELLED'' WHERE id = ''P1'''));
  IF pg_temp.st('P1') <> 'RECEIVED' OR pg_temp.st('P2') <> 'ORDERED' OR pg_temp.st('P3') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL refused rows changed';
  END IF;
  pass := pass + 5;

  -- untouched
  PERFORM pg_temp.ok('received -> PENDING', pg_temp.as_role('authenticated', 'UPDATE public.purchases SET status = ''PENDING'' WHERE id = ''P5'''));
  PERFORM pg_temp.ok('pending -> ORDERED', pg_temp.as_role('authenticated', 'UPDATE public.purchases SET status = ''ORDERED'' WHERE id = ''P5'''));
  PERFORM pg_temp.ok('ordered -> RECEIVED', pg_temp.as_role('authenticated', 'UPDATE public.purchases SET status = ''RECEIVED'' WHERE id = ''P5'''));
  PERFORM pg_temp.ok('Restore order: CANCELLED -> ORDERED', pg_temp.as_role('authenticated', 'UPDATE public.purchases SET status = ''ORDERED'' WHERE id = ''P4'''));
  PERFORM pg_temp.ok('other column edit', pg_temp.as_role('authenticated', 'UPDATE public.purchases SET total_amount = 11 WHERE id = ''P6'''));
  pass := pass + 5;

  -- servers, service role, postgres, restore
  PERFORM pg_temp.ok('SECURITY DEFINER function', pg_temp.as_role('authenticated', 'SELECT public.__server_cancels(''P6'')'));
  PERFORM pg_temp.ok('service role', pg_temp.as_role('service_role', 'UPDATE public.purchases SET status = ''CANCELLED'' WHERE id = ''P7'''));
  PERFORM pg_temp.ok('postgres', pg_temp.as_role('postgres', 'UPDATE public.purchases SET status = ''CANCELLED'' WHERE id = ''P8'''));
  IF pg_temp.st('P6') <> 'CANCELLED' OR pg_temp.st('P7') <> 'CANCELLED' OR pg_temp.st('P8') <> 'CANCELLED' THEN
    RAISE EXCEPTION 'FAIL server-side writes should land';
  END IF;
  PERFORM set_config('app.restoring', 'on', true);
  PERFORM pg_temp.ok('restore', pg_temp.as_role('authenticated', 'UPDATE public.purchases SET status = ''CANCELLED'' WHERE id = ''P1'''));
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.refused('rule back after restore', pg_temp.as_role('authenticated', 'UPDATE public.purchases SET status = ''CANCELLED'' WHERE id = ''P5'''));
  pass := pass + 6;

  RAISE EXCEPTION 'ALL OK (% checks)', pass;
END
$test$;
