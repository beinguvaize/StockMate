-- ==============================================================
-- 20270232  void_sale and till_void_sale lock the bill they read
-- ==============================================================
-- Both read the bill without a row lock, so a void racing an edit, an
-- un-void, a collection or another void could act on a stale copy (stock
-- put back twice, a status from before the other write). Each read now
-- takes FOR UPDATE, and the bill's customer before it. Nothing else changes:
-- same checks, same writes, same results for a single call. till_void_sale
-- already held its advisory lock and then calls void_sale, which locks the
-- same row again (same transaction: no wait).
--
-- Why the customer first (24 Dec 2026): since 20270274 a void, an un-void, a
-- delete and an undone return take the customer (an advisory lock, the key
-- of 20270233 and 20270237) and then the bill. With the bill first here, a
-- delete and a void of one bill at once locked each other out again. The two
-- lines 20270237 looks for are as they were.
-- Atomic; a second apply is refused.
-- Undo: supabase/tests/void_sale_row_lock_undo.sql

DO $mig$
DECLARE
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname IN ('void_sale', 'till_void_sale') AND prosrc LIKE '%20270232%') THEN
    RAISE EXCEPTION '20270232: already applied';
  END IF;

  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.sw_20270232(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION '20270232: anchor "%" found % times', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_get_functiondef('public.void_sale'::regproc);
  v_def := pg_temp.sw_20270232(v_def,
    E'  SELECT * INTO v_sale FROM public.sales WHERE id = p_id;\n',
    E'  -- The bill''s customer before the bill (20270232), as void_sale takes them since 20270274.\n  PERFORM pg_advisory_xact_lock(hashtextextended(''client:'' || s.tenant_id || '':'' || s."shopId", 0))\n     FROM public.sales s WHERE s.id = p_id;\n  SELECT * INTO v_sale FROM public.sales WHERE id = p_id FOR UPDATE;  -- void_sale_row_lock (20270232)\n',
    'void_sale read');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.till_void_sale'::regproc);
  v_def := pg_temp.sw_20270232(v_def,
    E'  SELECT id, bill_no, voided_at INTO v_sale FROM public.sales WHERE id = p_sale_id AND tenant_id = v_tenant;\n',
    E'  -- The bill''s customer before the bill (20270232), as void_sale takes them since 20270274.\n  PERFORM pg_advisory_xact_lock(hashtextextended(''client:'' || s.tenant_id || '':'' || s."shopId", 0))\n     FROM public.sales s WHERE s.id = p_sale_id AND s.tenant_id = v_tenant;\n  SELECT id, bill_no, voided_at INTO v_sale FROM public.sales WHERE id = p_sale_id AND tenant_id = v_tenant\n   FOR UPDATE;  -- void_sale_row_lock (20270232)\n',
    'till_void_sale read');
  EXECUTE v_def;

  DROP FUNCTION pg_temp.sw_20270232(text, text, text, text);

  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname IN ('void_sale', 'till_void_sale') AND prosrc LIKE '%20270232%') <> 2 THEN
    RAISE EXCEPTION '20270232: self-check failed';
  END IF;
END
$mig$;
