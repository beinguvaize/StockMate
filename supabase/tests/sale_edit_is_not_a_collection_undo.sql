-- ==============================================================
-- UNDO 20270225 sale_edit_is_not_a_collection (exact reverse; one statement)
-- ==============================================================
-- Reverse anchor swaps on edit_sale and post_sale_to_ledger. No rows were
-- written by the migration, so none are touched here.

DO $undo$
DECLARE
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);

  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.se_unswap(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION 'undo 20270225: anchor "%" found % times', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_get_functiondef('public.edit_sale'::regproc);
  v_def := pg_temp.se_unswap(v_def,
    E'  -- sale_edit_is_not_a_collection (20270225): post_sale_to_ledger reposts, never a collection.\n'
    '  PERFORM set_config(''app.sale_edit'', ''on'', true);\n',
    '', 'edit_sale mark on');
  v_def := pg_temp.se_unswap(v_def,
    E'  PERFORM set_config(''app.sale_edit'', '''', true);\n',
    '', 'edit_sale mark off');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.post_sale_to_ledger()'::regprocedure);
  v_def := pg_temp.se_unswap(v_def,
    E'    -- sale_edit_is_not_a_collection (20270225): edit_sale''s raise is a repost.\n'
    '    IF NOT v_edited AND v_delta > 0 AND v_method <> ''CREDIT''\n'
    '       AND COALESCE(current_setting(''app.sale_edit'', true), '''') <> ''on'' THEN\n',
    E'    IF NOT v_edited AND v_delta > 0 AND v_method <> ''CREDIT'' THEN\n',
    'post_sale_to_ledger collection branch');
  EXECUTE v_def;

  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname IN ('edit_sale', 'post_sale_to_ledger')
              AND (prosrc LIKE '%20270225%' OR prosrc LIKE '%app.sale_edit%')) THEN
    RAISE EXCEPTION 'undo 20270225: a body still carries 20270225';
  END IF;

  DROP FUNCTION pg_temp.se_unswap(text, text, text, text);
END
$undo$;
