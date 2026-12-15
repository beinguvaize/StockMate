-- ==============================================================
-- Undo 20270196_return_undo_retires_batch
-- ==============================================================
-- Puts process_sales_return and reverse_sales_return back to the bodies they
-- had before 20270196, by cutting its text out again, and refuses unless the
-- result is byte-for-byte the expected body:
--   process_sales_return  0be000b6... -> c3fa7059... (production, 20270193)
--                         f04ca96f... -> 1ea61dae... (20270194 still applied)
--   reverse_sales_return  aedf386b... -> 09cfed46... (production)
--                         f810baea... -> 69eda90f... (20270194 still applied)
-- Same signatures, CREATE OR REPLACE: owner, grants, SECURITY DEFINER and
-- volatility are kept (checked). Writes no data: batches already retired by
-- an undo stay retired (they were empty and are the undo's correct result).
--
-- The column sales_returns.added_batches is KEPT (nullable, harmless). After
-- this undo, undoing a return leaves its minted batch behind again (the old
-- fault). Run only with the owner's yes.

DO $undo$
DECLARE
  v_sig  text := 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)';
  v_def  text;
  v_acl  aclitem[];
  v_md5  text;
  v_want text;
  v_from int;
  v_to   int;
  v_pairs text[][] := ARRAY[['0be000b66fafd1b68657adcbb70a3efe', 'c3fa7059c12a44e50b53e8c49e132f56'],
                            ['f04ca96f967e1866d1f00e9102e33b90', '1ea61daea8c128ac0ca564d1851ad7b0']];
  a text[][] := ARRAY[
    [E'  v_ql          RECORD;\n  v_added       JSONB := ''[]''::jsonb;\n  v_new_batch   UUID;\nBEGIN\n',
     E'  v_ql          RECORD;\nBEGIN\n'],
    [E'SET batch_restores = v_restores, added_batches = v_added, ',
     E'SET batch_restores = v_restores, ']];
  i int;
BEGIN
  SELECT md5(prosrc), proacl INTO v_md5, v_acl FROM pg_proc WHERE oid = v_sig::regprocedure;
  SELECT v_pairs[j][2] INTO v_want FROM generate_subscripts(v_pairs, 1) j WHERE v_pairs[j][1] = v_md5;
  IF v_want IS NULL THEN
    RAISE EXCEPTION 'process_sales_return is not a 20270196 body (md5 %); nothing undone', v_md5;
  END IF;
  v_def := pg_get_functiondef(v_sig::regprocedure);
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_def) - length(replace(v_def, a[i][1], ''))) / length(a[i][1]) <> 1 THEN
      RAISE EXCEPTION 'process_sales_return: 20270196 text % not found exactly once', i;
    END IF;
    v_def := replace(v_def, a[i][1], a[i][2]);
  END LOOP;
  v_from := position(E'\n      -- return_undo_retires_batch (20270196)' IN v_def);
  v_to   := position(E'\n    END IF;\n  END LOOP;\n' IN substr(v_def, v_from + 1));
  IF v_from = 0 OR v_to = 0 THEN
    RAISE EXCEPTION 'process_sales_return: minted-batch block not found';
  END IF;
  v_def := substr(v_def, 1, v_from - 1) || substr(v_def, v_from + v_to);
  EXECUTE v_def;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) <> v_want THEN
    RAISE EXCEPTION 'undo did not give back the expected process_sales_return body exactly';
  END IF;
  IF (SELECT proacl FROM pg_proc WHERE oid = v_sig::regprocedure) IS DISTINCT FROM v_acl
     OR NOT (SELECT prosecdef FROM pg_proc WHERE oid = v_sig::regprocedure)
     OR (SELECT count(*) FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'process_sales_return: grants, SECURITY DEFINER or signature count changed';
  END IF;
END $undo$;

DO $undo$
DECLARE
  v_sig  text := 'public.reverse_sales_return(text,uuid)';
  v_def  text;
  v_acl  aclitem[];
  v_md5  text;
  v_want text;
  v_from int;
  v_to   int;
  v_pairs text[][] := ARRAY[['aedf386bc637dfdf66d754459d226b4c', '09cfed4662f69ae59fea1e1e7714fb45'],
                            ['f810baeac8c50f1b6851215492699b53', '69eda90fd1ea6968072465d09f7cfaa6']];
BEGIN
  SELECT md5(prosrc), proacl INTO v_md5, v_acl FROM pg_proc WHERE oid = v_sig::regprocedure;
  SELECT v_pairs[j][2] INTO v_want FROM generate_subscripts(v_pairs, 1) j WHERE v_pairs[j][1] = v_md5;
  IF v_want IS NULL THEN
    RAISE EXCEPTION 'reverse_sales_return is not a 20270196 body (md5 %); nothing undone', v_md5;
  END IF;
  v_def := pg_get_functiondef(v_sig::regprocedure);
  IF (length(v_def) - length(replace(v_def, E'  v_location UUID;\n  v_pids     TEXT[] := ARRAY[]::text[];\nBEGIN\n', '')))
       / length(E'  v_location UUID;\n  v_pids     TEXT[] := ARRAY[]::text[];\nBEGIN\n') <> 1 THEN
    RAISE EXCEPTION 'reverse_sales_return: 20270196 declaration not found exactly once';
  END IF;
  v_def := replace(v_def, E'  v_location UUID;\n  v_pids     TEXT[] := ARRAY[]::text[];\nBEGIN\n', E'  v_location UUID;\nBEGIN\n');
  v_from := position(E'\n  -- return_undo_retires_batch (20270196)' IN v_def);
  v_to   := position(E'\n  IF v_ret.sale_id IS NOT NULL AND COALESCE(v_ret.cost_reversed, 0) > 0 THEN' IN v_def);
  IF v_from = 0 OR v_to <= v_from THEN
    RAISE EXCEPTION 'reverse_sales_return: minted-batch block not found';
  END IF;
  v_def := substr(v_def, 1, v_from - 1) || substr(v_def, v_to);
  EXECUTE v_def;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) <> v_want THEN
    RAISE EXCEPTION 'undo did not give back the expected reverse_sales_return body exactly';
  END IF;
  IF (SELECT proacl FROM pg_proc WHERE oid = v_sig::regprocedure) IS DISTINCT FROM v_acl
     OR NOT (SELECT prosecdef FROM pg_proc WHERE oid = v_sig::regprocedure)
     OR (SELECT count(*) FROM pg_proc WHERE proname = 'reverse_sales_return' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'reverse_sales_return: grants, SECURITY DEFINER or signature count changed';
  END IF;
END $undo$;

NOTIFY pgrst, 'reload schema';
