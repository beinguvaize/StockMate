-- Undo of 20270276_transfer_resend_guard.sql: the function as 20270265 left it, byte for byte, with its
-- seven arguments. Put the apps back first: one that sends p_op_id finds no such function after this.

SET LOCAL lock_timeout = '10s';

DO $patch$
DECLARE
  v_oid oid;
  v_n   int;
  v_def text;
  v_acl text;
  v_own oid;
  x     text[];
BEGIN
  SELECT count(*), min(oid::bigint)::oid INTO v_n, v_oid FROM pg_proc
   WHERE pronamespace = 'public'::regnamespace AND proname = 'transfer_inventory_atomic';
  IF v_n <> 1 THEN
    RAISE EXCEPTION 'transfer_inventory_atomic has % versions here, not one; nothing changed', v_n;
  END IF;
  SELECT pg_get_functiondef(oid), proacl::text, proowner INTO v_def, v_acl, v_own FROM pg_proc WHERE oid = v_oid;
  IF md5((SELECT prosrc FROM pg_proc WHERE oid = v_oid)) = 'c0a5ea8e0d3d5affbc3a766e66e001a2' THEN
    RAISE NOTICE 'transfer_inventory_atomic: already as before';
    RETURN;
  END IF;
  IF md5((SELECT prosrc FROM pg_proc WHERE oid = v_oid)) <> 'a450c28a1e116e56ce74dc869a75b58a' THEN
    RAISE EXCEPTION 'this is not the body 20270276 leaves (md5 %); nothing changed', md5((SELECT prosrc FROM pg_proc WHERE oid = v_oid));
  END IF;

  FOREACH x SLICE 1 IN ARRAY ARRAY[
      ARRAY[$a$p_note text DEFAULT NULL::text, p_op_id text DEFAULT NULL::text)$a$,
$a$p_note text DEFAULT NULL::text)$a$],
      ARRAY[$a$ RETURNS boolean
$a$,
$a$ RETURNS void
$a$],
      ARRAY[$a$  -- transfer_resend_guard (20270276): a move already made with this id is not made again. Its
  -- caller never got the answer and asked once more; a move that was refused left no id behind.
  IF NULLIF(p_op_id, '') IS NOT NULL THEN
    INSERT INTO public.processed_ops (fn, op_id, tenant_id)
    VALUES ('transfer_inventory_atomic', p_tenant_id::text || ':' || p_op_id, p_tenant_id)
    ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN
      RETURN false;
    END IF;
  END IF;

  IF p_qty IS NULL OR p_qty <= 0 THEN
$a$,
$a$  IF p_qty IS NULL OR p_qty <= 0 THEN
$a$],
      ARRAY[$a$          'IN', p_qty, COALESCE(p_note, 'Transfer in'), p_user_id, p_tenant_id, p_to_location_id::text);
  RETURN true;
$a$,
$a$          'IN', p_qty, COALESCE(p_note, 'Transfer in'), p_user_id, p_tenant_id, p_to_location_id::text);
$a$]
  ] LOOP
    IF length(v_def) - length(replace(v_def, x[1], '')) <> length(x[1]) THEN
      RAISE EXCEPTION 'a text to change is not there exactly once; nothing changed';
    END IF;
    v_def := replace(v_def, x[1], x[2]);
  END LOOP;

  -- Another list of arguments is another function: the old one goes, or a call could mean either.
  DROP FUNCTION public.transfer_inventory_atomic(text,uuid,uuid,numeric,uuid,text,text,text);
  EXECUTE v_def;
  EXECUTE format('ALTER FUNCTION public.transfer_inventory_atomic(text,uuid,uuid,numeric,uuid,text,text) OWNER TO %I', v_own::regrole);
  REVOKE ALL ON FUNCTION public.transfer_inventory_atomic(text,uuid,uuid,numeric,uuid,text,text) FROM PUBLIC, anon;
  GRANT EXECUTE ON FUNCTION public.transfer_inventory_atomic(text,uuid,uuid,numeric,uuid,text,text) TO authenticated, service_role;

  SELECT oid INTO v_oid FROM pg_proc WHERE oid = to_regprocedure('public.transfer_inventory_atomic(text,uuid,uuid,numeric,uuid,text,text)');
  IF md5((SELECT prosrc FROM pg_proc WHERE oid = v_oid)) <> 'c0a5ea8e0d3d5affbc3a766e66e001a2' THEN
    RAISE EXCEPTION 'transfer_inventory_atomic: more than the marked parts changed';
  END IF;
  IF (SELECT array_agg(a::text ORDER BY a::text) FROM pg_proc, unnest(proacl) a WHERE oid = v_oid)
     IS DISTINCT FROM (SELECT array_agg(a ORDER BY a) FROM unnest(v_acl::text[]) a) THEN
    RAISE EXCEPTION 'transfer_inventory_atomic: the grants are not those it had: %', v_acl;
  END IF;
  RAISE NOTICE 'transfer_inventory_atomic: as before';
END
$patch$;

NOTIFY pgrst, 'reload schema';
