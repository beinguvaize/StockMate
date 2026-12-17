-- ==============================================================
-- 20270228  Un-void: lock the bill, keep later collections, honest status
-- ==============================================================
-- unvoid_sale(p_id, p_paid_amount, p_user_id) had four faults:
--   a  it read the bill with no row lock, so a payment or an edit of the same
--      bill could run between its read and its write;
--   b  a p_paid_amount below the bill's genuine later collections ('Collection
--      on sale' rows from settle_sale_payment) made post_sale_to_ledger delete
--      them (the same hole 20270227 closed for edit_sale);
--   c  it always wrote paymentStatus 'PAID', whatever the paid amount: PAID
--      with 0 paid, PAID at 600 of 1000;
--   d  a raise of paid (p_paid_amount NULL = the bill total, or the phone's
--      UPI retry sending the total on a bill voided with 0 paid) was booked by
--      post_sale_to_ledger as a 'Collection on sale' on the bill's date, not
--      as the bill's own money.
--
-- After:
--   a  SELECT ... FOR UPDATE.
--   b  with collections C > 0, refused (writes nothing) when the new paid is
--      below C + receipt_paid, or the bill is CREDIT: PAID_BELOW_COLLECTED,
--      the 20270227 sentence and hint.
--   c  paid = p_paid_amount (NULL = the total), kept within 0 .. total, and
--      the status follows it as edit_sale sets it: PAID at or above the total,
--      PARTIAL above 0, UNPAID at 0.
--   d  its UPDATEs carry the app.sale_edit mark (20270225), so the trigger
--      reposts the bill's own money on the bill's date and method; real
--      collections stay on their own date and method.
-- Old phone builds send p_paid_amount = the bill's grand total: unchanged
-- result (PAID, paid = total), now booked as the bill's own money.
--
-- Not touched: stock, batches, cost, returns handling, the access check,
-- void_sale, GL / P&L, profit / COGS, offline-sales code. Signature
-- unchanged (no new overload). Not a trigger: no restore guard needed.
-- Needs 20270225 (the mark in post_sale_to_ledger): refused without it.
-- Independent of 20270223 and 20270227 (other functions).
-- Atomic: one DO statement. A second apply is refused.
-- Undo: supabase/tests/unvoid_sale_money_undo.sql

