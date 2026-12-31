-- ==============================================================
-- 20270233  receipt_money_respreads
--
-- edit_sale's floor (20270227 / 20270230) counted a bill's client receipt
-- money only while a later collection was also on the bill, and its sentence
-- asked to "take receipt money off this bill (change the receipt)", a step
-- nothing enforced: once the collections were reversed the edit saved and the
-- receipt re-spread on its own, silently.
--
-- Receipt money is the client's, not the bill's. A lower total re-spreads it
-- exactly as before 20270227 (_fifo_replay_client_payments, unchanged): to
-- the client's other open bills oldest first, else it stays as the client's
-- advance. Now:
--   * the floor is the net later collections only; the sentence drops the
--     receipt clause;
--   * edit_sale returns jsonb (was void): receipt money on this bill before
--     and after, the other bills whose receipt money changed (moved_to: sale
--     id, amount), and the change in the client's advance;
--   * a move is written to audit_log (RECEIPT_MONEY_MOVED);
--   * a bill holding receipt money: only a paid the cashier TYPED moves till
--     money. Received left as it was, or not sent: the bill's own till money
--     stays, whatever the receipts do (they may leave the bill when its date
--     changes, or fill it further when the total goes up).
--     A typed P is the bill's total paid (receipts included). X = what later
--     collections C and the client's receipt money (refitted to the new
--     total) already pay on the bill. P below X is refused
--     (PAID_BELOW_COLLECTED: "Client receipts and collections already pay
--     Rs X on this bill; Received cannot be below Rs X."). P below the total:
--     own money = P - receipts, one step. P = the total: own money stays as
--     far as it fits. A repeat of the same edit changes nothing (tested on
--     every case, sent three times); a mark in audit_log tells a repeat from
--     a new figure, and the answer says same_edit. Only the bill's newest
--     edit, for 24 hours, can be a repeat.
--     NOT COVERED (the server sees two identical sends; it needs an id sent
--     with each edit). Only on a bill that already has a mark:
--       1. The same figure typed again on purpose right after the save that
--          wrote the mark: ignored.
--       2. The same, when the receipt that save moved to another bill was
--          deleted in between and the cashier then took that cash: the cash
--          is not recorded.
--       3. The bill is corrected to exactly 500, a receipt of 200 comes in,
--          and 500 is typed again: ignored.
--       4. An edit that waited in a queue and is sent again more than 24
--          hours later: read as a new edit, not as a repeat.
--     Way out of 1 to 3: save any other figure once, then the right one.
--     The answer carries own_before / own_after / own_reduced / own_added.
--     Before this, the paid sent (receipts included) was read as own money
--     and dropped the till and collection rows from the cash book.
--   * one replay per save: edit_sale runs _fifo_replay_client_payments
--     itself and the sales trigger (_trg_sales_recalc_outstanding) stands
--     aside for that bill while app.sale_edit_replay names it;
--   * a client lock: edit_sale takes pg_advisory_xact_lock on (shop,
--     client) for the old and new client, in a fixed order, BEFORE its bill
--     row lock; _fifo_replay_client_payments takes the same lock first
--     (re-entrant in one transaction). Nothing else in the replay changes.
-- The return type change needs DROP + CREATE with the same arguments (no new
-- overload); the grants are put back as they were and checked.
-- Undo: supabase/tests/receipt_money_respreads_undo.sql (exact; all three
-- functions).
-- ==============================================================

DO $mig$
DECLARE
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname = 'edit_sale' AND prosrc LIKE '%20270233%') THEN
    RAISE EXCEPTION '20270233: already applied';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
                  AND proname = 'edit_sale' AND prosrc LIKE '%20270230%') THEN
    RAISE EXCEPTION '20270233: needs 20270230 (reverse_sale_collection) first';
  END IF;
  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.sw_20270233(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION '%: anchor "%" found % times', '20270233', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_get_functiondef('public.edit_sale(text, jsonb, numeric, text, text, numeric, text, text, uuid, uuid, boolean, numeric)'::regprocedure);

  v_def := pg_temp.sw_20270233(v_def,
    E'RETURNS void',
    E'RETURNS jsonb',
    'ret');

  v_def := pg_temp.sw_20270233(v_def,
    E'  v_client_name TEXT; v_eff_date TEXT; v_total_cogs NUMERIC := 0;\n',
    E'  v_client_name TEXT; v_eff_date TEXT; v_total_cogs NUMERIC := 0;\n  -- receipt_money_respreads (20270233)\n  v_rs_client TEXT; v_rs_before JSONB := ''{}''::jsonb; v_rs_adv_before NUMERIC := 0; v_rs_keep BOOLEAN := false;\n  v_rs_own_before NUMERIC; v_rs_own_after NUMERIC;\n  v_rs_coll NUMERIC := 0; v_rs_target NUMERIC; v_rs_o1 NUMERIC; v_rs_olast NUMERIC;\n  v_rs_a NUMERIC; v_rs_x NUMERIC; v_rs_r NUMERIC; v_rs_p NUMERIC; v_rs_again BOOLEAN := false;\n  v_rs_lockc TEXT; v_rs_lockk BIGINT; v_rs_mk JSONB; v_rs_mk_at TIMESTAMPTZ; v_rs_new JSONB;\n',
    'declare');

  v_def := pg_temp.sw_20270233(v_def,
    E'  SELECT * INTO v_sale FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id FOR UPDATE;\n',
    E'  -- 20270233: the client lock(s) before the bill row lock, old and new client\n  -- in a fixed order; _fifo_replay_client_payments takes the same lock first,\n  -- so an edit and a client payment wait in turn instead of deadlocking.\n  SELECT "shopId" INTO v_rs_lockc FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id;\n  FOR v_rs_lockk IN\n    SELECT DISTINCT hashtextextended(''client:'' || v_tenant_id::text || '':'' || c, 0) AS k\n      FROM unnest(ARRAY[v_rs_lockc, p_shop_id]) c WHERE c IS NOT NULL ORDER BY 1\n  LOOP\n    PERFORM pg_advisory_xact_lock(v_rs_lockk);\n  END LOOP;\n  SELECT * INTO v_sale FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id FOR UPDATE;\n  IF FOUND AND v_sale."shopId" IS DISTINCT FROM v_rs_lockc AND v_sale."shopId" IS NOT NULL THEN\n    -- the bill changed client between the read and the row lock (rare)\n    PERFORM pg_advisory_xact_lock(hashtextextended(''client:'' || v_tenant_id::text || '':'' || v_sale."shopId", 0));\n  END IF;\n',
    'lock');

  v_def := pg_temp.sw_20270233(v_def,
    E'      v_kc_floor := v_kc_coll + COALESCE(v_sale.receipt_paid, 0);\n',
    E'      -- 20270233: receipt money is the client''s; a lower total re-spreads it\n      -- (_fifo_replay_client_payments) and the answer says where. No floor.\n      v_kc_floor := v_kc_coll;\n',
    'floor');

  v_def := pg_temp.sw_20270233(v_def,
    E'                    || '' of that collection first (Reverse collection on this bill)''\n                    || CASE WHEN v_kc_floor - v_total_rounded > v_kc_coll\n                            THEN '' and take '' || chr(8377)\n                                 || to_char(v_kc_floor - v_total_rounded - v_kc_coll, ''FM999999999990.00'')\n                                 || '' of client receipt money off this bill (change the receipt)''\n                            ELSE '''' END\n',
    E'                    || '' of that collection first (Reverse collection on this bill)''\n',
    'clause');

  v_def := pg_temp.sw_20270233(v_def,
    E'  END;\n\n  PERFORM public.write_sale_lines(p_id, v_tenant_id, p_items);\n',
    E'  END;\n\n  -- receipt_money_respreads (20270233): a bill holding client receipt money.\n  -- Money on the bill = later collections C + receipt money + till money;\n  -- own money = till + C.\n  -- THE RULE: only a paid the cashier typed moves till money. Received left as\n  -- it was, or not sent: own money stays as it was (capped at the total, never\n  -- below C), whatever the receipts do; the bill''s paid is own money plus the\n  -- receipt money the replay puts on it, so it can end above or below the\n  -- figure on the form.\n  -- A typed P is the bill''s total paid, receipts included. X = what C and the\n  -- client''s receipt money (refitted to the new total by the replay) pay:\n  --   X = C + least(A, total - C), A = the receipt money that reaches this\n  --   bill when it has room (it does not depend on the bill''s own money).\n  --   P below X         -> refused; nothing changes.\n  --   P below the total -> own money = P - A, in one step.\n  --   P = the total     -> own money stays as far as it fits, new till money\n  --                        fills what the receipts leave.\n  -- Here own money is written as it was with receipt_paid 0; after the UPDATE\n  -- one replay refits the receipts and a typed P sets the own money.\n  -- An edit that changes none of total, date, method, client or paid (a name,\n  -- a line''s text, the same edit sent again) is left as the last replay\n  -- spread it: no replay.\n  -- The same edit sent again (the web queue, a retry after a lost answer):\n  -- when a save leaves a paid other than the Received it was sent, it writes a\n  -- mark (audit_log SALE_EDIT_PAID_RAISED: typed, -1 for none sent; total,\n  -- date, method, client, paid and receipt money after). Once a bill has a\n  -- mark, every later save that is not a repeat writes its own, a save as\n  -- CREDIT too, so the latest mark is always the bill''s newest edit and only\n  -- that edit can be a repeat. A send that matches it is that edit again when\n  --   * the mark is less than 24 hours old, and\n  --   * the stored paid is above the typed figure (receipts filled the bill;\n  --     also when it arrives late, a receipt changed since), or\n  --     the bill still holds exactly the paid and receipt money the mark says\n  --     (receipt money left the bill, nothing happened since).\n  -- Then the paid stays, nothing is replayed, the answer says same_edit. Else\n  -- the typed figure is a real one (a receipt was deleted, the cashier took\n  -- cash). The jsonb comparisons cast nothing: a malformed mark is no mark.\n  -- Not told apart (it needs an id sent with each edit): the same figure typed\n  -- on purpose right after the save that marked it, also when the receipt that\n  -- save moved to another bill was deleted in between. It reads as a repeat.\n  SELECT al.metadata, al.created_at INTO v_rs_mk, v_rs_mk_at\n    FROM public.audit_log al\n   WHERE al.entity_type = ''sale'' AND al.entity_id = p_id AND al.tenant_id = v_tenant_id\n     AND al.action = ''SALE_EDIT_PAID_RAISED'' AND al.deleted_at IS NULL\n     AND jsonb_typeof(al.metadata->''typed'') = ''number''\n     AND jsonb_typeof(al.metadata->''total'') = ''number''\n   ORDER BY al.created_at DESC, al.id DESC LIMIT 1;\n  IF p_paid_amount IS NOT NULL AND p_shop_id IS NOT NULL\n     AND ROUND(p_paid_amount, 2) <> ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2)\n     AND v_total_rounded = ROUND(COALESCE(v_sale."totalAmount", 0)::numeric, 2)\n     AND v_eff_date IS NOT DISTINCT FROM v_sale.date\n     AND UPPER(COALESCE(p_payment_method, ''CASH'')) = UPPER(COALESCE(v_sale."paymentMethod", ''CASH''))\n     AND p_shop_id IS NOT DISTINCT FROM v_sale."shopId"\n     AND v_rs_mk_at > now() - interval ''24 hours''\n     AND v_rs_mk->''typed'' = to_jsonb(ROUND(p_paid_amount, 2))\n     AND v_rs_mk->''total'' = to_jsonb(v_total_rounded)\n     AND (COALESCE(v_sale."paidAmount", 0) > ROUND(p_paid_amount, 2)\n          OR (v_rs_mk->''paid_after'' = to_jsonb(ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2))\n              AND v_rs_mk->''receipt_after'' = to_jsonb(ROUND(COALESCE(v_sale.receipt_paid, 0)::numeric, 2))))\n     AND v_rs_mk->>''date'' IS NOT DISTINCT FROM v_eff_date\n     AND UPPER(v_rs_mk->>''method'') = UPPER(COALESCE(p_payment_method, ''CASH''))\n     AND v_rs_mk->>''client'' IS NOT DISTINCT FROM p_shop_id THEN\n    v_rs_again := true;\n    v_paid := ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2);\n    v_status := CASE WHEN v_paid >= v_total_rounded THEN ''PAID'' WHEN v_paid > 0 THEN ''PARTIAL'' ELSE ''UNPAID'' END;\n    v_outstanding := GREATEST(0, v_total_rounded - v_paid);\n  END IF;\n  IF COALESCE(v_sale.receipt_paid, 0) > 0\n     AND UPPER(COALESCE(p_payment_method, ''CASH'')) <> ''CREDIT''\n     AND p_shop_id IS NOT DISTINCT FROM v_sale."shopId"\n     AND NOT (v_total_rounded = ROUND(COALESCE(v_sale."totalAmount", 0)::numeric, 2)\n              AND v_eff_date IS NOT DISTINCT FROM v_sale.date\n              AND UPPER(COALESCE(p_payment_method, ''CASH'')) = UPPER(COALESCE(v_sale."paymentMethod", ''CASH''))\n              AND v_paid = ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2)) THEN\n    v_rs_keep := true;\n    SELECT GREATEST(0, COALESCE(SUM(CASE WHEN note = ''Collection reversed'' THEN -amount ELSE amount END), 0))\n      INTO v_rs_coll\n      FROM public.account_transactions\n     WHERE ref_type = ''SALE'' AND ref_id = p_id AND tenant_id = v_tenant_id\n       AND note IN (''Collection on sale'', ''Collection reversed'');\n    v_rs_own_before := GREATEST(0, ROUND((COALESCE(v_sale."paidAmount", 0) - v_sale.receipt_paid)::numeric, 2));\n    IF p_paid_amount IS NOT NULL\n       AND ROUND(p_paid_amount, 2) <> ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2) THEN\n      v_rs_target := LEAST(v_total_rounded, GREATEST(0, ROUND(p_paid_amount, 2)));\n    END IF;\n    v_paid := LEAST(v_total_rounded, GREATEST(v_rs_coll, v_rs_own_before));\n    v_rs_o1 := v_paid;\n    v_status := CASE WHEN v_paid >= v_total_rounded THEN ''PAID'' WHEN v_paid > 0 THEN ''PARTIAL'' ELSE ''UNPAID'' END;\n    v_outstanding := GREATEST(0, v_total_rounded - v_paid);\n  ELSIF COALESCE(v_sale.receipt_paid, 0) > 0\n        AND UPPER(COALESCE(p_payment_method, ''CASH'')) <> ''CREDIT''\n        AND p_shop_id IS NOT DISTINCT FROM v_sale."shopId" THEN\n    -- unchanged: the answer still says the bill''s own money (no change)\n    v_rs_own_before := GREATEST(0, ROUND((COALESCE(v_sale."paidAmount", 0) - v_sale.receipt_paid)::numeric, 2));\n    v_rs_own_after := v_rs_own_before;\n  END IF;\n\n  PERFORM public.write_sale_lines(p_id, v_tenant_id, p_items);\n',
    'own');

  v_def := pg_temp.sw_20270233(v_def,
    E'    "shopId" = p_shop_id, date = v_eff_date,\n',
    E'    "shopId" = p_shop_id, date = v_eff_date,\n    receipt_paid = CASE WHEN v_rs_keep THEN 0 ELSE receipt_paid END,  -- 20270233\n',
    'upd');

  v_def := pg_temp.sw_20270233(v_def,
    E'  -- invoice_for_paid_named_bills (20270176): every bill of a named client\n',
    E'  -- 20270233: one replay refits the client''s receipts to the bill as written\n  -- above (own money as it was); the sales trigger stands aside for this bill\n  -- (app.sale_edit_replay), so a save runs the replay once. Received left as\n  -- it was or not sent: that is the answer, no till money moves. Only a paid\n  -- typed below the total on a bill the receipts filled needs a second pass\n  -- (own money at C) to learn A.\n  IF v_rs_keep THEN\n    PERFORM public._fifo_replay_client_payments(v_tenant_id, v_rs_client);\n    SELECT ROUND(COALESCE(receipt_paid, 0)::numeric, 2) INTO v_rs_r\n      FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id;\n    v_rs_olast := v_rs_o1;\n    IF v_rs_target IS NULL THEN\n      v_rs_own_after := v_rs_o1;\n    ELSE\n      IF v_rs_o1 + v_rs_r < v_total_rounded THEN\n        v_rs_a := v_rs_r;\n      ELSIF v_rs_o1 > v_rs_coll AND v_rs_target < v_total_rounded THEN\n        -- second pass: own money at C, to learn A.\n        PERFORM set_config(''app.sale_edit'', ''on'', true);\n        UPDATE public.sales\n           SET "paidAmount" = v_rs_coll, receipt_paid = 0,\n               "paymentStatus" = CASE WHEN v_rs_coll >= v_total_rounded THEN ''PAID''\n                                      WHEN v_rs_coll > 0 THEN ''PARTIAL'' ELSE ''UNPAID'' END\n         WHERE id = p_id AND tenant_id = v_tenant_id;\n        PERFORM set_config(''app.sale_edit'', '''', true);\n        PERFORM public._fifo_replay_client_payments(v_tenant_id, v_rs_client);\n        SELECT ROUND(COALESCE(receipt_paid, 0)::numeric, 2) INTO v_rs_r\n          FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id;\n        v_rs_olast := v_rs_coll;\n        IF v_rs_coll + v_rs_r < v_total_rounded THEN v_rs_a := v_rs_r; END IF;\n      END IF;\n      -- A unknown here means the receipts fill the bill: X = the total.\n      v_rs_x := CASE WHEN v_rs_a IS NULL THEN v_total_rounded ELSE v_rs_coll + v_rs_a END;\n      IF v_rs_target < v_rs_x THEN\n        RAISE EXCEPTION USING\n          MESSAGE = ''PAID_BELOW_COLLECTED: Client receipts and collections already pay ''\n                    || chr(8377) || to_char(v_rs_x, ''FM999999999990.00'')\n                    || '' on this bill; Received cannot be below ''\n                    || chr(8377) || to_char(v_rs_x, ''FM999999999990.00'') || ''.'',\n          HINT = ''PAID_BELOW_COLLECTED'';\n      END IF;\n      -- A unknown and P accepted: P is the total and the receipts fill what\n      -- the own money leaves, so the own money stays.\n      v_rs_own_after := CASE WHEN v_rs_a IS NULL THEN v_rs_o1 ELSE v_rs_target - v_rs_a END;\n    END IF;\n    IF v_rs_own_after <> v_rs_olast THEN\n      -- The receipts keep the spread the last pass gave (it is A, and it fits\n      -- beside the new own money): write the till.\n      PERFORM set_config(''app.sale_edit'', ''on'', true);\n      UPDATE public.sales\n         SET "paidAmount" = v_rs_own_after + v_rs_r, receipt_paid = v_rs_r,\n             "paymentStatus" = CASE WHEN v_rs_own_after + v_rs_r >= v_total_rounded THEN ''PAID''\n                                    WHEN v_rs_own_after + v_rs_r > 0 THEN ''PARTIAL'' ELSE ''UNPAID'' END\n       WHERE id = p_id AND tenant_id = v_tenant_id;\n      PERFORM set_config(''app.sale_edit'', '''', true);\n      PERFORM public._recalc_outstanding_for_client(v_tenant_id, v_rs_client);\n    END IF;\n    PERFORM set_config(''app.sale_edit_replay'', '''', true);\n  END IF;\n  -- The mark (''sent again'' above): written when the paid stored is not the\n  -- Received that was sent (receipt money came to the bill or left it), and by\n  -- every later save of a bill that has one. Not written twice for the same\n  -- edit while the first one still counts.\n  SELECT ROUND("paidAmount"::numeric, 2), ROUND(COALESCE(receipt_paid, 0)::numeric, 2)\n    INTO v_rs_p, v_rs_r\n    FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id;\n  v_rs_new := jsonb_build_object(''typed'', COALESCE(ROUND(p_paid_amount, 2), -1), ''total'', v_total_rounded, ''date'', v_eff_date,\n                                 ''method'', UPPER(COALESCE(p_payment_method, ''CASH'')), ''client'', p_shop_id,\n                                 ''paid_after'', v_rs_p, ''receipt_after'', v_rs_r);\n  IF NOT v_rs_again\n     AND (v_rs_mk IS NOT NULL\n          OR (p_paid_amount IS NOT NULL AND p_shop_id IS NOT NULL\n              AND UPPER(COALESCE(p_payment_method, ''CASH'')) <> ''CREDIT''\n              AND v_rs_p <> LEAST(v_total_rounded, ROUND(p_paid_amount, 2))))\n     AND NOT COALESCE(v_rs_mk = v_rs_new AND v_rs_mk_at > now() - interval ''24 hours'', false) THEN\n    INSERT INTO public.audit_log (tenant_id, actor_id, actor_email, action, entity_type, entity_id, summary, metadata, created_at)\n    SELECT v_tenant_id, au.id, au.email, ''SALE_EDIT_PAID_RAISED'', ''sale'', p_id,\n           ''Bill edit: '' || COALESCE(''Received '' || chr(8377) || to_char(ROUND(p_paid_amount, 2), ''FM999999999990.00''), ''no Received'')\n             || '' sent; with client receipts the bill''''s paid is '' || chr(8377) || to_char(v_rs_p, ''FM999999999990.00''),\n           v_rs_new, clock_timestamp()\n      FROM (SELECT 1) one LEFT JOIN auth.users au ON au.id = auth.uid();\n  END IF;\n  -- (also a walk-in bill given a client by this edit: the client''s advance may\n  -- have come onto it)\n  IF p_shop_id IS NOT NULL\n     AND UPPER(COALESCE(p_payment_method, ''CASH'')) <> ''CREDIT'' THEN\n    SELECT "paymentStatus" INTO v_status FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id;\n    v_paid := v_rs_p;\n    v_outstanding := GREATEST(0, v_total_rounded - v_paid);\n  END IF;\n\n  -- invoice_for_paid_named_bills (20270176): every bill of a named client\n',
    'inv');

  v_def := pg_temp.sw_20270233(v_def,
    E'  PERFORM set_config(''app.sale_edit'', ''on'', true);\n  UPDATE public.sales SET items = p_items,',
    E'  -- receipt_money_respreads (20270233): where the client''s receipt money sat\n  -- before the edit (bills, and what no bill held: the advance).\n  v_rs_client := v_sale."shopId";\n  IF v_rs_client IS NOT NULL THEN\n    SELECT COALESCE(jsonb_object_agg(s.id, ROUND(s.receipt_paid::numeric, 2)), ''{}''::jsonb) INTO v_rs_before\n      FROM public.sales s\n     WHERE s.tenant_id = v_tenant_id AND s."shopId" = v_rs_client\n       AND s.deleted_at IS NULL AND s.voided_at IS NULL AND COALESCE(s.receipt_paid, 0) <> 0;\n    SELECT COALESCE(SUM(GREATEST(0, cp.amount - COALESCE((SELECT SUM((e->>''amount'')::numeric)\n                                                       FROM jsonb_array_elements(cp.allocated_to) e), 0))), 0)\n      INTO v_rs_adv_before\n      FROM public.client_payments cp\n     WHERE cp.tenant_id = v_tenant_id AND cp.client_id = v_rs_client\n       AND cp.deleted_at IS NULL AND cp.allocated_to IS NOT NULL;\n  END IF;\n  -- edit_sale runs the replay itself below (once); the sales trigger\n  -- stands aside for this bill until then.\n  IF v_rs_keep THEN PERFORM set_config(''app.sale_edit_replay'', p_id, true); END IF;\n  PERFORM set_config(''app.sale_edit'', ''on'', true);\n  UPDATE public.sales SET items = p_items,',
    'before');

  v_def := pg_temp.sw_20270233(v_def,
    E'      WHERE public.invoices.tenant_id = v_tenant_id;\n  END IF;\n',
    E'      WHERE public.invoices.tenant_id = v_tenant_id;\n  END IF;\n\n  -- receipt_money_respreads (20270233): the answer says what receipt money\n  -- this bill holds now and where any difference went (other bills by id,\n  -- or the client''s advance). The re-spread itself is the replay''s\n  -- (_fifo_replay_client_payments).\n  DECLARE\n    v_rs_after JSONB := ''{}''::jsonb; v_rs_adv_after NUMERIC := 0; v_rs_moved JSONB;\n    v_rs_was NUMERIC := ROUND(COALESCE(v_sale.receipt_paid, 0)::numeric, 2); v_rs_now NUMERIC;\n  BEGIN\n    SELECT ROUND(COALESCE(receipt_paid, 0)::numeric, 2) INTO v_rs_now\n      FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id;\n    IF v_rs_client IS NOT NULL THEN\n      SELECT COALESCE(jsonb_object_agg(s.id, ROUND(s.receipt_paid::numeric, 2)), ''{}''::jsonb) INTO v_rs_after\n        FROM public.sales s\n       WHERE s.tenant_id = v_tenant_id AND s."shopId" = v_rs_client\n         AND s.deleted_at IS NULL AND s.voided_at IS NULL AND COALESCE(s.receipt_paid, 0) <> 0;\n      SELECT COALESCE(SUM(GREATEST(0, cp.amount - COALESCE((SELECT SUM((e->>''amount'')::numeric)\n                                                         FROM jsonb_array_elements(cp.allocated_to) e), 0))), 0)\n        INTO v_rs_adv_after\n        FROM public.client_payments cp\n       WHERE cp.tenant_id = v_tenant_id AND cp.client_id = v_rs_client\n         AND cp.deleted_at IS NULL AND cp.allocated_to IS NOT NULL;\n    END IF;\n    SELECT COALESCE(jsonb_agg(jsonb_build_object(''sale_id'', k, ''amount'', d) ORDER BY k), ''[]''::jsonb)\n      INTO v_rs_moved\n      FROM (SELECT k, ROUND(COALESCE((v_rs_after->>k)::numeric, 0) - COALESCE((v_rs_before->>k)::numeric, 0), 2) d\n              FROM (SELECT jsonb_object_keys(v_rs_before) k UNION SELECT jsonb_object_keys(v_rs_after)) ks) x\n     WHERE k <> p_id AND d <> 0;\n    IF v_rs_was <> COALESCE(v_rs_now, 0) THEN\n      INSERT INTO public.audit_log (tenant_id, actor_id, actor_email, action, entity_type, entity_id, summary, metadata)\n      SELECT v_tenant_id, au.id, au.email, ''RECEIPT_MONEY_MOVED'', ''sale'', p_id,\n             ''Bill edit moved '' || chr(8377) || to_char(v_rs_was - COALESCE(v_rs_now, 0), ''FM999999999990.00'')\n               || '' of client receipt money'',\n             jsonb_build_object(''client_id'', v_rs_client, ''receipt_before'', v_rs_was, ''receipt_after'', v_rs_now,\n                                ''moved_to'', v_rs_moved, ''advance_change'', ROUND(v_rs_adv_after - v_rs_adv_before, 2),\n                                ''actor'', auth.uid())\n        FROM (SELECT 1) one LEFT JOIN auth.users au ON au.id = auth.uid();\n    END IF;\n    RETURN jsonb_build_object(\n      ''sale_id'', p_id, ''client_id'', v_rs_client,\n      ''same_edit'', v_rs_again,  -- a repeat of the last edit: the paid stayed as it is\n      ''receipt_before'', v_rs_was, ''receipt_after'', COALESCE(v_rs_now, 0),\n      ''receipt_moved'', ROUND(v_rs_was - COALESCE(v_rs_now, 0), 2),\n      ''moved_to'', v_rs_moved,\n      ''advance_change'', ROUND(v_rs_adv_after - v_rs_adv_before, 2),\n      -- own money (till + later collections): before, after, cut (change\n      -- given back to the customer) or added (new till money). Null when\n      -- the bill held no receipt money (the plain edit rule applied).\n      ''own_before'', v_rs_own_before, ''own_after'', v_rs_own_after,\n      ''own_reduced'', CASE WHEN v_rs_own_before IS NOT NULL THEN GREATEST(0, v_rs_own_before - v_rs_own_after) END,\n      ''own_added'', CASE WHEN v_rs_own_before IS NOT NULL THEN GREATEST(0, v_rs_own_after - v_rs_own_before) END,\n      -- a client''s credit bill whose typed paid was below its stored paid:\n      -- the stored paid it kept (credit_bill_paid_is_replay_owned sets it; null otherwise).\n      ''paid_kept'', NULLIF(COALESCE(current_setting(''app.edit_sale_paid_kept'', true), ''''), '''')::numeric);\n  END;\n',
    'after');

  -- The return type changes (void <-> jsonb): CREATE OR REPLACE cannot, so
  -- drop and create with the same arguments (no second overload).
  DROP FUNCTION public.edit_sale(text, jsonb, numeric, text, text, numeric, text, text, uuid, uuid, boolean, numeric);
  EXECUTE v_def;

  -- A dropped function loses its grants; put back exactly the ones it had
  -- (postgres, authenticated, service_role; not PUBLIC, not anon).
  REVOKE ALL ON FUNCTION public.edit_sale(text, jsonb, numeric, text, text, numeric, text, text, uuid, uuid, boolean, numeric) FROM PUBLIC, anon;
  GRANT EXECUTE ON FUNCTION public.edit_sale(text, jsonb, numeric, text, text, numeric, text, text, uuid, uuid, boolean, numeric) TO authenticated, service_role;
  IF (SELECT array_to_string(proacl, ',') FROM pg_proc WHERE oid = 'public.edit_sale(text, jsonb, numeric, text, text, numeric, text, text, uuid, uuid, boolean, numeric)'::regprocedure)
     <> 'postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres' THEN
    RAISE EXCEPTION '%: grants are not as before: %', '20270233',
      (SELECT array_to_string(proacl, ',') FROM pg_proc WHERE oid = 'public.edit_sale(text, jsonb, numeric, text, text, numeric, text, text, uuid, uuid, boolean, numeric)'::regprocedure);
  END IF;

  v_def := pg_get_functiondef('public._fifo_replay_client_payments(uuid, text)'::regprocedure);

  v_def := pg_temp.sw_20270233(v_def,
    E'  IF p_client_id IS NULL OR p_tenant_id IS NULL THEN RETURN; END IF;\n',
    E'  IF p_client_id IS NULL OR p_tenant_id IS NULL THEN RETURN; END IF;\n\n  -- receipt_money_respreads (20270233): one replay per client at a time.\n  -- edit_sale takes the same lock before its bill row lock; re-entrant in\n  -- one transaction.\n  PERFORM pg_advisory_xact_lock(hashtextextended(''client:'' || p_tenant_id::text || '':'' || p_client_id, 0));\n',
    'rlock');

  EXECUTE v_def;

  v_def := pg_get_functiondef('public._trg_sales_recalc_outstanding()'::regprocedure);

  v_def := pg_temp.sw_20270233(v_def,
    E'  IF COALESCE(current_setting(''app.fifo_replay'', true), '''') = ''on'' THEN\n    RETURN NULL;\n  END IF;\n',
    E'  IF COALESCE(current_setting(''app.fifo_replay'', true), '''') = ''on'' THEN\n    RETURN NULL;\n  END IF;\n\n  -- receipt_money_respreads (20270233): edit_sale replays this bill''s client\n  -- itself, once, after its own writes (same client only).\n  IF TG_OP = ''UPDATE'' AND NEW.id = COALESCE(current_setting(''app.sale_edit_replay'', true), '''')\n     AND OLD."shopId" IS NOT DISTINCT FROM NEW."shopId" THEN\n    RETURN NULL;\n  END IF;\n',
    'tmark');

  EXECUTE v_def;

  DROP FUNCTION pg_temp.sw_20270233(text, text, text, text);
  NOTIFY pgrst, 'reload schema';

  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname = 'edit_sale' AND prosrc LIKE '%20270233%'
       AND prorettype = 'jsonb'::regtype) <> 1
     OR NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = 'public._fifo_replay_client_payments(uuid, text)'::regprocedure AND prosrc LIKE '%20270233%')
     OR NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = 'public._trg_sales_recalc_outstanding()'::regprocedure AND prosrc LIKE '%20270233%') THEN
    RAISE EXCEPTION '20270233: self-check failed';
  END IF;
END
$mig$;
