-- Undo of 20270304: Edit bill writes the number it is sent on every line again.
-- Numbers saved meanwhile stay as they are.
DO $patch$
DECLARE
  v_fn   text := 'public.edit_purchase_bill(uuid,text,text,text,text,text,jsonb,text,text)';
  v_oid  oid := to_regprocedure(v_fn);
  v_want text;
  v_meta text;
BEGIN
  SELECT f.after INTO v_want FROM (VALUES
    ('8449eb1dd0746c2d43152842b4dfb9f9', '556345d17ff2d7b999bd3ee2df70a947'),  -- today
    ('3966101d3b9154943b246678e21fd713', '697b7e5a08488d6782c842da74165d64')   -- after 20270274 and 20270277
  ) f(before, after) WHERE f.before = (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_oid);
  IF v_want IS NULL THEN
    RAISE EXCEPTION 'undo of 20270304: edit_purchase_bill is not a body 20270304 leaves; nothing changed';
  END IF;
  SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) INTO v_meta FROM pg_proc WHERE oid = v_oid;
  EXECUTE replace(pg_get_functiondef(v_oid), $was$
     SET bill_no = CASE
           -- 20270304: the number sent is one the bill's lines already have, so it was
           -- not changed: each line keeps its own. Any other number goes on every line.
           WHEN EXISTS (SELECT 1 FROM public.purchases s
                         WHERE s.tenant_id = p_tenant_id AND s.bill_id = p_bill_id AND s.deleted_at IS NULL
                           AND COALESCE(btrim(s.bill_no), '') = COALESCE(btrim(p_bill_no), '')) THEN bill_no
           ELSE NULLIF(btrim(p_bill_no), '') END,
         bill_id = p_bill_id, updated_at = now()
$was$, $new$
     SET bill_no = NULLIF(p_bill_no, ''), bill_id = p_bill_id, updated_at = now()
$new$);
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM v_want
     OR (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM v_meta
     OR (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'edit_purchase_bill') <> 1 THEN
    RAISE EXCEPTION 'undo of 20270304: edit_purchase_bill did not come out as expected; nothing changed';
  END IF;
END
$patch$;
