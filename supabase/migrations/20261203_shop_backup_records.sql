-- Record when a shop last took a backup, and whether restore would take it
-- ============================================================================
--
-- CONTRACT (web and phone both read this; change it only with both)
--
--   public.backup_status(
--     p_tenant_id uuid,
--     p_tables    text[] DEFAULT NULL,   -- optional: a chosen file's table names
--     p_format    int    DEFAULT NULL    -- optional: that file's "format" field
--   ) RETURNS jsonb      STABLE, authenticated only, the shop's OWNER only
--                        (refused for anyone else: RESTORE_FORBIDDEN)
--
--   {
--     "tenant_id":                uuid,
--     "needs_fresh_backup":       bool,  true when no recorded backup is one the
--                                        current restore would accept
--     "last_backup_at":           timestamptz | null   newest backup, any kind
--     "last_backup_kind":         "download" | "drive" | null
--     "last_backup_format":       int | null
--     "last_backup_restorable":   bool | null          null = nothing recorded
--     "last_restorable_at":       timestamptz | null   newest backup restore accepts
--     "last_restorable_kind":     "download" | "drive" | null
--     "last_download_at":         timestamptz | null
--     "last_download_restorable": bool | null
--     "last_drive_at":            timestamptz | null
--     "last_drive_restorable":    bool | null
--     "backups": [                newest first, at most 40
--       { "taken_at", "kind", "format", "ref" (Drive file id or null), "restorable" }
--     ],
--     "file": null | { "restorable": bool, "missing": text[] }
--                                 only when p_tables is given: the same verdict
--                                 for a file the owner has chosen
--   }
--
--   public.record_shop_backup(p_tenant_id uuid, p_kind text, p_format int,
--                             p_tables text[], p_ref text DEFAULT NULL) RETURNS uuid
--     Called once a backup file exists: by the web after a download (kind
--     'download', the owner only) and by the drive-backup edge function after an
--     upload (kind 'drive', service role only). p_tables is the file's own table
--     names (the keys of its "tables"), p_format its "format" field.
--
-- THE RULE IS RESTORE'S OWN
--
-- A backup file states its format in "format" (2 today; lib/backupFile.js
-- refuses anything else) and its contents in "tables". _restore_from refuses a
-- file that lacks any table shop_backup_tables() lists with mode RESTORE
-- ("this backup does not contain ..."). _backup_missing_tables below is that
-- same comparison over the same list, so a recorded backup is "restorable"
-- exactly when today's restore would accept the file. It is evaluated when
-- READ, not when recorded: a migration that adds a shop table (staff_advances,
-- staff_advance_entries) turns every older record unrestorable at that moment,
-- which is what makes the notice appear.
--
-- THE RECORD TABLE IS NOT SHOP DATA
--
-- shop_backup_records has a tenant_id, so shop_backup_tables() would pick it up
-- on its own. It is added to shop_backup_excluded() instead, deliberately:
--   - if it were backed up, every backup taken before this migration would lack
--     it and the restore would refuse them all;
--   - if a restore replaced it, putting back an older file would also put back
--     that file's older record list and erase the record of the newer backup,
--     so the notice would ask for a backup the owner already has.
-- Excluded, a restore never touches it: the record of which files exist stays
-- true whatever the books are rolled back to. It has no triggers, so there is
-- nothing that needs app.restoring.

CREATE TABLE IF NOT EXISTS public.shop_backup_records (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id    uuid NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  taken_at     timestamptz NOT NULL DEFAULT now(),
  kind         text NOT NULL CHECK (kind IN ('download', 'drive')),
  format       int  NOT NULL,
  tables       text[] NOT NULL,
  ref          text,
  recorded_by  text
);

CREATE INDEX IF NOT EXISTS shop_backup_records_tenant_taken
  ON public.shop_backup_records (tenant_id, taken_at DESC);

-- Only the functions below read or write it.
ALTER TABLE public.shop_backup_records ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.shop_backup_records FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.shop_backup_records TO service_role;

