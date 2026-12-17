-- DEV only. Proves the 20270210 marker patcher upgrades the old always-set marker
-- form to the set-only-when-empty form. Run: this file, then the DO $mk$ block of
-- 20270210_plan_ended_lock.sql, then the SELECT at the end of this file (new_form = true, mentions = 2).
SET lock_timeout = '10s';
-- DEV only: put the OLD always-set marker back on two open RPCs, to prove the patcher upgrades it.
DO $dn$
DECLARE r record; v_def text; v_new_line text; v_old_line text;
BEGIN
  FOR r IN SELECT p.oid, p.proname, p.prosrc FROM pg_proc p
            WHERE p.pronamespace='public'::regnamespace AND p.proname IN ('settle_client_payment','edit_supplier_payment') LOOP
    v_new_line := format(E'\n  IF COALESCE(current_setting(''app.plan_lock_open'', true), '''') = '''' THEN PERFORM set_config(''app.plan_lock_open'', %L, true); END IF;  -- plan lock: open RPC (20270210)', r.proname);
    v_old_line := format(E'\n  PERFORM set_config(''app.plan_lock_open'', %L, true);  -- plan lock: open RPC (20270210)', r.proname);
    IF position(v_new_line in r.prosrc) = 0 THEN RAISE EXCEPTION 'no new marker in %', r.proname; END IF;
    v_def := pg_get_functiondef(r.oid);
    EXECUTE replace(v_def, r.prosrc, replace(r.prosrc, v_new_line, v_old_line));
  END LOOP;
END $dn$;
SELECT proname, position('PERFORM set_config(''app.plan_lock_open''' in prosrc) > 0 AND position('IF COALESCE(current_setting(''app.plan_lock_open''' in prosrc) = 0 AS old_form
  FROM pg_proc WHERE pronamespace='public'::regnamespace AND proname IN ('settle_client_payment','edit_supplier_payment');
-- after the patcher:
SELECT proname,
  position('IF COALESCE(current_setting(''app.plan_lock_open''' in prosrc) > 0 AS new_form,
  (length(prosrc) - length(replace(prosrc, 'app.plan_lock_open', ''))) / length('app.plan_lock_open') AS mentions
  FROM pg_proc WHERE pronamespace='public'::regnamespace AND proname IN ('settle_client_payment','edit_supplier_payment','settle_sale_payment');
