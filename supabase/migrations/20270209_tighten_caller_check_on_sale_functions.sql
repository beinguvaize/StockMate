-- ============================================================================
-- Tighten the caller check on six SECURITY DEFINER functions
-- ============================================================================
--
-- Two kinds of check are added, each as one IF block at the top of the body.
-- Nothing else in any body changes: no figure, no posting, no signature, no
-- volatility, owner, grants or settings.
--
-- A. The login named in p_user_id must be a login of the caller's own shop
--    (or the caller is a global admin):
--      process_sale, edit_sale, process_purchase
--    These pick the shop the row is written to from p_user_id's users row.
--    The existing check only compares p_tenant_id with the caller's shop.
--
--    The rule is "same shop", not "p_user_id = auth.uid()", because these
--    legitimate callers name a login other than the one signed in:
--      - till_process_sale books the bill to the PIN cashier when that cashier
--        is a login of the bill's shop (else to the signed-in till login);
--      - receive_till_sales books it to cashier_id, refused unless that login
--        belongs to p_tenant_id;
--      - a web or phone queue replays a bill saved by one login after another
--        login of the same shop has signed in on that device;
--      - a global admin viewing a shop.
--    Every web and phone call passes the signed-in login's own id
--    (currentUser.id / supabase.auth.currentUser.id), which is always a
--    login of the caller's shop. A p_user_id of NULL is left to the errors
--    the bodies already raise for it.
--
-- B. p_tenant_id must be the caller's own shop (or the caller is a global
--    admin), the same check the other shop functions carry:
--      create_order, settle_purchase_payment, resolve_price
--    Skipped where the body already compares with current_tenant_id().
--
-- The service role has no auth.uid(), so current_tenant_id() is NULL and it
-- is refused by A and B; it is already refused by the existing check in
-- process_sale, edit_sale and process_purchase, and no edge function, job or
-- script calls the three in B.
--
-- How. Like 20261005, each function's own definition on the database this
-- runs on is read, the block is put after the first line that is only BEGIN,
-- and the result is created again. So drift between databases does not
-- matter, and a body is never replaced with another database's copy. Each
-- function must have exactly one signature here; a second one, or a body
-- that does not look as expected, stops the migration with nothing changed.
-- Run twice, it changes nothing the second time (marker below).
--
-- Undo: supabase/tests/tighten_caller_check_on_sale_functions_undo.sql
-- Test: supabase/tests/tighten_caller_check_on_sale_functions_test.sql
-- ============================================================================

BEGIN;

SET LOCAL lock_timeout = '10s';

