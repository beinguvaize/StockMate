-- ==============================================================
-- 20270229  The cash book never drops money collected later
-- ==============================================================
-- Before: post_sale_to_ledger, on an UPDATE of a bill that reposts it,
-- deletes EVERY money row of the bill -- including the 'Collection on sale'
-- rows settle_sale_payment wrote for money really collected later -- when
-- the bill's own paid money falls below those collections or the bill
-- becomes CREDIT. edit_sale (20270227) and unvoid_sale (20270228) now refuse
-- that first; a plain UPDATE of sales (any login of the shop may write it
-- under RLS policy tenant_update) still went through and deleted them.
--
-- After: in that branch, when the bill has 'Collection on sale' rows, the
-- UPDATE is refused instead:
--   PAID_BELOW_COLLECTED: This bill has Rs X collected later; paid cannot
--   go below that.   (HINT PAID_BELOW_COLLECTED, SQLSTATE P0001; X =
--   collections + the bill's receipt money, as in 20270227 / 20270228)
-- and nothing is written (the whole statement rolls back).
--
-- Stands aside, exactly as today:
--   * restore (is_restoring(), the first line of the trigger, unchanged);
--   * the receipt replay (app.fifo_replay = 'on'): it never changes a bill's
--     own money, but its writes are never refused here;
--   * deleting a bill (deleted_at set: its rows go, earlier branch);
--   * void / un-void with paid unchanged (no repost at all);
--   * a bill with no collections (deleted and reposted as before).
-- edit_sale and unvoid_sale check before their UPDATE, so their own
-- sentences (refund-first etc.) still come first.
--
-- Not touched: every other branch of the trigger, GL / P&L, profit / COGS,
-- the offline-sales code. Still a trigger function with its restore guard.
-- Order: independent of 20270223 / 20270225 / 20270227 / 20270228 (its
-- anchor is the delete-all branch, which none of them change); file order
-- puts it last. Atomic: one DO statement. A second apply is refused.
-- Undo: supabase/tests/ledger_keeps_collections_undo.sql

DO $mig$
DECLARE
  v_def text;
  v_src text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);

  IF EXISTS (SELECT 1 FROM pg_proc WHERE oid = 'public.post_sale_to_ledger()'::regprocedure
              AND prosrc LIKE '%20270229%') THEN
    RAISE EXCEPTION '20270229: already applied';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname = 'post_sale_to_ledger') <> 1 THEN
    RAISE EXCEPTION '20270229: expected exactly one post_sale_to_ledger';
  END IF;

  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.lk_swap(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION '20270229: anchor "%" found % times', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_get_functiondef('public.post_sale_to_ledger()'::regprocedure);
  v_def := pg_temp.lk_swap(v_def,
    E'    IF v_method = ''CREDIT'' OR v_amount < v_coll_sum THEN\n'
    '      DELETE FROM account_transactions\n'
    '       WHERE ref_type=''SALE'' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id;\n',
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
    '\n'
    '    IF v_method = ''CREDIT'' OR v_amount < v_coll_sum THEN\n'
    '      DELETE FROM account_transactions\n'
    '       WHERE ref_type=''SALE'' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id;\n',
    'delete-all branch');
  EXECUTE v_def;

  -- ── Self-check ────────────────────────────────────────────────────────────
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.post_sale_to_ledger()'::regprocedure;
  IF position('PAID_BELOW_COLLECTED' IN v_src) = 0
     OR position('public.is_restoring()' IN v_src) = 0
     OR position('public.is_restoring()' IN v_src) > position('PAID_BELOW_COLLECTED' IN v_src)
     OR position('NEW.deleted_at IS NOT NULL' IN v_src) > position('PAID_BELOW_COLLECTED' IN v_src) THEN
    RAISE EXCEPTION '20270229 self-check: restore / delete must stand aside before the refusal';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname = 'post_sale_to_ledger') <> 1 THEN
    RAISE EXCEPTION '20270229 self-check: an overload appeared';
  END IF;

  DROP FUNCTION pg_temp.lk_swap(text, text, text, text);
END
$mig$;
