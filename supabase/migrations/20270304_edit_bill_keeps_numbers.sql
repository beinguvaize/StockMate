-- ============================================================================
-- Edit bill keeps each line's own bill number
-- ============================================================================
--
-- One bill in the list can hold lines of two supplier bills, each with its number.
-- Edit bill has one number field, and the server wrote it on every line, also when
-- nobody had touched it.
--
-- Now, when the number sent is one that a line of the bill already has, it was not
-- changed and every line keeps its own (an empty field: when a line has no number).
-- Any other number goes on every line, and an emptied field takes the number off
-- every line when they all had one. A bill with one number is saved as before.
-- Spaces around a number do not count.
--
-- A number that is the same as a line's apart from capitals and spaces is a correction
-- of it: only the lines with that number take the new spelling.
--
-- One statement of one body changes. Same signature, owner, grants, search_path,
-- SECURITY DEFINER and volatility, all checked here. No trigger, table or row changes.
--
-- ORDER: it runs on today's body or on the one 20270274 and 20270277 leave. It must not
-- run between those two. If this one is live first, 20270274 stops at its own check:
-- undo this one, apply 20270274 and 20270277, then apply this one again.
-- Undo: supabase/tests/edit_bill_keeps_numbers_undo.sql
-- Test: supabase/tests/edit_bill_keeps_numbers_local.sh
-- ============================================================================
DO $patch$
DECLARE
  v_fn   text := 'public.edit_purchase_bill(uuid,text,text,text,text,text,jsonb,text,text)';
  v_oid  oid := to_regprocedure(v_fn);
  v_want text;
  v_meta text;
BEGIN
  SELECT f.after INTO v_want FROM (VALUES
    ('556345d17ff2d7b999bd3ee2df70a947', 'fa04d7e6efa3912e8515aeabe2134bcd'),  -- today
    ('697b7e5a08488d6782c842da74165d64', 'd7ec97abcfd89f210c4f27f0f4e2c11d')   -- after 20270274 and 20270277
  ) f(before, after) WHERE f.before = (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_oid);
  IF v_want IS NULL THEN
    RAISE EXCEPTION '20270304: edit_purchase_bill is not a body this was written against; nothing changed';
  END IF;
  SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) INTO v_meta FROM pg_proc WHERE oid = v_oid;
  EXECUTE replace(pg_get_functiondef(v_oid), $was$
     SET bill_no = NULLIF(p_bill_no, ''), bill_id = p_bill_id, updated_at = now()
$was$, $new$
     SET bill_no = CASE
           -- 20270304: the number sent is one the bill's lines already have, so it was
           -- not changed: each line keeps its own.
           WHEN EXISTS (SELECT 1 FROM public.purchases s
                         WHERE s.tenant_id = p_tenant_id AND s.bill_id = p_bill_id AND s.deleted_at IS NULL
                           AND COALESCE(btrim(s.bill_no), '') = COALESCE(btrim(p_bill_no), '')) THEN bill_no
           -- The same apart from capitals and spaces: only the lines with that number
           -- take the new spelling. Any other number goes on every line.
           WHEN regexp_replace(upper(p_bill_no), '\s', '', 'g') IS DISTINCT FROM regexp_replace(upper(bill_no), '\s', '', 'g')
            AND EXISTS (SELECT 1 FROM public.purchases s
                         WHERE s.tenant_id = p_tenant_id AND s.bill_id = p_bill_id AND s.deleted_at IS NULL
                           AND regexp_replace(upper(s.bill_no), '\s', '', 'g') = regexp_replace(upper(p_bill_no), '\s', '', 'g')) THEN bill_no
           ELSE NULLIF(btrim(p_bill_no), '') END,
         bill_id = p_bill_id, updated_at = now()
$new$);
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM v_want
     OR (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM v_meta
     OR (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'edit_purchase_bill') <> 1 THEN
    RAISE EXCEPTION '20270304: edit_purchase_bill did not come out as expected; nothing changed';
  END IF;
END
$patch$;
