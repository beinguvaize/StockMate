-- ==============================================================
-- UNDO 20270229 ledger_keeps_collections (exact reverse; one statement)
-- ==============================================================
-- Removes the refusal from post_sale_to_ledger. No rows were written by the
-- migration, so none are touched here. Independent of the other undos.

DO $undo$
DECLARE
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  -- 20270230 builds on this one (its anchors include these lines): undo
  -- 20270230 first (reverse_sale_collection_undo.sql).
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND (proname = 'reverse_sale_collection' OR prosrc LIKE '%20270230%')) THEN
    RAISE EXCEPTION 'undo 20270229: 20270230 is applied; undo it first';
  END IF;

  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.lk_unswap(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION 'undo 20270229: anchor "%" found % times', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_get_functiondef('public.post_sale_to_ledger()'::regprocedure);
  v_def := pg_temp.lk_unswap(v_def,
    E'    -- ledger_keeps_collections (20270229): money collected later is never\n'
    '    -- deleted by a paid decrease or a switch to CREDIT: refused instead.\n'
    '    IF v_coll_sum > 0 AND (v_method = ''CREDIT'' OR v_amount < v_coll_sum)\n'
    '       AND COALESCE(current_setting(''app.fifo_replay'', true), '''') <> ''on'' THEN\n'
    '      RAISE EXCEPTION USING\n'
    '        MESSAGE = ''PAID_BELOW_COLLECTED: This bill has '' || chr(8377)\n'
    '                  || to_char(v_coll_sum + COALESCE(NEW.receipt_paid, 0), ''FM999999999990.00'')\n'
    '                  || '' collected later; paid cannot go below that.'',\n'
    '        HINT = ''PAID_BELOW_COLLECTED'';\n'
    '    END IF;\n'
    '\n',
    '', 'refusal block');
  EXECUTE v_def;

  IF EXISTS (SELECT 1 FROM pg_proc WHERE oid = 'public.post_sale_to_ledger()'::regprocedure
              AND (prosrc LIKE '%20270229%' OR prosrc LIKE '%PAID_BELOW_COLLECTED%')) THEN
    RAISE EXCEPTION 'undo 20270229: post_sale_to_ledger still carries 20270229';
  END IF;

  DROP FUNCTION pg_temp.lk_unswap(text, text, text, text);
END
$undo$;