-- ── keep it out of shop backups (see the header) ────────────────────────────
-- Anchored on the live body, so whatever the list holds today is kept.
DO $p$
DECLARE
  v_src text;
  v_old text := E'\n  ]::text[]';
  v_new text := E', ''shop_backup_records''\n  ]::text[]';
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc
   WHERE proname = 'shop_backup_excluded' AND pronamespace = 'public'::regnamespace;
  IF position('''shop_backup_records''' in v_src) > 0 THEN
    RETURN;  -- already excluded
  END IF;
  IF v_src IS NULL OR (length(v_src) - length(replace(v_src, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION 'anchor not found exactly once in shop_backup_excluded';
  END IF;
  EXECUTE format($f$CREATE OR REPLACE FUNCTION public.shop_backup_excluded()
RETURNS text[] LANGUAGE sql IMMUTABLE AS %L$f$, replace(v_src, v_old, v_new));
END $p$;

DO $chk$
BEGIN
  IF EXISTS (SELECT 1 FROM public.shop_backup_tables() WHERE table_name = 'shop_backup_records') THEN
    RAISE EXCEPTION 'shop_backup_records must not be part of a shop backup';
  END IF;
END $chk$;

-- ── the rule ────────────────────────────────────────────────────────────────

-- The tables today's restore needs and a file with these tables lacks; the
-- comparison _restore_from makes before it touches anything. A file in any
-- format but 2 is refused by the app before the upload (inspectBackup), so it
-- is reported as missing everything.
CREATE OR REPLACE FUNCTION public._backup_missing_tables(p_format int, p_tables text[], p_need text[])
RETURNS text[]
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE WHEN p_format IS DISTINCT FROM 2 THEN COALESCE(p_need, ARRAY[]::text[])
              ELSE COALESCE(ARRAY(SELECT t FROM unnest(p_need) t
                                   WHERE NOT (t = ANY (COALESCE(p_tables, ARRAY[]::text[])))
                                   ORDER BY t), ARRAY[]::text[])
         END
$$;

-- What the current restore needs: shop_backup_tables(), mode RESTORE.
CREATE OR REPLACE FUNCTION public._restore_needs_tables()
RETURNS text[]
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $$
  SELECT COALESCE(array_agg(table_name ORDER BY table_name), ARRAY[]::text[])
    FROM public.shop_backup_tables() WHERE mode = 'RESTORE'
$$;

REVOKE ALL ON FUNCTION public._backup_missing_tables(int, text[], text[]) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._restore_needs_tables() FROM PUBLIC, anon, authenticated;

-- ── recording ───────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.record_shop_backup(
  p_tenant_id uuid,
  p_kind      text,
  p_format    int,
  p_tables    text[],
  p_ref       text DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  v_service boolean := coalesce(auth.role(), current_setting('request.jwt.claim.role', true)) = 'service_role';
  v_id uuid;
BEGIN
  IF p_tenant_id IS NULL THEN
    RAISE EXCEPTION 'BACKUP_INVALID: no shop given';
  END IF;
  IF p_kind IS NULL OR p_kind NOT IN ('download', 'drive') THEN
    RAISE EXCEPTION 'BACKUP_INVALID: kind must be download or drive';
  END IF;
  IF v_service THEN
    NULL;  -- the nightly / manual Drive backup, run by drive-backup
  ELSE
    PERFORM public._assert_shop_owner(p_tenant_id);
    -- Only drive-backup knows a Drive upload happened.
    IF p_kind <> 'download' THEN
      RAISE EXCEPTION 'BACKUP_INVALID: only the Drive backup itself can record a Drive backup'
        USING ERRCODE = 'insufficient_privilege';
    END IF;
  END IF;
  IF p_format IS NULL THEN
    RAISE EXCEPTION 'BACKUP_INVALID: the file''s format is required';
  END IF;
  IF p_tables IS NULL OR cardinality(p_tables) = 0 OR cardinality(p_tables) > 1000 THEN
    RAISE EXCEPTION 'BACKUP_INVALID: the file''s table list is required';
  END IF;

  -- clock_timestamp, not now(): two backups in one transaction stay in order.
  INSERT INTO public.shop_backup_records (tenant_id, taken_at, kind, format, tables, ref, recorded_by)
  VALUES (p_tenant_id, clock_timestamp(), p_kind, p_format, p_tables, left(p_ref, 200), (auth.uid())::text)
  RETURNING id INTO v_id;

  -- Keep the newest 100 per shop; the status reads at most 40.
  DELETE FROM public.shop_backup_records
   WHERE tenant_id = p_tenant_id
     AND id NOT IN (SELECT id FROM public.shop_backup_records
                     WHERE tenant_id = p_tenant_id ORDER BY taken_at DESC LIMIT 100);
  RETURN v_id;
END
$$;

REVOKE ALL ON FUNCTION public.record_shop_backup(uuid, text, int, text[], text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_shop_backup(uuid, text, int, text[], text) TO authenticated, service_role;

-- ── reading ─────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.backup_status(
  p_tenant_id uuid,
  p_tables    text[] DEFAULT NULL,
  p_format    int    DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  v_need  text[];
  v_all   jsonb;
  v_file  jsonb := NULL;
  v_miss  text[];
  v_last  jsonb;
  v_ok    jsonb;
  v_dl    jsonb;
  v_dr    jsonb;
BEGIN
  PERFORM public._assert_shop_owner(p_tenant_id);
  v_need := public._restore_needs_tables();

  -- Every record with its verdict, newest first, judged by today's rule.
  -- (No temp table: this function is STABLE.)
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'taken_at', r.taken_at, 'kind', r.kind, 'format', r.format, 'ref', r.ref,
           'restorable', cardinality(public._backup_missing_tables(r.format, r.tables, v_need)) = 0)
           ORDER BY r.taken_at DESC), '[]'::jsonb)
    INTO v_all
    FROM public.shop_backup_records r
   WHERE r.tenant_id = p_tenant_id;

  SELECT e INTO v_last FROM jsonb_array_elements(v_all) WITH ORDINALITY x(e, n) ORDER BY n LIMIT 1;
  SELECT e INTO v_ok   FROM jsonb_array_elements(v_all) WITH ORDINALITY x(e, n)
   WHERE (e ->> 'restorable')::boolean ORDER BY n LIMIT 1;
  SELECT e INTO v_dl   FROM jsonb_array_elements(v_all) WITH ORDINALITY x(e, n)
   WHERE e ->> 'kind' = 'download' ORDER BY n LIMIT 1;
  SELECT e INTO v_dr   FROM jsonb_array_elements(v_all) WITH ORDINALITY x(e, n)
   WHERE e ->> 'kind' = 'drive' ORDER BY n LIMIT 1;

  IF p_tables IS NOT NULL THEN
    v_miss := public._backup_missing_tables(p_format, p_tables, v_need);
    v_file := jsonb_build_object('restorable', cardinality(v_miss) = 0, 'missing', to_jsonb(v_miss));
  END IF;

  RETURN jsonb_build_object(
    'tenant_id',                p_tenant_id,
    'needs_fresh_backup',       v_ok IS NULL,
    'last_backup_at',           v_last -> 'taken_at',
    'last_backup_kind',         v_last -> 'kind',
    'last_backup_format',       v_last -> 'format',
    'last_backup_restorable',   v_last -> 'restorable',
    'last_restorable_at',       v_ok -> 'taken_at',
    'last_restorable_kind',     v_ok -> 'kind',
    'last_download_at',         v_dl -> 'taken_at',
    'last_download_restorable', v_dl -> 'restorable',
    'last_drive_at',            v_dr -> 'taken_at',
    'last_drive_restorable',    v_dr -> 'restorable',
    'backups',                  COALESCE((SELECT jsonb_agg(e ORDER BY n) FROM jsonb_array_elements(v_all)
                                           WITH ORDINALITY x(e, n) WHERE n <= 40), '[]'::jsonb),
    'file',                     v_file);
END
$$;

REVOKE ALL ON FUNCTION public.backup_status(uuid, text[], int) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.backup_status(uuid, text[], int) TO authenticated, service_role;
