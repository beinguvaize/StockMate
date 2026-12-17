-- ==============================================================
-- 20270223  A bill's date must be a real date
-- ==============================================================
-- Before: sales.date is text and nothing checked it. process_sale and
-- edit_sale stored whatever p_date they were sent; post_sale_to_ledger then
-- cast it (NEW.date::date). A date like '0000-06-15' (Postgres has no year 0)
-- or '' failed there with "date/time field value out of range", a raw
-- message; a bill queued offline with such a date was refused on every sync
-- and stayed "not sent". Prod had no such row on 17 Dec 2026 (3,714 sales).
--
-- After:
--   * _bill_date_checked(p_date text, p_in_range boolean) returns the date,
--     NULL for NULL, and refuses anything else that is not a real date:
--       "The bill date is not a real date. Pick the date again."
--       HINT SALE_DATE_BAD (22007).
--     Accepted: YYYY-MM-DD, optionally followed by a time (older clients sent
--     full ISO timestamps, e.g. 2026-05-05T01:41:45.850Z). With p_in_range,
--     also between 2000-01-01 and today + 1 year (India time).
--   * process_sale: p_date checked after the replay guards, before anything
--     is written: a REAL date only, no range. A bill comes from a till whose
--     clock may be wrong (1970, a year ahead); refusing it here would turn a
--     paid bill queued offline into "not sent" for good. The forms keep their
--     own bounds. NULL still means "today", as before.
--   * edit_sale: p_date checked when given, before anything is written: a
--     real date always; the range only when the date actually CHANGES (its
--     first 10 characters differ from the stored date), so a bill already
--     dated 1970 can still be edited as long as its date is left alone.
--     NULL still keeps the bill's date, as before.
--   * post_sale_to_ledger: its three casts go through the helper (no range,
--     so an old bill is never refused for its age). A bad value is refused
--     with the same sentence; it is never replaced with today. NULL keeps the
--     old fallbacks exactly.
--
-- Restore: post_sale_to_ledger stands aside while a restore runs (its first
-- line, unchanged), so a restore never reaches the parse: a file with a bad
-- date restored before this migration and restores the same after it.
--
-- Not touched: profit / COGS lines, the dispatch copy of the cost loop, the
-- offline-sales code. Signatures unchanged (no new overload). Each body change
-- is one anchored swap that only ADDS the check (process_sale, edit_sale) or
-- swaps a cast for the helper (post_sale_to_ledger).
-- No CHECK constraint yet.
--
-- Atomic: one DO statement. Undo: supabase/tests/bill_date_check_undo.sql

