-- Undo the plan-ended lock (20270210) down to "nothing enforced".
--
-- Fastest stop, no DDL: the switch (off is the default; nothing is locked
-- while it is off):
--   UPDATE public._platform_switches SET enabled = false, updated_at = now() WHERE key = 'plan_ended_lock';
--
-- This script goes further: it removes every trg_zy_plan_lock and
-- "0_plan_lock_delete" trigger, the after-renewal catch-up rule, the
-- one-line open marker from each open RPC, and the locked-shop skip from
-- generate_due_recurring_invoices, each by exact text, leaving the rest of
-- every body as it is. The lock's own functions and tables stay (unused).
-- To also restore get_plan_usage / plan_seat_status / effective_plan_of as
-- 20270207 had them, re-run 20270207_plan_limits_server.sql afterwards.
BEGIN;
SET LOCAL lock_timeout = '10s';

DO $u$
DECLARE
  r     record;
  v_def text;
  v_new text;
  v_cron_start text := E'    -- plan lock (20270210): no new invoices for a shop whose plan has ended\n';
  v_cron_end   text := E'      continue;\n    end if;\n';
  v_cu_start text := E'          next_run = case\n            -- plan lock catch-up (20270210)';
  v_cu_end   text := E'            when frequency = ''WEEKLY''\n';
  a int; b int;
BEGIN
  FOR r IN SELECT c.relname FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
            WHERE t.tgname = 'trg_zy_plan_lock' AND c.relnamespace = 'public'::regnamespace LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS trg_zy_plan_lock ON public.%I', r.relname);
  END LOOP;
  FOR r IN SELECT c.relname FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
            WHERE t.tgname = '0_plan_lock_delete' AND c.relnamespace = 'public'::regnamespace LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS "0_plan_lock_delete" ON public.%I', r.relname);
  END LOOP;

  FOR r IN SELECT p.oid, p.proname, p.prosrc FROM pg_proc p
            WHERE p.pronamespace = 'public'::regnamespace
              AND position('-- plan lock: open RPC (20270210)' in p.prosrc) > 0 LOOP
    -- both forms: the first (always set) and the current (set when empty)
    v_new := replace(replace(r.prosrc,
      format(E'\n  PERFORM set_config(''app.plan_lock_open'', %L, true);  -- plan lock: open RPC (20270210)', r.proname), ''),
      format(E'\n  IF COALESCE(current_setting(''app.plan_lock_open'', true), '''') = '''' THEN PERFORM set_config(''app.plan_lock_open'', %L, true); END IF;  -- plan lock: open RPC (20270210)', r.proname), '');
    IF v_new = r.prosrc THEN RAISE EXCEPTION 'undo: marker of % not found exactly', r.proname; END IF;
    v_def := pg_get_functiondef(r.oid);
    EXECUTE replace(v_def, r.prosrc, v_new);
  END LOOP;

  SELECT p.oid, p.prosrc INTO r FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'generate_due_recurring_invoices';
  IF r.oid IS NOT NULL AND position(v_cron_start in r.prosrc) > 0 THEN
    a := position(v_cron_start in r.prosrc);
    b := a + position(v_cron_end in substr(r.prosrc, a)) - 1 + length(v_cron_end);
    v_new := left(r.prosrc, a - 1) || substr(r.prosrc, b);
    EXECUTE replace(pg_get_functiondef(r.oid), r.prosrc, v_new);
  END IF;
  -- the after-renewal catch-up rule: back to "next_run = case when frequency ..."
  SELECT p.oid, p.prosrc INTO r FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'generate_due_recurring_invoices';
  IF r.oid IS NOT NULL AND position(v_cu_start in r.prosrc) > 0 THEN
    a := position(v_cu_start in r.prosrc);
    b := a + position(v_cu_end in substr(r.prosrc, a)) - 1;
    v_new := left(r.prosrc, a - 1) || E'          next_run = case when frequency = ''WEEKLY''\n'
             || substr(r.prosrc, b + length(v_cu_end));
    EXECUTE replace(pg_get_functiondef(r.oid), r.prosrc, v_new);
  END IF;
END
$u$;

UPDATE public._platform_switches SET enabled = false, updated_at = now() WHERE key = 'plan_ended_lock';
COMMIT;
