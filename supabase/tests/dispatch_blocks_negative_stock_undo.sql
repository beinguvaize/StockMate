-- ==============================================================
-- Undo 20270195_dispatch_blocks_negative_stock: dispatch_sale back to 20270192's body
-- ==============================================================
-- Cuts the stock check out of the live body, and refuses unless the result
-- is byte-for-byte 20270192's body (md5 of prosrc
-- a86ed89a0c1fb85092aeb428738555e8). Same signature, CREATE OR REPLACE:
-- owner, grants, SECURITY DEFINER and volatility are kept (checked).
-- Writes no data. Run only with the owner's yes.

DO $undo$
DECLARE
  v_sig  text := 'public.dispatch_sale(text,uuid)';
  v_def  text;
  v_acl  aclitem[];
  v_from int;
  v_to   int;
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) <> 'dee204add80d7c86af068d26b76ba627' THEN
    RAISE EXCEPTION 'dispatch_sale is not the 20270195 body; nothing undone';
  END IF;
  SELECT proacl INTO v_acl FROM pg_proc WHERE oid = v_sig::regprocedure;
  v_def := pg_get_functiondef(v_sig::regprocedure);

  v_from := position(E'\n  -- dispatch_blocks_negative_stock (20270195)' IN v_def);
  v_to   := position(E'\n  FOR item IN SELECT * FROM jsonb_to_recordset(v_sale.items) AS x(id TEXT, quantity NUMERIC, name TEXT) LOOP' IN v_def);
  IF v_from = 0 OR v_to <= v_from THEN
    RAISE EXCEPTION 'stock check block not found';
  END IF;
  v_def := substr(v_def, 1, v_from - 1) || substr(v_def, v_to);

  EXECUTE v_def;

  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) <> 'a86ed89a0c1fb85092aeb428738555e8' THEN
    RAISE EXCEPTION 'undo did not give back 20270192''s body exactly';
  END IF;
  IF (SELECT proacl FROM pg_proc WHERE oid = v_sig::regprocedure) IS DISTINCT FROM v_acl
     OR NOT (SELECT prosecdef FROM pg_proc WHERE oid = v_sig::regprocedure)
     OR (SELECT count(*) FROM pg_proc WHERE proname = 'dispatch_sale' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'grants, SECURITY DEFINER or signature count changed';
  END IF;
END $undo$;

NOTIFY pgrst, 'reload schema';
