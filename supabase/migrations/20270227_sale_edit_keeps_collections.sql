-- ==============================================================
-- 20270227  An edit of a bill cannot undo money collected later
-- ==============================================================
-- Before: post_sale_to_ledger, on an UPDATE of a bill that is a repost
-- (edit_sale, or a date / method change), deletes EVERY money row of the
-- bill -- including the 'Collection on sale' rows settle_sale_payment wrote
-- for money really collected later -- when the bill's own paid money drops
-- below those collections, or when the bill is switched to CREDIT. The
-- collected money then vanished from the cash book while it sits in the
-- till.
--
-- After (REFUSE variant): edit_sale checks first. When the bill has
-- 'Collection on sale' rows (sum C) it refuses, and writes nothing, if
--   * the edit switches the bill to CREDIT, or
--   * the edited paid amount is below C + the bill's receipt money
--     (receipt_paid: client receipts pinned to the bill; they live in
--     client_payments and are re-spread by the receipt replay, so they are
--     counted in the floor only, never deleted).
-- The refusal: RAISE ... 'PAID_BELOW_COLLECTED: This bill has Rs X
-- collected later; paid cannot go below that.' (HINT PAID_BELOW_COLLECTED,
-- SQLSTATE P0001 -> support code DB-06). When the edited TOTAL itself is
-- below that floor (paid is capped at the total, so no paid figure can meet
-- it) the sentence says so instead: 'Rs X was collected on this bill later,
-- more than the new total Rs Y. Refund the extra Rs Z first (cash refund),
-- then edit.' (same hint). The whole call rolls back: no row
-- of the bill, its lines, stock, batches, invoice or money is changed.
--
-- Unchanged: an edit that keeps paid at or above the collections (the
-- bill's own money can still go down to zero), a raise, a date / method
-- move (collections keep their own date and method, 20270225), bills with
-- no collections (any paid, CREDIT allowed as before), void / un-void,
-- settle_sale_payment, the trigger itself, GL / P&L, profit / COGS, the
-- offline-sales code. Signature unchanged (no new overload). Not a trigger,
-- so no restore guard is needed (a restore never calls edit_sale).
--
-- Order: independent of 20270223 / 20270225 / 20270226 (its anchor is the
-- write_sale_lines call, which none of them touch); file order puts it
-- after them. Atomic: one DO statement. A second apply is refused.
-- Undo: supabase/tests/sale_edit_keeps_collections_undo.sql

DO $mig$
DECLARE
  v_def text;
  v_src text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);

  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname = 'edit_sale' AND prosrc LIKE '%20270227%') THEN
    RAISE EXCEPTION '20270227: already applied';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname = 'edit_sale') <> 1 THEN
    RAISE EXCEPTION '20270227: expected exactly one edit_sale';
  END IF;

  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.kc_swap(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION '20270227: anchor "%" found % times', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_get_functiondef('public.edit_sale'::regproc);
  v_def := pg_temp.kc_swap(v_def,
    E'  PERFORM public.write_sale_lines(p_id, v_tenant_id, p_items);\n',
    E'  -- sale_edit_keeps_collections (20270227): money collected later on this\n'
    '  -- bill is real; the edit may not take paid below it or make it CREDIT.\n'
    '  DECLARE\n'
    '    v_kc_coll  NUMERIC;\n'
    '    v_kc_floor NUMERIC;\n'
    '  BEGIN\n'
    '    SELECT COALESCE(SUM(amount), 0) INTO v_kc_coll\n'
    '      FROM public.account_transactions\n'
    '     WHERE ref_type = ''SALE'' AND ref_id = p_id AND tenant_id = v_tenant_id\n'
    '       AND note = ''Collection on sale'';\n'
    '    IF v_kc_coll > 0 THEN\n'
    '      v_kc_floor := v_kc_coll + COALESCE(v_sale.receipt_paid, 0);\n'
    '      -- The edited total is below the money collected: paid is capped at\n'
    '      -- the total, so no paid figure can meet it. Refund first.\n'
    '      IF v_total_rounded < v_kc_floor THEN\n'
    '        RAISE EXCEPTION USING\n'
    '          MESSAGE = ''PAID_BELOW_COLLECTED: '' || chr(8377) || to_char(v_kc_floor, ''FM999999999990.00'')\n'
    '                    || '' was collected on this bill later, more than the new total ''\n'
    '                    || chr(8377) || to_char(v_total_rounded, ''FM999999999990.00'')\n'
    '                    || ''. Refund the extra '' || chr(8377)\n'
    '                    || to_char(v_kc_floor - v_total_rounded, ''FM999999999990.00'')\n'
    '                    || '' first (cash refund), then edit.'',\n'
    '          HINT = ''PAID_BELOW_COLLECTED'';\n'
    '      END IF;\n'
    '      IF UPPER(COALESCE(p_payment_method, ''CASH'')) = ''CREDIT'' OR v_paid < v_kc_floor THEN\n'
    '        RAISE EXCEPTION USING\n'
    '          MESSAGE = ''PAID_BELOW_COLLECTED: This bill has '' || chr(8377)\n'
    '                    || to_char(v_kc_floor, ''FM999999999990.00'')\n'
    '                    || '' collected later; paid cannot go below that''\n'
    '                    || CASE WHEN UPPER(COALESCE(p_payment_method, ''CASH'')) = ''CREDIT''\n'
    '                            THEN '' and it cannot be made a credit bill.'' ELSE ''.'' END,\n'
    '          HINT = ''PAID_BELOW_COLLECTED'';\n'
    '      END IF;\n'
    '    END IF;\n'
    '  END;\n'
    '\n'
    '  PERFORM public.write_sale_lines(p_id, v_tenant_id, p_items);\n',
    'edit_sale write_sale_lines');
  EXECUTE v_def;

  -- ── Self-check ────────────────────────────────────────────────────────────
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.edit_sale'::regproc;
  IF position('PAID_BELOW_COLLECTED' IN v_src) = 0
     OR position('PAID_BELOW_COLLECTED' IN v_src) > position('PERFORM public.write_sale_lines' IN v_src)
     OR position('PAID_BELOW_COLLECTED' IN v_src) > position('UPDATE public.sales SET items' IN v_src) THEN
    RAISE EXCEPTION '20270227 self-check: the check is not before the bill''s UPDATE';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname = 'edit_sale') <> 1 THEN
    RAISE EXCEPTION '20270227 self-check: an overload appeared';
  END IF;

  DROP FUNCTION pg_temp.kc_swap(text, text, text, text);
END
$mig$;
