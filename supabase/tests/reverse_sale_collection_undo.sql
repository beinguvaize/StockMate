-- ==============================================================
-- UNDO 20270230 reverse_sale_collection (exact reverse; one statement)
-- ==============================================================
-- Refused while any reversal row exists (dropping reverses_id would lose
-- which collection it reversed). Otherwise: drop the function, the column
-- and index, and reverse every anchor swap, last first.
-- Undo this BEFORE the undos of 20270227 / 20270228 / 20270229.

DO $undo$
DECLARE
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  -- 20270233 rewrote edit_sale lines this undo swaps back: undo it first.
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname = 'edit_sale' AND prosrc LIKE '%20270233%') THEN
    RAISE EXCEPTION 'undo 20270230: undo 20270233 (receipt_money_respreads) first';
  END IF;
  IF EXISTS (SELECT 1 FROM public.account_transactions WHERE reverses_id IS NOT NULL) THEN
    RAISE EXCEPTION 'undo 20270230: reversal rows exist; undoing would lose their link';
  END IF;

  DROP FUNCTION public.reverse_sale_collection(text, text, numeric, text, text);

  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.rc_swap(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION 'undo 20270230: anchor "%" found % times', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_get_functiondef('public.audit_sale_ledger'::regproc);
  v_def := pg_temp.rc_swap(v_def,
    E'    SELECT SUM(CASE WHEN upper(COALESCE(at.direction, ''IN'')) = ''OUT'' THEN -amount ELSE amount END) posted, COUNT(*)::int rows  -- 20270230\n',
    E'    SELECT SUM(amount) posted, COUNT(*)::int rows\n',
    'audit signed');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.unvoid_sale'::regproc);
  v_def := pg_temp.rc_swap(v_def,
    E'  SELECT COALESCE(SUM(CASE WHEN note = ''Collection reversed'' THEN -amount ELSE amount END), 0) INTO v_uv_coll  -- 20270230\n    FROM public.account_transactions\n   WHERE ref_type = ''SALE'' AND ref_id = p_id AND tenant_id = v_sale.tenant_id\n     AND note IN (''Collection on sale'', ''Collection reversed'');\n',
    E'  SELECT COALESCE(SUM(amount), 0) INTO v_uv_coll\n    FROM public.account_transactions\n   WHERE ref_type = ''SALE'' AND ref_id = p_id AND tenant_id = v_sale.tenant_id\n     AND note = ''Collection on sale'';\n',
    'unvoid net collections');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.edit_sale'::regproc);
  v_def := pg_temp.rc_swap(v_def,
    E'                    -- 20270230: only the collections can be reversed here; receipts are the rest.\n                    || ''. Reverse '' || chr(8377)\n                    || to_char(LEAST(v_kc_floor - v_total_rounded, v_kc_coll), ''FM999999999990.00'')\n                    || '' of that collection first (Reverse collection on this bill)''\n                    || CASE WHEN v_kc_floor - v_total_rounded > v_kc_coll\n                            THEN '' and take '' || chr(8377)\n                                 || to_char(v_kc_floor - v_total_rounded - v_kc_coll, ''FM999999999990.00'')\n                                 || '' of client receipt money off this bill (change the receipt)''\n                            ELSE '''' END\n                    || '', then edit.'',\n',
    E'                    || ''. Refund the extra '' || chr(8377)\n                    || to_char(v_kc_floor - v_total_rounded, ''FM999999999990.00'')\n                    || '' first (cash refund), then edit.'',\n',
    'edit wording');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.edit_sale'::regproc);
  v_def := pg_temp.rc_swap(v_def,
    E'    SELECT COALESCE(SUM(CASE WHEN note = ''Collection reversed'' THEN -amount ELSE amount END), 0) INTO v_kc_coll  -- 20270230\n      FROM public.account_transactions\n     WHERE ref_type = ''SALE'' AND ref_id = p_id AND tenant_id = v_tenant_id\n       AND note IN (''Collection on sale'', ''Collection reversed'');\n',
    E'    SELECT COALESCE(SUM(amount), 0) INTO v_kc_coll\n      FROM public.account_transactions\n     WHERE ref_type = ''SALE'' AND ref_id = p_id AND tenant_id = v_tenant_id\n       AND note = ''Collection on sale'';\n',
    'edit net collections');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.post_sale_to_ledger()'::regprocedure);
  v_def := pg_temp.rc_swap(v_def,
    E'         AND note IS DISTINCT FROM ''Collection on sale''\n         AND note IS DISTINCT FROM ''Collection reversed'';  -- 20270230\n',
    E'         AND note IS DISTINCT FROM ''Collection on sale'';\n',
    'repost keeps reversals');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.post_sale_to_ledger()'::regprocedure);
  v_def := pg_temp.rc_swap(v_def,
    E'    IF v_method = ''CREDIT'' OR v_amount < v_coll_sum THEN\n      DELETE FROM account_transactions\n       WHERE ref_type=''SALE'' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id\n         -- 20270230: a fully reversed collection and its reversal stay.\n         AND (v_coll_sum > 0 OR note IS NULL OR note NOT IN (''Collection on sale'', ''Collection reversed''));\n    ELSE\n',
    E'    IF v_method = ''CREDIT'' OR v_amount < v_coll_sum THEN\n      DELETE FROM account_transactions\n       WHERE ref_type=''SALE'' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id;\n    ELSE\n',
    'delete-all keeps pairs');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.post_sale_to_ledger()'::regprocedure);
  v_def := pg_temp.rc_swap(v_def,
    E'    -- 20270230: collections less their reversals.\n    SELECT COALESCE(SUM(CASE WHEN note = ''Collection reversed'' THEN -amount ELSE amount END), 0) INTO v_coll_sum\n      FROM account_transactions\n     WHERE ref_type=''SALE'' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id\n       AND note IN (''Collection on sale'', ''Collection reversed'');\n',
    E'    SELECT COALESCE(SUM(amount), 0) INTO v_coll_sum\n      FROM account_transactions\n     WHERE ref_type=''SALE'' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id\n       AND note = ''Collection on sale'';\n',
    'net collections');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.post_sale_to_ledger()'::regprocedure);
  v_def := pg_temp.rc_swap(v_def,
    E'    IF NEW.deleted_at IS NOT NULL THEN\n      DELETE FROM account_transactions\n       WHERE ref_type=''SALE'' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id;\n      RETURN NEW;\n    END IF;\n\n    -- reverse_sale_collection (20270230) wrote its own reversal row; nothing to repost.\n    IF COALESCE(current_setting(''app.collection_reverse'', true), '''') = ''on'' THEN\n      RETURN NEW;\n    END IF;\n',
    E'    IF NEW.deleted_at IS NOT NULL THEN\n      DELETE FROM account_transactions\n       WHERE ref_type=''SALE'' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id;\n      RETURN NEW;\n    END IF;\n',
    'mark');
  EXECUTE v_def;

  DROP FUNCTION pg_temp.rc_swap(text, text, text, text);

  DROP INDEX public.account_transactions_reverses_idx;
  ALTER TABLE public.account_transactions DROP COLUMN reverses_id;

  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname IN ('post_sale_to_ledger', 'edit_sale', 'unvoid_sale', 'audit_sale_ledger')
              AND prosrc LIKE '%20270230%') THEN
    RAISE EXCEPTION 'undo 20270230: a body still carries 20270230';
  END IF;
END
$undo$;
