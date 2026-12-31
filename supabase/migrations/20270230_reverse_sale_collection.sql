-- ==============================================================
-- 20270230  Reverse a wrong later collection (never a delete)
-- ==============================================================
-- Since 20270227 / 20270228 / 20270229 a later collection cannot be taken
-- off a bill by an edit, an un-void or a plain UPDATE. A cashier who
-- recorded 600 instead of 60 had no way back but deleting the bill.
--
-- New: reverse_sale_collection(p_sale_id, p_collection_id, p_amount,
-- p_reason, p_op_id) -> jsonb. Owner / admin / Sales-edit login only
-- (can_refund). Writes a reversing cash-book OUT row ('Collection
-- reversed', same account and method, dated today, reverses_id = the
-- collection), lowers the bill's paid by that amount under the mark
-- app.collection_reverse (post_sale_to_ledger then reposts nothing and
-- 20270229 does not refuse), status follows paid, one audit_log line.
-- Full or partial; never more than the collection's unreversed amount;
-- resend-safe by p_op_id; refused on a voided / deleted bill; only
-- 'Collection on sale' rows (client receipts are not reversible here).
-- GL: gl_post_sale_receipt_row already posts an OUT sale row as
-- Dr receivable / Cr cash ('Sale refund'). P&L untouched (revenue and cost
-- are the sale's journal, not its receipts).
--
-- Also, so the reversal counts everywhere a collection counts:
--   * account_transactions.reverses_id text NULL (+ partial index). Nullable:
--     restore of older files keeps working; no FK, so restore order does
--     not matter. Backups export it (SELECT *).
--   * post_sale_to_ledger: collections are net of reversals; a repost keeps
--     reversal rows; a fully reversed pair is never deleted by a later
--     switch to CREDIT; the mark returns before anything is reposted.
--   * edit_sale / unvoid_sale floors (20270227 / 20270228) net of
--     reversals; edit_sale's refund-first sentence now names this action.
--   * audit_sale_ledger (the nightly audit) sums OUT sale rows as negative.
--   * edit_sale's sentence asks to reverse at most what the collections
--     hold; any rest is client receipt money and is named as such.
-- Same op id on another bill: OP_ID_REUSED. NaN / Infinity: REVERSE_AMOUNT.
-- A deleted account: the reversal goes to the shop's account for that
-- method, as a cash refund routes it.
-- No trigger added. Restore: post_sale_to_ledger's restore guard is
-- unchanged and first.
-- Needs 20270225, 20270227, 20270228, 20270229 (refused without them).
-- Atomic: one DO statement. A second apply is refused.
-- Undo: supabase/tests/reverse_sale_collection_undo.sql

DO $mig$
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);

  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname = 'reverse_sale_collection') THEN
    RAISE EXCEPTION '20270230: already applied';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = 'public.post_sale_to_ledger()'::regprocedure AND prosrc LIKE '%20270229%')
     OR NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = 'public.edit_sale'::regproc AND prosrc LIKE '%20270227%')
     OR NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = 'public.unvoid_sale'::regproc AND prosrc LIKE '%20270228%') THEN
    RAISE EXCEPTION '20270230: needs 20270227, 20270228 and 20270229 applied first';
  END IF;
END
$mig$;

