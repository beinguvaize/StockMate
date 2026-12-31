-- ============================================================================
-- A stock move sent again after a lost answer is made once
-- ============================================================================
--
-- transfer_inventory_atomic moves an item between two of the shop's places: a van load
-- or unload, Transfer Stock. It took no request id. When the answer was lost (the network
-- dropped, the server was slow) the move may have been made, and pressing again made it a
-- second time: twice the goods on the van, on paper.
--
-- New, last and optional: p_op_id. The first move with an id claims it in processed_ops,
-- in the same transaction as the move; the same id again does nothing. Two at the same
-- instant: the second waits for the first. A refused move (not enough stock) leaves no id
-- behind, so it can be corrected and sent again. The same rule as adjust_inventory_atomic
-- (20270105).
--
-- It now answers true when it moved the goods and false when this id had already moved
-- them. It answered nothing before, and no app reads an answer.
--
-- Not changed: a call without an id, from an app that does not send one yet, does exactly
-- what it did. Same checks, refusals, lock order (20270265), movements, owner and grants.
-- No table or row changes. Another list of arguments is another function, so the old one is
-- dropped: there is one version before and after.
--
-- Needs 20270265 (its body is checked by md5). Run twice, the second run changes nothing.
-- Undo: supabase/tests/transfer_resend_guard_undo.sql. Put the apps back first: one that
--       sends p_op_id finds no such function after it.
-- Test: supabase/tests/transfer_resend_guard_local.sh
-- ============================================================================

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
  IF md5((SELECT prosrc FROM pg_proc WHERE oid = v_oid)) = 'a450c28a1e116e56ce74dc869a75b58a' THEN
    RAISE NOTICE 'transfer_inventory_atomic: already has it';
    RETURN;
  END IF;
  IF md5((SELECT prosrc FROM pg_proc WHERE oid = v_oid)) <> 'c0a5ea8e0d3d5affbc3a766e66e001a2' THEN
    RAISE EXCEPTION 'this is not the body 20270265 leaves (md5 %); nothing changed', md5((SELECT prosrc FROM pg_proc WHERE oid = v_oid));
  END IF;

  FOREACH x SLICE 1 IN ARRAY ARRAY[
      ARRAY[$a$p_note text DEFAULT NULL::text)$a$,
$a$p_note text DEFAULT NULL::text, p_op_id text DEFAULT NULL::text)$a$],
      ARRAY[$a$ RETURNS void
$a$,
$a$ RETURNS boolean
$a$],
      ARRAY[$a$  IF p_qty IS NULL OR p_qty <= 0 THEN
$a$,
$a$  -- transfer_resend_guard (20270276): a move already made with this id is not made again. Its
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
$a$],
      ARRAY[$a$          'IN', p_qty, COALESCE(p_note, 'Transfer in'), p_user_id, p_tenant_id, p_to_location_id::text);
$a$,
$a$          'IN', p_qty, COALESCE(p_note, 'Transfer in'), p_user_id, p_tenant_id, p_to_location_id::text);
  RETURN true;
$a$]
  ] LOOP
    IF length(v_def) - length(replace(v_def, x[1], '')) <> length(x[1]) THEN
      RAISE EXCEPTION 'a text to change is not there exactly once; nothing changed';
    END IF;
    v_def := replace(v_def, x[1], x[2]);
  END LOOP;

  -- Another list of arguments is another function: the old one goes, or a call could mean either.
  DROP FUNCTION public.transfer_inventory_atomic(text,uuid,uuid,numeric,uuid,text,text);
  EXECUTE v_def;
  EXECUTE format('ALTER FUNCTION public.transfer_inventory_atomic(text,uuid,uuid,numeric,uuid,text,text,text) OWNER TO %I', v_own::regrole);
  REVOKE ALL ON FUNCTION public.transfer_inventory_atomic(text,uuid,uuid,numeric,uuid,text,text,text) FROM PUBLIC, anon;
  GRANT EXECUTE ON FUNCTION public.transfer_inventory_atomic(text,uuid,uuid,numeric,uuid,text,text,text) TO authenticated, service_role;

  SELECT oid INTO v_oid FROM pg_proc WHERE oid = to_regprocedure('public.transfer_inventory_atomic(text,uuid,uuid,numeric,uuid,text,text,text)');
  IF md5((SELECT prosrc FROM pg_proc WHERE oid = v_oid)) <> 'a450c28a1e116e56ce74dc869a75b58a' THEN
    RAISE EXCEPTION 'transfer_inventory_atomic: more than the marked parts changed';
  END IF;
  IF (SELECT array_agg(a::text ORDER BY a::text) FROM pg_proc, unnest(proacl) a WHERE oid = v_oid)
     IS DISTINCT FROM (SELECT array_agg(a ORDER BY a) FROM unnest(v_acl::text[]) a) THEN
    RAISE EXCEPTION 'transfer_inventory_atomic: the grants are not those it had: %', v_acl;
  END IF;
  RAISE NOTICE 'transfer_inventory_atomic: takes a request id';
END
$patch$;

NOTIFY pgrst, 'reload schema';
