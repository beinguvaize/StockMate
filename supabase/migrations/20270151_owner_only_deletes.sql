-- Only the shop owner may delete price lists, estimates and serial numbers
-- ============================================================================
--
-- Owner decision (6 Dec 2026): staff and managers keep creating and editing
-- price lists, estimates and serial numbers; deleting them is the owner's.
--
-- Before (production, read 6 Dec 2026):
--   * price_lists: price_lists_del (DELETE) lets any member of the shop
--     delete. No soft-delete trigger: the web's deletePrice (useOrders.js)
--     hard-deletes the row.
--   * estimates: tenant_isolation (ALL) and estimates_delete let any member
--     delete. trg_soft_delete (soft_delete_row, SECURITY DEFINER) turns a
--     DELETE into UPDATE ... SET deleted_at = now(). The web deletes by
--     setting deleted_at itself; the desktop's offline queue replays a delete
--     as an UPDATE of deleted_at (syncEngine.js).
--   * serial_numbers: tenant_isolation (ALL) and tenant_delete_serial_numbers
--     let any member delete. No app deletes one today (web or phone).
--   * The phone never deletes any of the three.
--
-- Why a trigger and not a policy: policies of one command are OR'd, so the
-- ALL policies on estimates and serial_numbers would still allow it; and a
-- policy that hides a row from DELETE answers "0 rows, no error", which the
-- web reads as success (a silent drop). A trigger refuses out loud.
--
-- After: one trigger function, two triggers per table:
--   BEFORE DELETE                                  (hard delete)
--   BEFORE UPDATE OF deleted_at WHEN NULL -> set   (soft delete, including
--                                                   soft_delete_row's UPDATE)
-- Refused unless the caller is the shop's owner (or a global admin), by the
-- helper every other owner-only rule uses: public.is_tenant_admin() (OWNER or
-- GLOBAL_ADMIN in public.users.roles; 20270140 uses it for five tables).
-- A global admin may act on any shop (as the existing policies allow); anyone
-- else must be in the row's shop: NOT COALESCE(x = current_tenant_id(), false).
--
-- Who it applies to: signed-in callers only (auth.role() anon/authenticated,
-- the same test as delete_sale / delete_purchase). The service role, pg_cron
-- and migrations (no JWT) are not stopped. A restore (app.restoring) stands
-- aside, as every shop-table trigger does.
--
-- Refusal: SQLSTATE 42501, so web and phone both show support code DB-02
-- "Not allowed" with this message; HINT OWNER_ONLY_DELETE.
-- Un-delete (deleted_at set -> NULL), create and edit: untouched.
--
-- Rollback:
--   DROP TRIGGER trg_owner_only_delete ON public.price_lists;   (and _soft)
--   DROP TRIGGER trg_owner_only_delete ON public.estimates;     (and _soft)
--   DROP TRIGGER trg_owner_only_delete ON public.serial_numbers;(and _soft)
--   DROP FUNCTION public._trg_owner_only_delete();

DO $guard$
DECLARE r record;
BEGIN
  IF to_regprocedure('public._trg_owner_only_delete()') IS NOT NULL
     OR EXISTS (SELECT 1 FROM pg_trigger WHERE tgname IN ('trg_owner_only_delete', 'trg_owner_only_delete_soft')) THEN
    RAISE EXCEPTION 'trg_owner_only_delete already exists: this migration has run, or something else defined it';
  END IF;
  -- the helpers this rule stands on, exactly as production has them (6 Dec 2026)
  FOR r IN SELECT * FROM (VALUES
    ('public.is_tenant_admin()',   '41d88db4e45e885a3b42f4e634528660'),
    ('public.current_tenant_id()', 'f06293805e697dfe41652f980047b313'),
    ('public.is_global_admin()',   '3acbb6646628ad8e7aca71123f756615'),
    ('public.is_restoring()',      '3f9de2eeb72c30a9cd1e013c65703ad8'),
    ('public.soft_delete_row()',   '181233cab42306902b351b682a288c9e'),
    ('auth.role()',                '8a3e05459e07e0633d43c6fba2a2cdf4')
  ) AS t(sig, md5) LOOP
    IF to_regprocedure(r.sig) IS NULL THEN
      RAISE EXCEPTION '% does not exist', r.sig;
    END IF;
    IF md5(pg_get_functiondef(r.sig::regprocedure)) <> r.md5 THEN
      RAISE EXCEPTION '% is not the body production had on 6 Dec 2026 (md5 %): re-read it before applying',
        r.sig, md5(pg_get_functiondef(r.sig::regprocedure));
    END IF;
  END LOOP;
  FOR r IN SELECT unnest(ARRAY['price_lists', 'estimates', 'serial_numbers']) AS tbl LOOP
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
                    AND table_name = r.tbl AND column_name = 'deleted_at')
       OR NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
                    AND table_name = r.tbl AND column_name = 'tenant_id') THEN
      RAISE EXCEPTION 'public.% lacks deleted_at or tenant_id', r.tbl;
    END IF;
  END LOOP;