DO $mig$
DECLARE
  v_def text;
  v_src text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);

  IF to_regprocedure('public._bill_date_checked(text,boolean)') IS NOT NULL THEN
    RAISE EXCEPTION '20270223: already applied (_bill_date_checked exists)';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname IN ('process_sale', 'edit_sale', 'post_sale_to_ledger')) <> 3 THEN
    RAISE EXCEPTION '20270223: expected exactly one process_sale, edit_sale and post_sale_to_ledger';
  END IF;

  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.bd_swap(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION '20270223: anchor "%" found % times', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  -- ── The helper ────────────────────────────────────────────────────────────
  EXECUTE $ddl$
    CREATE FUNCTION public._bill_date_checked(p_date text, p_in_range boolean)
    RETURNS date
    LANGUAGE plpgsql
    STABLE
    SET search_path TO 'public'
    AS $function$
    -- bill_date_check (20270223): the date, NULL for NULL, else refused.
    DECLARE v_d date;
    BEGIN
      IF p_date IS NULL THEN RETURN NULL; END IF;
      IF p_date !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}($|[T ])' THEN
        RAISE EXCEPTION USING MESSAGE = 'The bill date is not a real date. Pick the date again.',
          HINT = 'SALE_DATE_BAD', ERRCODE = '22007';
      END IF;
      BEGIN
        v_d := p_date::date;
      EXCEPTION WHEN others THEN
        RAISE EXCEPTION USING MESSAGE = 'The bill date is not a real date. Pick the date again.',
          HINT = 'SALE_DATE_BAD', ERRCODE = '22007';
      END;
      IF p_in_range AND (v_d < DATE '2000-01-01'
          OR v_d > ((now() AT TIME ZONE 'Asia/Kolkata')::date + interval '1 year')::date) THEN
        RAISE EXCEPTION USING MESSAGE = 'The bill date is not a real date. Pick the date again.',
          HINT = 'SALE_DATE_BAD', ERRCODE = '22007';
      END IF;
      RETURN v_d;
    END
    $function$
  $ddl$;
  REVOKE ALL ON FUNCTION public._bill_date_checked(text, boolean) FROM PUBLIC, anon, authenticated;

  -- ── process_sale: check p_date before anything is written ────────────────
  v_def := pg_get_functiondef('public.process_sale'::regproc);
  v_def := pg_temp.bd_swap(v_def,
    E'  IF EXISTS (SELECT 1 FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id) THEN RETURN; END IF;\n',
    E'  IF EXISTS (SELECT 1 FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id) THEN RETURN; END IF;\n'
    '  -- bill_date_check (20270223): a real date (no range: a wrong till clock must not strand a paid bill); NULL = today.\n'
    '  PERFORM public._bill_date_checked(p_date, false);\n',
    'process_sale second replay guard');
  EXECUTE v_def;

  -- ── edit_sale: check p_date (when given) before anything is written ─────
  v_def := pg_get_functiondef('public.edit_sale'::regproc);
  v_def := pg_temp.bd_swap(v_def,
    E'  v_eff_date := COALESCE(p_date, v_sale.date);\n',
    E'  -- bill_date_check (20270223): a real date; 2000-01-01 .. today + 1 year only when the date changes; NULL = keep.\n'
    '  PERFORM public._bill_date_checked(p_date, left(p_date, 10) IS DISTINCT FROM left(v_sale.date, 10));\n'
    '  v_eff_date := COALESCE(p_date, v_sale.date);\n',
    'edit_sale v_eff_date');
  EXECUTE v_def;

  -- ── post_sale_to_ledger: safe parse, a bad value is refused ──────────────
  v_def := pg_get_functiondef('public.post_sale_to_ledger()'::regprocedure);
  v_def := pg_temp.bd_swap(v_def,
    E'      v_when    := COALESCE(NULLIF(NEW."lastPaymentDate",'''')::date, NEW.date::date, CURRENT_DATE);\n',
    E'      -- bill_date_check (20270223): a bad date is refused, never replaced with today.\n'
    '      v_when    := COALESCE(public._bill_date_checked(NULLIF(NEW."lastPaymentDate",''''), false),\n'
    '                            public._bill_date_checked(NEW.date, false), CURRENT_DATE);\n',
    'post_sale_to_ledger v_when');
  v_def := pg_temp.bd_swap(v_def,
    E'          COALESCE(NEW.date::date, CURRENT_DATE), ''IN'', v_amount,',
    E'          COALESCE(public._bill_date_checked(NEW.date, false), CURRENT_DATE), ''IN'', v_amount,',
    'post_sale_to_ledger insert date');
  EXECUTE v_def;

  -- ── Self-check ────────────────────────────────────────────────────────────
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.process_sale'::regproc;
  IF position('PERFORM public._bill_date_checked(p_date, false);' IN v_src) = 0 THEN
    RAISE EXCEPTION '20270223 self-check: process_sale has no date check';
  END IF;
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.edit_sale'::regproc;
  IF position('PERFORM public._bill_date_checked(p_date, left(p_date, 10) IS DISTINCT FROM left(v_sale.date, 10));' IN v_src) = 0 THEN
    RAISE EXCEPTION '20270223 self-check: edit_sale has no date check';
  END IF;
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.post_sale_to_ledger()'::regprocedure;
  IF position('::date' IN v_src) > 0 OR position('public.is_restoring()' IN v_src) = 0 THEN
    RAISE EXCEPTION '20270223 self-check: post_sale_to_ledger still casts, or lost its restore guard';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname IN ('process_sale', 'edit_sale', 'post_sale_to_ledger', '_bill_date_checked')) <> 4 THEN
    RAISE EXCEPTION '20270223 self-check: an overload appeared';
  END IF;

  DROP FUNCTION pg_temp.bd_swap(text, text, text, text);
END
$mig$;
