-- ==============================================================
-- 20270225  An edit of a bill is not a collection
-- ==============================================================
-- Before: post_sale_to_ledger (sales AFTER INSERT/UPDATE) books a rise in a
-- bill's own paid money with the same date and method as a separate
-- 'Collection on sale' row (its walk-in "collect later" path). edit_sale
-- raising paidAmount (e.g. 60 -> 180, same date and method) therefore also
-- produced such a row (+120). A later edit of the bill's date or payment
-- method reposts the bill but KEEPS 'Collection on sale' rows (they are real
-- collections when settle_sale_payment made them), so that +120 stayed on
-- the old date and old method, and the bill's own row shrank to what was
-- left. The cash book then showed money on a day / in a till it never
-- reached.
--
-- After:
--   * edit_sale marks its own UPDATE of the bill:
--       set_config('app.sale_edit', 'on', true) before, '' after
--     (transaction-local; an error rolls it back with everything else).
--   * post_sale_to_ledger takes the collection path only when that mark is
--     not on. An edit that raises paid money is a repost instead: the
--     bill's non-collection rows are replaced by one 'POS sale (edited)' row
--     for (own paid - genuine collections), on the bill's date and method,
--     exactly as an edit that also changes the date or method already does.
--   * Genuine collections are untouched: settle_sale_payment (walk-in) and
--     any direct paid rise outside edit_sale still book 'Collection on
--     sale' on their own date and method.
--
-- Not touched: GL / P&L rules, profit / COGS, the offline-sales code, the
-- receipt (client_payments) rows. Signatures unchanged (no new overload).
-- Restore: post_sale_to_ledger already stands aside first while a restore
-- runs (is_restoring); edit_sale is not a trigger. No rows are rewritten by
-- this migration: rows made by the old path stay as they are (DEV had none;
-- the sizing query for prod is in the PR).
--
-- Atomic: one DO statement. Undo: supabase/tests/sale_edit_is_not_a_collection_undo.sql

DO $mig$
DECLARE
  v_def text;
  v_src text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);

  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname IN ('edit_sale', 'post_sale_to_ledger') AND prosrc LIKE '%app.sale_edit%') THEN
    RAISE EXCEPTION '20270225: already applied (app.sale_edit is used)';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname IN ('edit_sale', 'post_sale_to_ledger')) <> 2 THEN
    RAISE EXCEPTION '20270225: expected exactly one edit_sale and one post_sale_to_ledger';
  END IF;

  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.se_swap(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION '20270225: anchor "%" found % times', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  -- ── edit_sale: mark its own UPDATE of the bill ───────────────────────────
  v_def := pg_get_functiondef('public.edit_sale'::regproc);
  v_def := pg_temp.se_swap(v_def,
    E'  UPDATE public.sales SET items = p_items, "totalAmount" = v_total_rounded,\n',
    E'  -- sale_edit_is_not_a_collection (20270225): post_sale_to_ledger reposts, never a collection.\n'
    '  PERFORM set_config(''app.sale_edit'', ''on'', true);\n'
    '  UPDATE public.sales SET items = p_items, "totalAmount" = v_total_rounded,\n',
    'edit_sale UPDATE sales');
  v_def := pg_temp.se_swap(v_def,
    E'    discount = COALESCE(p_discount, discount)\n  WHERE id = p_id AND tenant_id = v_tenant_id;\n',
    E'    discount = COALESCE(p_discount, discount)\n  WHERE id = p_id AND tenant_id = v_tenant_id;\n'
    '  PERFORM set_config(''app.sale_edit'', '''', true);\n',
    'edit_sale UPDATE sales end');
  EXECUTE v_def;

  -- ── post_sale_to_ledger: the collection path is not for edit_sale ────────
  v_def := pg_get_functiondef('public.post_sale_to_ledger()'::regprocedure);
  v_def := pg_temp.se_swap(v_def,
    E'    IF NOT v_edited AND v_delta > 0 AND v_method <> ''CREDIT'' THEN\n',
    E'    -- sale_edit_is_not_a_collection (20270225): edit_sale''s raise is a repost.\n'
    '    IF NOT v_edited AND v_delta > 0 AND v_method <> ''CREDIT''\n'
    '       AND COALESCE(current_setting(''app.sale_edit'', true), '''') <> ''on'' THEN\n',
    'post_sale_to_ledger collection branch');
  EXECUTE v_def;

  -- ── Self-check ────────────────────────────────────────────────────────────
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.edit_sale'::regproc;
  IF position('PERFORM set_config(''app.sale_edit'', ''on'', true);' IN v_src) = 0
     OR position('PERFORM set_config(''app.sale_edit'', '''', true);' IN v_src) = 0
     OR position('''app.sale_edit'', ''on''' IN v_src) > position('UPDATE public.sales SET items' IN v_src) THEN
    RAISE EXCEPTION '20270225 self-check: edit_sale does not mark its UPDATE';
  END IF;
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.post_sale_to_ledger()'::regprocedure;
  IF position('current_setting(''app.sale_edit'', true)' IN v_src) = 0
     OR position('public.is_restoring()' IN v_src) = 0 THEN
    RAISE EXCEPTION '20270225 self-check: post_sale_to_ledger lacks the mark, or lost its restore guard';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname IN ('edit_sale', 'post_sale_to_ledger')) <> 2 THEN
    RAISE EXCEPTION '20270225 self-check: an overload appeared';
  END IF;

  DROP FUNCTION pg_temp.se_swap(text, text, text, text);
END
$mig$;