DO $mig$
DECLARE
  v_def text;
  v_src text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);

  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname = 'unvoid_sale' AND prosrc LIKE '%20270228%') THEN
    RAISE EXCEPTION '20270228: already applied';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname = 'unvoid_sale') <> 1 THEN
    RAISE EXCEPTION '20270228: expected exactly one unvoid_sale';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = 'public.post_sale_to_ledger()'::regprocedure
                  AND prosrc LIKE '%app.sale_edit%') THEN
    RAISE EXCEPTION '20270228: needs 20270225 (post_sale_to_ledger does not read app.sale_edit)';
  END IF;

  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.uv_swap(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION '20270228: anchor "%" found % times', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_get_functiondef('public.unvoid_sale'::regproc);

  -- variables
  v_def := pg_temp.uv_swap(v_def,
    E'  v_back       numeric;\nBEGIN\n',
    E'  v_back       numeric;\n'
    '  -- unvoid_sale_money (20270228)\n'
    '  v_uv_total   numeric;\n'
    '  v_uv_paid    numeric;\n'
    '  v_uv_status  text;\n'
    '  v_uv_coll    numeric;\n'
    '  v_uv_floor   numeric;\n'
    'BEGIN\n',
    'declare');

  -- a: lock the bill
  v_def := pg_temp.uv_swap(v_def,
    E'  SELECT * INTO v_sale FROM public.sales WHERE id = p_id;\n',
    E'  SELECT * INTO v_sale FROM public.sales WHERE id = p_id FOR UPDATE;  -- 20270228\n',
    'select bill');

  -- b + c: paid, status, and the collections check, before anything is written
  v_def := pg_temp.uv_swap(v_def,
    E'    RAISE EXCEPTION ''Access denied'';\n  END IF;\n',
    E'    RAISE EXCEPTION ''Access denied'';\n  END IF;\n'
    '\n'
    '  -- unvoid_sale_money (20270228): paid within 0 .. total (NULL = the total),\n'
    '  -- the status follows it as edit_sale sets it, and money collected later\n'
    '  -- on this bill is never taken below.\n'
    '  v_uv_total := ROUND(COALESCE(v_sale."totalAmount", 0)::numeric, 2);\n'
    '  v_uv_paid  := LEAST(GREATEST(0, ROUND(COALESCE(p_paid_amount, v_sale."totalAmount", 0)::numeric, 2)), v_uv_total);\n'
    '  v_uv_status := CASE WHEN v_uv_paid >= v_uv_total THEN ''PAID''\n'
    '                      WHEN v_uv_paid > 0 THEN ''PARTIAL'' ELSE ''UNPAID'' END;\n'
    '  SELECT COALESCE(SUM(amount), 0) INTO v_uv_coll\n'
    '    FROM public.account_transactions\n'
    '   WHERE ref_type = ''SALE'' AND ref_id = p_id AND tenant_id = v_sale.tenant_id\n'
    '     AND note = ''Collection on sale'';\n'
    '  IF v_uv_coll > 0 THEN\n'
    '    v_uv_floor := v_uv_coll + COALESCE(v_sale.receipt_paid, 0);\n'
    '    IF UPPER(COALESCE(v_sale."paymentMethod", ''CASH'')) = ''CREDIT'' OR v_uv_paid < v_uv_floor THEN\n'
    '      RAISE EXCEPTION USING\n'
    '        MESSAGE = ''PAID_BELOW_COLLECTED: This bill has '' || chr(8377)\n'
    '                  || to_char(v_uv_floor, ''FM999999999990.00'')\n'
    '                  || '' collected later; paid cannot go below that.'',\n'
    '        HINT = ''PAID_BELOW_COLLECTED'';\n'
    '    END IF;\n'
    '  END IF;\n',
    'access check');

  -- c + d: the bill that was never voided
  v_def := pg_temp.uv_swap(v_def,
    E'    UPDATE public.sales\n'
    '       SET "paymentStatus" = ''PAID'',\n'
    '           "paidAmount"    = COALESCE(p_paid_amount, v_sale."totalAmount")\n'
    '     WHERE id = p_id;\n'
    '    RETURN;\n',
    E'    PERFORM set_config(''app.sale_edit'', ''on'', true);  -- 20270228: the bill''s own money\n'
    '    UPDATE public.sales\n'
    '       SET "paymentStatus" = v_uv_status,\n'
    '           "paidAmount"    = v_uv_paid\n'
    '     WHERE id = p_id;\n'
    '    PERFORM set_config(''app.sale_edit'', '''', true);\n'
    '    RETURN;\n',
    'live bill update');

  -- c + d: the voided bill
  v_def := pg_temp.uv_swap(v_def,
    E'  UPDATE public.sales\n     SET voided_at      = NULL,\n',
    E'  PERFORM set_config(''app.sale_edit'', ''on'', true);  -- 20270228: the bill''s own money\n'
    '  UPDATE public.sales\n     SET voided_at      = NULL,\n',
    'voided bill update');
  v_def := pg_temp.uv_swap(v_def,
    E'         "paymentStatus" = ''PAID'',\n'
    '         "paidAmount"    = COALESCE(p_paid_amount, "totalAmount"),\n',
    E'         "paymentStatus" = v_uv_status,  -- 20270228\n'
    '         "paidAmount"    = v_uv_paid,\n',
    'voided bill paid');
  v_def := pg_temp.uv_swap(v_def,
    E'   WHERE id = p_id;\nEND;\n',
    E'   WHERE id = p_id;\n  PERFORM set_config(''app.sale_edit'', '''', true);\nEND;\n',
    'voided bill update end');

  EXECUTE v_def;

  -- ── Self-check ────────────────────────────────────────────────────────────
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.unvoid_sale'::regproc;
  IF position('FOR UPDATE;  -- 20270228' IN v_src) = 0
     OR position('PAID_BELOW_COLLECTED' IN v_src) = 0
     OR position('PAID_BELOW_COLLECTED' IN v_src) > position('UPDATE public.sales' IN v_src)
     OR position('''PAID'',' IN v_src) > 0
     OR (length(v_src) - length(replace(v_src, 'set_config(''app.sale_edit'', ''on'', true)', ''))) / length('set_config(''app.sale_edit'', ''on'', true)') <> 2
     OR (length(v_src) - length(replace(v_src, 'set_config(''app.sale_edit'', '''', true)', ''))) / length('set_config(''app.sale_edit'', '''', true)') <> 2 THEN
    RAISE EXCEPTION '20270228 self-check failed';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname = 'unvoid_sale') <> 1 THEN
    RAISE EXCEPTION '20270228 self-check: an overload appeared';
  END IF;

  DROP FUNCTION pg_temp.uv_swap(text, text, text, text);
END
$mig$;