END
$guard$;

CREATE FUNCTION public._trg_owner_only_delete()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
-- owner_only_deletes (20270151)
DECLARE
  v_what text;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  -- Only signed-in callers (the apps). Service role, cron, migrations pass.
  IF COALESCE(auth.role(), '') NOT IN ('anon', 'authenticated') THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  IF public.is_global_admin()
     OR (public.is_tenant_admin() AND COALESCE(OLD.tenant_id = public.current_tenant_id(), false)) THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  v_what := CASE TG_TABLE_NAME
              WHEN 'price_lists'    THEN 'a price from a price list'
              WHEN 'estimates'      THEN 'an estimate'
              WHEN 'serial_numbers' THEN 'a serial number'
              ELSE 'this'
            END;
  IF NOT COALESCE(OLD.tenant_id = public.current_tenant_id(), false) THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = format('You can only delete %s of your own shop.', v_what),
      HINT    = 'OWNER_ONLY_DELETE';
  END IF;
  RAISE EXCEPTION USING
    ERRCODE = '42501',
    MESSAGE = format('Only the shop owner can delete %s. You can still edit it.', v_what),
    HINT    = 'OWNER_ONLY_DELETE';
END;
$function$;

REVOKE ALL ON FUNCTION public._trg_owner_only_delete() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._trg_owner_only_delete() TO service_role;

DO $triggers$
DECLARE r record;
BEGIN
  FOR r IN SELECT unnest(ARRAY['price_lists', 'estimates', 'serial_numbers']) AS tbl LOOP
    -- 'trg_o…' sorts before estimates' 'trg_soft_delete', so a hard delete is
    -- judged here first; the soft-delete UPDATE it would make is judged too.
    EXECUTE format('CREATE TRIGGER trg_owner_only_delete BEFORE DELETE ON public.%I '
                   'FOR EACH ROW EXECUTE FUNCTION public._trg_owner_only_delete()', r.tbl);
    EXECUTE format('CREATE TRIGGER trg_owner_only_delete_soft BEFORE UPDATE OF deleted_at ON public.%I '
                   'FOR EACH ROW WHEN (OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL) '
                   'EXECUTE FUNCTION public._trg_owner_only_delete()', r.tbl);
  END LOOP;
END
$triggers$;

-- ── what was meant is what landed ───────────────────────────────────────────
DO $post$
DECLARE r record; v_src text;
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public._trg_owner_only_delete()'::regprocedure;
  IF position('public.is_restoring()' IN v_src) = 0 OR position('public.is_tenant_admin()' IN v_src) = 0
     OR position('COALESCE(OLD.tenant_id = public.current_tenant_id(), false)' IN v_src) = 0 THEN
    RAISE EXCEPTION '_trg_owner_only_delete lost its restore guard, owner check or strict shop check';
  END IF;
  IF has_function_privilege('anon', 'public._trg_owner_only_delete()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._trg_owner_only_delete()', 'EXECUTE')
     OR EXISTS (SELECT 1 FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
                 WHERE p.oid = 'public._trg_owner_only_delete()'::regprocedure AND a.grantee = 0) THEN
    RAISE EXCEPTION '_trg_owner_only_delete is callable by PUBLIC, anon or authenticated';
  END IF;
  FOR r IN SELECT unnest(ARRAY['price_lists', 'estimates', 'serial_numbers']) AS tbl LOOP
    IF (SELECT count(*) FROM pg_trigger t
         WHERE t.tgrelid = format('public.%I', r.tbl)::regclass AND t.tgenabled = 'O'
           AND t.tgfoid = 'public._trg_owner_only_delete()'::regprocedure
           AND t.tgname IN ('trg_owner_only_delete', 'trg_owner_only_delete_soft')) <> 2 THEN
      RAISE EXCEPTION 'public.% does not have both owner-only delete triggers enabled', r.tbl;
    END IF;
  END LOOP;
END
$post$;

NOTIFY pgrst, 'reload schema';