DO $mig$
DECLARE
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);

  ALTER TABLE public.account_transactions ADD COLUMN reverses_id text;
  COMMENT ON COLUMN public.account_transactions.reverses_id IS
    'reverse_sale_collection (20270230): the collection row this OUT row reverses.';
  CREATE INDEX account_transactions_reverses_idx ON public.account_transactions (tenant_id, reverses_id)
    WHERE reverses_id IS NOT NULL;

  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.rc_swap(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION '20270230: anchor "%" found % times', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_get_functiondef('public.post_sale_to_ledger()'::regprocedure);
  v_def := pg_temp.rc_swap(v_def,
    E'    IF NEW.deleted_at IS NOT NULL THEN\n      DELETE FROM account_transactions\n       WHERE ref_type=''SALE'' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id;\n      RETURN NEW;\n    END IF;\n',
    E'    IF NEW.deleted_at IS NOT NULL THEN\n      DELETE FROM account_transactions\n       WHERE ref_type=''SALE'' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id;\n      RETURN NEW;\n    END IF;\n\n    -- reverse_sale_collection (20270230) wrote its own reversal row; nothing to repost.\n    IF COALESCE(current_setting(''app.collection_reverse'', true), '''') = ''on'' THEN\n      RETURN NEW;\n    END IF;\n',
    'mark');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.post_sale_to_ledger()'::regprocedure);
  v_def := pg_temp.rc_swap(v_def,
    E'    SELECT COALESCE(SUM(amount), 0) INTO v_coll_sum\n      FROM account_transactions\n     WHERE ref_type=''SALE'' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id\n       AND note = ''Collection on sale'';\n',
    E'    -- 20270230: collections less their reversals.\n    SELECT COALESCE(SUM(CASE WHEN note = ''Collection reversed'' THEN -amount ELSE amount END), 0) INTO v_coll_sum\n      FROM account_transactions\n     WHERE ref_type=''SALE'' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id\n       AND note IN (''Collection on sale'', ''Collection reversed'');\n',
    'net collections');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.post_sale_to_ledger()'::regprocedure);
  v_def := pg_temp.rc_swap(v_def,
    E'    IF v_method = ''CREDIT'' OR v_amount < v_coll_sum THEN\n      DELETE FROM account_transactions\n       WHERE ref_type=''SALE'' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id;\n    ELSE\n',
    E'    IF v_method = ''CREDIT'' OR v_amount < v_coll_sum THEN\n      DELETE FROM account_transactions\n       WHERE ref_type=''SALE'' AND ref_id=NEW.id AND tenant_id=NEW.tenant_id\n         -- 20270230: a fully reversed collection and its reversal stay.\n         AND (v_coll_sum > 0 OR note IS NULL OR note NOT IN (''Collection on sale'', ''Collection reversed''));\n    ELSE\n',
    'delete-all keeps pairs');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.post_sale_to_ledger()'::regprocedure);
  v_def := pg_temp.rc_swap(v_def,
    E'         AND note IS DISTINCT FROM ''Collection on sale'';\n',
    E'         AND note IS DISTINCT FROM ''Collection on sale''\n         AND note IS DISTINCT FROM ''Collection reversed'';  -- 20270230\n',
    'repost keeps reversals');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.edit_sale'::regproc);
  v_def := pg_temp.rc_swap(v_def,
    E'    SELECT COALESCE(SUM(amount), 0) INTO v_kc_coll\n      FROM public.account_transactions\n     WHERE ref_type = ''SALE'' AND ref_id = p_id AND tenant_id = v_tenant_id\n       AND note = ''Collection on sale'';\n',
    E'    SELECT COALESCE(SUM(CASE WHEN note = ''Collection reversed'' THEN -amount ELSE amount END), 0) INTO v_kc_coll  -- 20270230\n      FROM public.account_transactions\n     WHERE ref_type = ''SALE'' AND ref_id = p_id AND tenant_id = v_tenant_id\n       AND note IN (''Collection on sale'', ''Collection reversed'');\n',
    'edit net collections');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.edit_sale'::regproc);
  v_def := pg_temp.rc_swap(v_def,
    E'                    || ''. Refund the extra '' || chr(8377)\n                    || to_char(v_kc_floor - v_total_rounded, ''FM999999999990.00'')\n                    || '' first (cash refund), then edit.'',\n',
    E'                    -- 20270230: only the collections can be reversed here; receipts are the rest.\n                    || ''. Reverse '' || chr(8377)\n                    || to_char(LEAST(v_kc_floor - v_total_rounded, v_kc_coll), ''FM999999999990.00'')\n                    || '' of that collection first (Reverse collection on this bill)''\n                    || CASE WHEN v_kc_floor - v_total_rounded > v_kc_coll\n                            THEN '' and take '' || chr(8377)\n                                 || to_char(v_kc_floor - v_total_rounded - v_kc_coll, ''FM999999999990.00'')\n                                 || '' of client receipt money off this bill (change the receipt)''\n                            ELSE '''' END\n                    || '', then edit.'',\n',
    'edit wording');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.unvoid_sale'::regproc);
  v_def := pg_temp.rc_swap(v_def,
    E'  SELECT COALESCE(SUM(amount), 0) INTO v_uv_coll\n    FROM public.account_transactions\n   WHERE ref_type = ''SALE'' AND ref_id = p_id AND tenant_id = v_sale.tenant_id\n     AND note = ''Collection on sale'';\n',
    E'  SELECT COALESCE(SUM(CASE WHEN note = ''Collection reversed'' THEN -amount ELSE amount END), 0) INTO v_uv_coll  -- 20270230\n    FROM public.account_transactions\n   WHERE ref_type = ''SALE'' AND ref_id = p_id AND tenant_id = v_sale.tenant_id\n     AND note IN (''Collection on sale'', ''Collection reversed'');\n',
    'unvoid net collections');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.audit_sale_ledger'::regproc);
  v_def := pg_temp.rc_swap(v_def,
    E'    SELECT SUM(amount) posted, COUNT(*)::int rows\n',
    E'    SELECT SUM(CASE WHEN upper(COALESCE(at.direction, ''IN'')) = ''OUT'' THEN -amount ELSE amount END) posted, COUNT(*)::int rows  -- 20270230\n',
    'audit signed');
  EXECUTE v_def;

  EXECUTE E'\nCREATE FUNCTION public.reverse_sale_collection(\n  p_sale_id text, p_collection_id text, p_amount numeric, p_reason text, p_op_id text)\nRETURNS jsonb\nLANGUAGE plpgsql SECURITY DEFINER SET search_path = public\nAS $fn$\n-- reverse_sale_collection (20270230)\n-- Undo money wrongly recorded as collected later on a bill (a ''Collection on\n-- sale'' row from settle_sale_payment), in full or in part. Nothing is\n-- deleted: a reversing OUT row (note ''Collection reversed'', reverses_id = the\n-- collection) is written on the same account and method, dated today; the\n-- bill''s paid goes down by the same amount and its status follows. The GL\n-- posts the OUT row as Dr receivable / Cr cash (gl_post_sale_receipt_row);\n-- the invoice and the client balance follow the bill through their triggers.\nDECLARE\n  v_sale   record;\n  v_row    record;\n  v_reason text := NULLIF(btrim(COALESCE(p_reason, '''')), '''');\n  v_rev_id text;\n  v_today  date := (now() AT TIME ZONE ''Asia/Kolkata'')::date;\n  v_done   numeric;\n  v_left   numeric;\n  v_amt    numeric;\n  v_total  numeric;\n  v_paid   numeric;\n  v_status text;\n  v_n      int;\n  v_acc    record;\n  v_acc_id text;\n  v_want   text;\nBEGIN\n  IF COALESCE(btrim(p_sale_id), '''') = '''' OR COALESCE(btrim(p_op_id), '''') = '''' THEN\n    RAISE EXCEPTION ''A reversal needs the bill and an operation id.'' USING ERRCODE = ''22023'';\n  END IF;\n  IF v_reason IS NULL THEN\n    RAISE EXCEPTION USING MESSAGE = ''Say why this collection is being reversed.'',\n      HINT = ''REVERSE_REASON_REQUIRED'', ERRCODE = ''22023'';\n  END IF;\n\n  SELECT * INTO v_sale FROM public.sales WHERE id = p_sale_id FOR UPDATE;\n  IF NOT FOUND THEN RAISE EXCEPTION ''Sale % not found'', p_sale_id; END IF;\n  IF NOT (COALESCE(public.is_global_admin(), false)\n          OR COALESCE(v_sale.tenant_id = public.current_tenant_id(), false)) THEN\n    RAISE EXCEPTION ''Access denied'' USING ERRCODE = ''42501'';\n  END IF;\n  -- Owner, platform admin, or a login with Sales edit rights: the same test\n  -- as a cash refund (can_refund). A cashier (STAFF / SALES) cannot.\n  IF COALESCE(auth.role(), '''') IN (''anon'', ''authenticated'') AND NOT public.can_refund() THEN\n    RAISE EXCEPTION USING\n      MESSAGE = ''Only the shop owner or a login with Sales edit rights can reverse a collection.'',\n      HINT = ''COLLECTION_REVERSE_NOT_ALLOWED'', ERRCODE = ''42501'';\n  END IF;\n\n  -- One op id per reversal the person made: a resend writes nothing and\n  -- answers with what the first call wrote.\n  v_rev_id := ''ATX-REV-'' || substr(md5(v_sale.tenant_id::text || '':'' || p_op_id), 1, 16);\n  INSERT INTO public.processed_ops (fn, op_id, tenant_id)\n  VALUES (''reverse_sale_collection'', v_sale.tenant_id::text || '':'' || p_op_id, v_sale.tenant_id)\n  ON CONFLICT DO NOTHING;\n  IF NOT FOUND THEN\n    SELECT * INTO v_row FROM public.account_transactions WHERE id = v_rev_id AND tenant_id = v_sale.tenant_id;\n    -- The id was used for another bill: refuse, never answer with its result.\n    IF v_row.id IS NULL OR v_row.ref_id IS DISTINCT FROM p_sale_id THEN\n      RAISE EXCEPTION USING\n        MESSAGE = ''This operation id was already used for another action. Send a new one.'',\n        HINT = ''OP_ID_REUSED'', ERRCODE = ''22023'';\n    END IF;\n    RETURN jsonb_build_object(\n      ''reversal_id'', CASE WHEN v_row.id IS NOT NULL THEN v_rev_id END,\n      ''sale_id'', p_sale_id, ''collection_id'', v_row.reverses_id,\n      ''reversed'', COALESCE(v_row.amount, 0),\n      ''paid_amount'', ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2),\n      ''status'', v_sale."paymentStatus", ''duplicate'', true);\n  END IF;\n\n  IF v_sale.deleted_at IS NOT NULL OR v_sale.voided_at IS NOT NULL THEN\n    RAISE EXCEPTION USING\n      MESSAGE = ''This bill is voided or deleted, so there is no collection to reverse on it.'',\n      HINT = ''BILL_NOT_LIVE'';\n  END IF;\n\n  IF p_collection_id IS NULL THEN\n    SELECT count(*) INTO v_n\n      FROM public.account_transactions c\n     WHERE c.tenant_id = v_sale.tenant_id AND c.ref_type = ''SALE'' AND c.ref_id = p_sale_id\n       AND c.note = ''Collection on sale'' AND upper(c.direction) = ''IN''\n       AND c.amount > COALESCE((SELECT SUM(r.amount) FROM public.account_transactions r\n                                 WHERE r.tenant_id = c.tenant_id AND r.reverses_id = c.id), 0);\n    IF v_n <> 1 THEN\n      RAISE EXCEPTION USING\n        MESSAGE = CASE WHEN v_n = 0 THEN ''This bill has no collection left to reverse.''\n                       ELSE ''This bill has more than one collection. Choose which one to reverse.'' END,\n        HINT = CASE WHEN v_n = 0 THEN ''NOTHING_TO_REVERSE'' ELSE ''COLLECTION_REQUIRED'' END;\n    END IF;\n    SELECT c.id INTO p_collection_id\n      FROM public.account_transactions c\n     WHERE c.tenant_id = v_sale.tenant_id AND c.ref_type = ''SALE'' AND c.ref_id = p_sale_id\n       AND c.note = ''Collection on sale'' AND upper(c.direction) = ''IN''\n       AND c.amount > COALESCE((SELECT SUM(r.amount) FROM public.account_transactions r\n                                 WHERE r.tenant_id = c.tenant_id AND r.reverses_id = c.id), 0);\n  END IF;\n\n  SELECT * INTO v_row FROM public.account_transactions\n   WHERE id = p_collection_id AND tenant_id = v_sale.tenant_id\n     AND ref_type = ''SALE'' AND ref_id = p_sale_id\n     AND note = ''Collection on sale'' AND upper(direction) = ''IN''\n   FOR UPDATE;\n  IF NOT FOUND THEN\n    RAISE EXCEPTION USING\n      MESSAGE = ''That is not money collected later on this bill. Only a later collection can be reversed here; a client receipt is changed on the receipt.'',\n      HINT = ''NOT_A_COLLECTION'';\n  END IF;\n\n  SELECT COALESCE(SUM(amount), 0) INTO v_done\n    FROM public.account_transactions WHERE tenant_id = v_sale.tenant_id AND reverses_id = v_row.id;\n  v_left := ROUND(v_row.amount - v_done, 2);\n  IF v_left <= 0 THEN\n    RAISE EXCEPTION USING MESSAGE = ''This collection has already been reversed in full.'',\n      HINT = ''NOTHING_TO_REVERSE'';\n  END IF;\n  -- NaN and Infinity fail both tests (NaN sorts above every number).\n  IF p_amount IS NOT NULL AND NOT (p_amount > 0 AND p_amount < 1000000000000) THEN\n    RAISE EXCEPTION USING MESSAGE = ''The amount to reverse must be more than zero.'',\n      HINT = ''REVERSE_AMOUNT'', ERRCODE = ''22023'';\n  END IF;\n  v_amt  := ROUND(COALESCE(p_amount, v_left), 2);\n  IF v_amt <= 0 THEN\n    RAISE EXCEPTION USING MESSAGE = ''The amount to reverse must be more than zero.'',\n      HINT = ''REVERSE_AMOUNT'', ERRCODE = ''22023'';\n  END IF;\n  IF v_amt > v_left THEN\n    RAISE EXCEPTION USING\n      MESSAGE = ''Only '' || chr(8377) || to_char(v_left, ''FM999999999990.00'')\n                || '' of this collection is left to reverse.'',\n      HINT = ''REVERSE_MORE_THAN_LEFT'';\n  END IF;\n\n  -- The collection''s account, while it exists; if it was deleted, the\n  -- shop''s account for that method, as a cash refund routes\n  -- (post_client_refund_to_ledger).\n  SELECT * INTO v_acc FROM public.accounts\n   WHERE id = v_row.account_id AND tenant_id = v_sale.tenant_id AND deleted_at IS NULL;\n  IF NOT FOUND THEN\n    v_want := CASE upper(COALESCE(v_row.mode, ''CASH'')) WHEN ''CASH'' THEN ''CASH'' WHEN ''UPI'' THEN ''UPI'' ELSE ''BANK'' END;\n    SELECT * INTO v_acc FROM public.accounts\n     WHERE tenant_id = v_sale.tenant_id AND deleted_at IS NULL AND type = v_want\n     ORDER BY is_default DESC, created_at ASC LIMIT 1;\n    IF NOT FOUND THEN\n      SELECT * INTO v_acc FROM public.accounts\n       WHERE tenant_id = v_sale.tenant_id AND deleted_at IS NULL AND type <> ''LOAN''\n       ORDER BY is_default DESC, created_at ASC LIMIT 1;\n      IF NOT FOUND THEN\n        SELECT * INTO v_acc FROM public.ledger_account_provision(v_sale.tenant_id, v_want, ''reverse_sale_collection'');\n      END IF;\n    END IF;\n    v_acc_id := COALESCE(v_acc.linked_bank_account_id, v_acc.id);\n  ELSE\n    v_acc_id := v_acc.id;\n  END IF;\n\n  INSERT INTO public.account_transactions\n    (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note, location_id, reverses_id)\n  VALUES (v_rev_id, v_sale.tenant_id, v_acc_id, v_today, ''OUT'', v_amt, v_row.mode,\n          ''SALE'', p_sale_id, ''Collection reversed'', v_row.location_id, v_row.id);\n\n  v_total  := ROUND(COALESCE(v_sale."totalAmount", 0)::numeric, 2);\n  v_paid   := ROUND(GREATEST(0, COALESCE(v_sale."paidAmount", 0)::numeric - v_amt), 2);\n  v_status := CASE WHEN v_paid >= v_total THEN ''PAID'' WHEN v_paid > 0 THEN ''PARTIAL'' ELSE ''UNPAID'' END;\n\n  PERFORM set_config(''app.collection_reverse'', ''on'', true);\n  UPDATE public.sales SET "paidAmount" = v_paid, "paymentStatus" = v_status\n   WHERE id = p_sale_id AND tenant_id = v_sale.tenant_id;\n  PERFORM set_config(''app.collection_reverse'', '''', true);\n\n  INSERT INTO public.audit_log (tenant_id, actor_id, actor_email, action, entity_type, entity_id, summary, metadata)\n  SELECT v_sale.tenant_id, au.id, au.email, ''COLLECTION_REVERSED'', ''sale'', p_sale_id,\n          ''Reversed '' || chr(8377) || to_char(v_amt, ''FM999999999990.00'') || '' of a later collection: '' || v_reason,\n          jsonb_build_object(''reversal_id'', v_rev_id, ''collection_id'', v_row.id, ''amount'', v_amt,\n                             ''reason'', v_reason, ''op_id'', p_op_id, ''paid_before'', v_sale."paidAmount",\n                             ''paid_after'', v_paid, ''actor'', auth.uid())\n    FROM (SELECT 1) one LEFT JOIN auth.users au ON au.id = auth.uid();\n\n  RETURN jsonb_build_object(\n    ''reversal_id'', v_rev_id, ''sale_id'', p_sale_id, ''collection_id'', v_row.id,\n    ''reversed'', v_amt, ''left_on_collection'', v_left - v_amt,\n    ''paid_amount'', v_paid, ''status'', v_status, ''duplicate'', false);\nEND\n$fn$;\n';
  REVOKE ALL ON FUNCTION public.reverse_sale_collection(text, text, numeric, text, text) FROM PUBLIC, anon;
  GRANT EXECUTE ON FUNCTION public.reverse_sale_collection(text, text, numeric, text, text) TO authenticated, service_role;

  DROP FUNCTION pg_temp.rc_swap(text, text, text, text);
END
$mig$;
