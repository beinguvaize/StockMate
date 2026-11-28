-- ==============================================================
-- Backup records and backup_status (20261203_shop_backup_records.sql)
-- ==============================================================
-- Everything runs in one DO block that ALWAYS ends in an exception, so nothing
-- it writes survives. A pass ends with
--   ERROR: backup_status_test PASSED: <n> checks: ...
-- and any failure with the name of the check that broke.
--
-- Subjects: two shops on the database, each with an owner. The test picks
-- them itself; it writes only shop_backup_records rows, and those roll back.

DO $test$
DECLARE
  v_a      uuid;  v_a_owner text;
  v_b      uuid;  v_b_owner text;
  v_need   text[];
  v_old    text[];
  v_s      jsonb;
  v_ok     text[] := ARRAY[]::text[];
  v_refused boolean;
BEGIN
  SELECT u.tenant_id, u.id INTO v_a, v_a_owner FROM public.users u
   WHERE u.roles @> ARRAY['OWNER']::text[] AND NOT u.roles @> ARRAY['GLOBAL_ADMIN']::text[]
     AND u.deleted_at IS NULL ORDER BY u.tenant_id LIMIT 1;
  SELECT u.tenant_id, u.id INTO v_b, v_b_owner FROM public.users u
   WHERE u.roles @> ARRAY['OWNER']::text[] AND NOT u.roles @> ARRAY['GLOBAL_ADMIN']::text[]
     AND u.deleted_at IS NULL AND u.tenant_id <> v_a ORDER BY u.tenant_id LIMIT 1;
  IF v_a IS NULL OR v_b IS NULL THEN
    RAISE EXCEPTION 'backup_status_test: needs two shops with an owner';
  END IF;

  -- ── shape ─────────────────────────────────────────────────────────────
  IF EXISTS (SELECT 1 FROM public.shop_backup_tables() WHERE table_name = 'shop_backup_records') THEN
    RAISE EXCEPTION 'FAIL excluded: shop_backup_records is part of a shop backup';
  END IF;
  IF NOT ('shop_backup_records' = ANY (public.shop_backup_excluded())) THEN
    RAISE EXCEPTION 'FAIL excluded: not in shop_backup_excluded()';
  END IF;
  v_ok := v_ok || 'not backed up, not restored'::text;

  IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.shop_backup_records'::regclass AND NOT tgisinternal) THEN
    RAISE EXCEPTION 'FAIL triggers: shop_backup_records has a trigger; it must check app.restoring';
  END IF;
  v_ok := v_ok || 'no triggers'::text;

  IF (SELECT provolatile FROM pg_proc WHERE proname = 'backup_status' AND pronamespace = 'public'::regnamespace) <> 's' THEN
    RAISE EXCEPTION 'FAIL stable: backup_status is not STABLE';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE proname IN ('backup_status', 'record_shop_backup') AND pronamespace = 'public'::regnamespace) <> 2 THEN
    RAISE EXCEPTION 'FAIL overloads: backup_status / record_shop_backup must have one signature each';
  END IF;
  IF has_function_privilege('anon', 'public.backup_status(uuid, text[], int)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.record_shop_backup(uuid, text, int, text[], text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL anon: anon may call the backup functions';
  END IF;
  IF has_table_privilege('authenticated', 'public.shop_backup_records', 'SELECT') THEN
    RAISE EXCEPTION 'FAIL table: authenticated can read shop_backup_records directly';
  END IF;
  v_ok := v_ok || 'STABLE, one signature, anon refused, table closed'::text;

  -- What restore needs today, and a file made before the newest tables.
  SELECT array_agg(table_name ORDER BY table_name) INTO v_need
    FROM public.shop_backup_tables() WHERE mode = 'RESTORE';
  v_old := array_remove(array_remove(v_need, 'staff_advance_entries'), 'staff_advances');
  IF v_old = v_need THEN
    -- No staff_advances here: drop any one table so "old" still means "lacks one".
    v_old := v_need[2:];
  END IF;

  -- ── as A's owner ──────────────────────────────────────────────────────
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_a_owner, 'role', 'authenticated')::text, true);
  DELETE FROM public.shop_backup_records WHERE tenant_id = v_a;

  v_s := public.backup_status(v_a);
  IF (v_s ->> 'needs_fresh_backup')::boolean IS NOT TRUE OR v_s -> 'last_backup_at' <> 'null'::jsonb THEN
    RAISE EXCEPTION 'FAIL none: no backup must need a fresh one: %', v_s;
  END IF;
  v_ok := v_ok || 'nothing recorded -> needs fresh'::text;

  PERFORM public.record_shop_backup(v_a, 'download', 2, v_old);
  v_s := public.backup_status(v_a);
  IF (v_s ->> 'needs_fresh_backup')::boolean IS NOT TRUE
     OR (v_s ->> 'last_backup_restorable')::boolean IS NOT FALSE
     OR (v_s ->> 'last_download_restorable')::boolean IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL old: an old-format backup only must still need a fresh one: %', v_s;
  END IF;
  v_ok := v_ok || 'old-format only -> needs fresh'::text;

  -- Format 1 is refused whatever it carries.
  PERFORM public.record_shop_backup(v_a, 'download', 1, v_need);
  v_s := public.backup_status(v_a);
  IF (v_s ->> 'needs_fresh_backup')::boolean IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL format1: a format-1 backup counted as restorable: %', v_s;
  END IF;
  v_ok := v_ok || 'format 1 -> needs fresh'::text;

  -- The same check for a chosen file, and it names what is missing.
  v_s := public.backup_status(v_a, v_old, 2);
  IF (v_s #>> '{file,restorable}')::boolean IS NOT FALSE OR jsonb_array_length(v_s #> '{file,missing}') = 0 THEN
    RAISE EXCEPTION 'FAIL file-old: an old file was not refused: %', v_s -> 'file';
  END IF;
  v_s := public.backup_status(v_a, v_need, 2);
  IF (v_s #>> '{file,restorable}')::boolean IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL file-new: a complete file was refused: %', v_s -> 'file';
  END IF;
  v_ok := v_ok || 'chosen file judged by the same rule'::text;

  -- An owner cannot claim a Drive upload.
  v_refused := false;
  BEGIN
    PERFORM public.record_shop_backup(v_a, 'drive', 2, v_need, 'x');
  EXCEPTION WHEN OTHERS THEN v_refused := SQLERRM LIKE 'BACKUP_INVALID%';
  END;
  IF NOT v_refused THEN RAISE EXCEPTION 'FAIL drive-owner: an owner recorded a Drive backup'; END IF;
  v_ok := v_ok || 'owner cannot record drive'::text;

  -- A fresh backup.
  PERFORM public.record_shop_backup(v_a, 'download', 2, v_need || ARRAY['some_future_table']);
  v_s := public.backup_status(v_a);
  IF (v_s ->> 'needs_fresh_backup')::boolean IS NOT FALSE
     OR v_s ->> 'last_restorable_kind' <> 'download'
     OR (v_s ->> 'last_backup_restorable')::boolean IS NOT TRUE
     OR jsonb_array_length(v_s -> 'backups') <> 3 THEN
    RAISE EXCEPTION 'FAIL fresh: a fresh backup must clear the notice: %', v_s;
  END IF;
  v_ok := v_ok || 'fresh backup recorded -> not needed'::text;

  -- ── another shop ──────────────────────────────────────────────────────
  v_refused := false;
  BEGIN
    PERFORM public.backup_status(v_b);
  EXCEPTION WHEN OTHERS THEN v_refused := SQLERRM LIKE 'RESTORE_FORBIDDEN%';
  END;
  IF NOT v_refused THEN RAISE EXCEPTION 'FAIL tenant-read: A''s owner read B''s backup status'; END IF;
  v_refused := false;
  BEGIN
    PERFORM public.record_shop_backup(v_b, 'download', 2, v_need);
  EXCEPTION WHEN OTHERS THEN v_refused := SQLERRM LIKE 'RESTORE_FORBIDDEN%';
  END;
  IF NOT v_refused THEN RAISE EXCEPTION 'FAIL tenant-write: A''s owner recorded a backup for B'; END IF;
  v_ok := v_ok || 'another shop''s id refused'::text;

  -- ── the Drive job (service role) ──────────────────────────────────────
  PERFORM set_config('request.jwt.claims', '{"role":"service_role"}', true);
  PERFORM public.record_shop_backup(v_b, 'drive', 2, v_need, 'drive-file-id');
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_b_owner, 'role', 'authenticated')::text, true);
  v_s := public.backup_status(v_b);
  IF (v_s ->> 'needs_fresh_backup')::boolean IS NOT FALSE OR v_s ->> 'last_drive_at' IS NULL
     OR v_s #>> '{backups,0,ref}' <> 'drive-file-id' THEN
    RAISE EXCEPTION 'FAIL drive: a Drive backup by the service role was not recorded: %', v_s;
  END IF;
  v_ok := v_ok || 'drive job records, owner sees it'::text;

  -- ── a stranger ────────────────────────────────────────────────────────
  PERFORM set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000dead","role":"authenticated"}', true);
  v_refused := false;
  BEGIN
    PERFORM public.backup_status(v_a);
  EXCEPTION WHEN OTHERS THEN v_refused := SQLERRM LIKE 'RESTORE_FORBIDDEN%';
  END;
  IF NOT v_refused THEN RAISE EXCEPTION 'FAIL stranger: a non-member read backup status'; END IF;
  v_ok := v_ok || 'stranger refused'::text;

  RAISE EXCEPTION 'backup_status_test PASSED: % checks: %', cardinality(v_ok), array_to_string(v_ok, '; ');
END $test$;
