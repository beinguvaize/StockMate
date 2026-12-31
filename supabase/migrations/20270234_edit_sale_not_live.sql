-- ==============================================================
-- 20270234  edit_sale_not_live
--
-- edit_sale took any bill of the shop, live or not:
--   * a cancelled (voided) bill was edited: it came back PAID and posted its
--     money again ("POS sale (edited)") with no audit line, without the
--     restore (unvoid_sale) checks;
--   * a deleted bill was edited: lines and stock rewritten while it stayed
--     deleted.
-- Now both are refused with a plain sentence, hint BILL_NOT_LIVE:
--   "This bill is cancelled. Restore it first, then edit."
--   "This bill was deleted. It cannot be edited."
-- A queued desktop edit that reaches the server after the bill was voided or
-- deleted gets the same refusal; the outbox keeps it as a failed operation
-- with the sentence (Sync Diagnostics), it is not swallowed.
--
-- Also: switching a bill that holds till money to CREDIT dropped the till
-- money from the cash book (a credit bill's paid is its client's receipts
-- only, _fifo_replay_client_payments), with or without receipt money on the
-- bill. Money taken cannot vanish: refused, hint TILL_MONEY_ON_BILL, saying
-- to keep it a cash bill (the rest stays owed) or lower paid first.
-- Till money = paid - receipt money - net later collections. A bill with
-- later collections is left to 20270227's refusal and sentence.
-- Allowed, with the condition 20270236 uses: a client's bill paid in full at
-- the till (no receipt money, no collections) sent with paid 0, which is what
-- the web sends when a credit sale was rung up as cash and only the method is
-- corrected. The till row goes and the whole bill is owed.
--
-- Same arguments and return type: CREATE OR REPLACE (grants kept, no new
-- overload). Works whether edit_sale returns void or jsonb (20270233).
-- Undo: supabase/tests/edit_sale_not_live_undo.sql (exact).
-- ==============================================================
DO $mig$
DECLARE
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname = 'edit_sale' AND prosrc LIKE '%20270234%') THEN
    RAISE EXCEPTION '20270234: already applied';
  END IF;
  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.sw_20270234(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION '%: anchor "%" found % times', '20270234', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_get_functiondef('public.edit_sale(text, jsonb, numeric, text, text, numeric, text, text, uuid, uuid, boolean, numeric)'::regprocedure);

  v_def := pg_temp.sw_20270234(v_def,
    E'  IF NOT FOUND THEN RAISE EXCEPTION ''Sale % not found'', p_id; END IF;\n',
    E'  IF NOT FOUND THEN RAISE EXCEPTION ''Sale % not found'', p_id; END IF;\n\n  -- edit_sale_not_live (20270234): a cancelled (voided) or deleted bill is\n  -- not edited. Before this an edit of a voided bill un-voided it and posted\n  -- its money again with no audit line; an edit of a deleted bill rewrote\n  -- its lines and stock while it stayed deleted.\n  IF v_sale.deleted_at IS NOT NULL THEN\n    RAISE EXCEPTION USING\n      MESSAGE = ''This bill was deleted. It cannot be edited.'',\n      HINT = ''BILL_NOT_LIVE'';\n  END IF;\n  IF v_sale.voided_at IS NOT NULL OR UPPER(COALESCE(v_sale."paymentStatus", '''')) = ''VOIDED'' THEN\n    RAISE EXCEPTION USING\n      MESSAGE = ''This bill is cancelled. Restore it first, then edit.'',\n      HINT = ''BILL_NOT_LIVE'';\n  END IF;\n  -- 20270234: money taken at the till cannot vanish. A credit bill''s paid is\n  -- its client''s receipts only (_fifo_replay_client_payments), so making a\n  -- bill holding till money CREDIT dropped that money from the cash book.\n  -- Till money = paid - receipt money - later collections (net). A bill with\n  -- later collections is refused by 20270227''s guard with its own sentence\n  -- (reverse the collection first); this check stands aside for it.\n  -- One case is allowed, the same one credit_bill_paid_is_replay_owned\n  -- allows: a client''s bill paid in full at the till, no receipt money and no\n  -- collections, sent with paid 0. The web sends that when a credit sale was\n  -- rung up as cash and only the method is corrected.\n  IF UPPER(COALESCE(p_payment_method, ''CASH'')) = ''CREDIT''\n     AND UPPER(COALESCE(v_sale."paymentMethod", ''CASH'')) <> ''CREDIT'' THEN\n    DECLARE\n      v_nl_coll NUMERIC;\n      v_nl_till NUMERIC;\n    BEGIN\n      SELECT COALESCE(SUM(CASE WHEN note = ''Collection reversed'' THEN -amount ELSE amount END), 0)\n        INTO v_nl_coll\n        FROM public.account_transactions\n       WHERE ref_type = ''SALE'' AND ref_id = p_id AND tenant_id = v_tenant_id\n         AND note IN (''Collection on sale'', ''Collection reversed'');\n      v_nl_till := ROUND((COALESCE(v_sale."paidAmount", 0) - COALESCE(v_sale.receipt_paid, 0) - v_nl_coll)::numeric, 2);\n      IF v_nl_coll <= 0 AND v_nl_till > 0\n         AND NOT (COALESCE(p_paid_amount, -1) = 0 AND v_nl_coll = 0 AND COALESCE(v_sale.receipt_paid, 0) = 0\n                  AND v_nl_till >= ROUND(COALESCE(v_sale."totalAmount", 0)::numeric, 2)\n                  AND p_shop_id IS NOT NULL\n                  AND EXISTS (SELECT 1 FROM public.clients WHERE id = p_shop_id AND tenant_id = v_tenant_id)) THEN\n        RAISE EXCEPTION USING\n          MESSAGE = chr(8377) || to_char(v_nl_till, ''FM999999999990.00'')\n                    || '' was taken at the till for this bill. A credit bill cannot hold till money: keep it a cash bill''\n                    || '' (the rest stays owed), or lower paid by '' || chr(8377) || to_char(v_nl_till, ''FM999999999990.00'')\n                    || '' first (it goes back to the customer), then make it credit.'',\n          HINT = ''TILL_MONEY_ON_BILL'';\n      END IF;\n    END;\n  END IF;\n',
    'live');

  -- Same arguments and return type: CREATE OR REPLACE keeps the grants
  -- and adds no overload.
  EXECUTE v_def;
  DROP FUNCTION pg_temp.sw_20270234(text, text, text, text);
  NOTIFY pgrst, 'reload schema';

  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname = 'edit_sale' AND prosrc LIKE '%20270234%' AND prosrc LIKE '%BILL_NOT_LIVE%') <> 1 THEN
    RAISE EXCEPTION '20270234: self-check failed';
  END IF;
END
$mig$;
