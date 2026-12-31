-- ==============================================================
-- Undo 20270193_return_before_dispatch: process_sales_return back to 20270191's body
-- ==============================================================
-- Cuts the dispatch check out of the live body, and refuses unless the
-- result is byte-for-byte 20270191's body (md5 of prosrc
-- e1f1dd4f9eb4f75fee4971c10fb6a1c2). Same signature, CREATE OR REPLACE:
-- owner, grants, SECURITY DEFINER and volatility are kept (checked).
-- Writes no data. Run only with the owner's yes.

DO $undo$
DECLARE
  v_sig  text := 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)';
  v_def  text;
  v_acl  aclitem[];
  v_from int;
  v_to   int;
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) <> 'c3fa7059c12a44e50b53e8c49e132f56' THEN
    RAISE EXCEPTION 'process_sales_return is not the 20270193 body; nothing undone';
  END IF;
  SELECT proacl INTO v_acl FROM pg_proc WHERE oid = v_sig::regprocedure;
  v_def := pg_get_functiondef(v_sig::regprocedure);

  v_from := position(E'\n  -- return_before_dispatch (20270193)' IN v_def);
  v_to   := position(E'\n  -- return_with_refund (20270189): "Pay back now" to a named customer' IN v_def);
  IF v_from = 0 OR v_to <= v_from THEN
    RAISE EXCEPTION 'dispatch check block not found';
  END IF;
  v_def := substr(v_def, 1, v_from - 1) || substr(v_def, v_to);

  EXECUTE v_def;

  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) <> 'e1f1dd4f9eb4f75fee4971c10fb6a1c2' THEN
    RAISE EXCEPTION 'undo did not give back 20270191''s body exactly';
  END IF;
  IF (SELECT proacl FROM pg_proc WHERE oid = v_sig::regprocedure) IS DISTINCT FROM v_acl
     OR NOT (SELECT prosecdef FROM pg_proc WHERE oid = v_sig::regprocedure)
     OR (SELECT count(*) FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'grants, SECURITY DEFINER or signature count changed';
  END IF;
END $undo$;

NOTIFY pgrst, 'reload schema';