DO $do$
DECLARE
  r        record;
  v_oid    oid;
  v_n      int;
  v_def    text;
  v_new    text;
  v_src    text;
  v_cfg    text;
  v_acl    text;
  v_check  text;
  v_marker constant text := 'caller check (20270209)';
  v_user_check constant text :=
       E'  -- caller check (20270209): the login named in p_user_id must be a login of the caller''s own shop\n'
    || E'  IF p_user_id IS NOT NULL AND NOT public.is_global_admin()\n'
    || E'     AND NOT EXISTS (SELECT 1 FROM public.users cc_u\n'
    || E'                      WHERE cc_u.id = p_user_id::text AND cc_u.tenant_id = public.current_tenant_id()) THEN\n'
    || E'    RAISE EXCEPTION ''Access denied'';\n'
    || E'  END IF;\n';
  v_shop_check constant text :=
       E'  -- caller check (20270209): p_tenant_id must be the caller''s own shop\n'
    || E'  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN\n'
    || E'    RAISE EXCEPTION ''Access denied'';\n'
    || E'  END IF;\n';
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('process_sale', 'user'), ('edit_sale', 'user'), ('process_purchase', 'user'),
      ('create_order', 'shop'), ('settle_purchase_payment', 'shop'), ('resolve_price', 'shop')
    ) AS t(fn, kind)
  LOOP
    SELECT count(*) INTO v_n FROM pg_proc
     WHERE pronamespace = 'public'::regnamespace AND proname = r.fn;
    IF v_n = 0 THEN
      RAISE NOTICE 'skipped (not on this database): %', r.fn;
      CONTINUE;
    END IF;
    IF v_n > 1 THEN
      RAISE EXCEPTION '% has % signatures here; nothing changed', r.fn, v_n;
    END IF;

    SELECT p.oid, p.prosrc, COALESCE(p.proconfig::text, ''), COALESCE(p.proacl::text, '')
      INTO v_oid, v_src, v_cfg, v_acl
      FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname = r.fn;

    IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = v_oid)
       OR (SELECT lanname FROM pg_language WHERE oid = (SELECT prolang FROM pg_proc WHERE oid = v_oid)) <> 'plpgsql' THEN
      RAISE EXCEPTION '% is not a plpgsql SECURITY DEFINER function here; nothing changed', r.fn;
    END IF;

    IF position(v_marker IN v_src) > 0 THEN
      RAISE NOTICE 'already has the check: %', r.fn;
      CONTINUE;
    END IF;

    IF r.kind = 'user' THEN
      IF v_src !~ 'p_user_id' OR v_src !~ 'current_tenant_id\(\)' OR v_src !~ 'v_user_tenant' THEN
        RAISE EXCEPTION '% does not look as expected (p_user_id / shop check / v_user_tenant); nothing changed', r.fn;
      END IF;
      v_check := v_user_check;
    ELSE
      IF v_src ~ 'current_tenant_id\(\)' THEN
        RAISE NOTICE 'already compares with the caller''s shop: %', r.fn;
        CONTINUE;
      END IF;
      IF v_src !~ 'p_tenant_id' THEN
        RAISE EXCEPTION '% does not use p_tenant_id; nothing changed', r.fn;
      END IF;
      v_check := v_shop_check;
    END IF;

    v_def := pg_get_functiondef(v_oid);
    -- The first line that is nothing but BEGIN opens the body (case-insensitive:
    -- settle_purchase_payment is written in lower case). No 'g' flag: first only.
    -- It must also be the first BEGIN of the body at all, so the block can
    -- never land inside a nested block.
    IF v_src !~* '\n[ \t]*BEGIN[ \t]*\n' THEN
      RAISE EXCEPTION '% has no line that is only BEGIN; nothing changed', r.fn;
    END IF;
    IF (regexp_match(v_src, '^(.*?)\n[ \t]*BEGIN[ \t]*\n', 'i'))[1] ~* '\mbegin\M' THEN
      RAISE EXCEPTION '% has a BEGIN before its body line; nothing changed', r.fn;
    END IF;
    v_new := regexp_replace(v_def, '(\n[ \t]*BEGIN[ \t]*\n)', E'\\1' || replace(v_check, '\', '\\'), 'i');
    EXECUTE v_new;

    -- Exactly the block was added, at the top; everything else as it was.
    IF (SELECT prosrc FROM pg_proc WHERE oid = v_oid) <>
       regexp_replace(v_src, '(\n[ \t]*BEGIN[ \t]*\n)', E'\\1' || replace(v_check, '\', '\\'), 'i') THEN
      RAISE EXCEPTION '%: body is not the old body plus the check', r.fn;
    END IF;
    IF (SELECT COALESCE(proconfig::text, '') FROM pg_proc WHERE oid = v_oid) <> v_cfg
       OR (SELECT COALESCE(proacl::text, '') FROM pg_proc WHERE oid = v_oid) <> v_acl
       OR NOT (SELECT prosecdef FROM pg_proc WHERE oid = v_oid) THEN
      RAISE EXCEPTION '%: settings, grants or SECURITY DEFINER changed', r.fn;
    END IF;
    RAISE NOTICE 'checked: %', r.fn;
  END LOOP;
END
$do$;

-- Every target that exists now carries a caller check.
DO $check$
DECLARE v_open text[];
BEGIN
  SELECT array_agg(p.proname ORDER BY p.proname) INTO v_open
    FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace
     AND p.proname IN ('process_sale', 'edit_sale', 'process_purchase',
                       'create_order', 'settle_purchase_payment', 'resolve_price')
     AND NOT (p.prosrc LIKE '%caller check (20270209)%'
              OR (p.proname IN ('create_order', 'settle_purchase_payment', 'resolve_price')
                  AND p.prosrc ~ 'current_tenant_id\(\)'));
  IF v_open IS NOT NULL THEN
    RAISE EXCEPTION 'Still without a caller check: %', array_to_string(v_open, ', ');
  END IF;
END
$check$;

COMMIT;
