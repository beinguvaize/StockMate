-- ==============================================================
-- UNDO 20270234 (exact reverse of the anchor swap)
-- ==============================================================
DO $undo$
DECLARE
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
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
    E'  IF NOT FOUND THEN RAISE EXCEPTION ''Sale % not found'', p_id; END IF;\n\n  -- edit_sale_not_live (20270234): a cancelled (voided) or deleted bill is\n  -- not edited. Before this an edit of a voided bill un-voided it and posted\n  -- its money again with no audit line; an edit of a deleted bill rewrote\n  -- its lines and stock while it stayed deleted.\n  IF v_sale.deleted_at IS NOT NULL THEN\n    RAISE EXCEPTION USING\n      MESSAGE = ''This bill was deleted. It cannot be edited.'',\n      HINT = ''BILL_NOT_LIVE'';\n  END IF;\n  IF v_sale.voided_at IS NOT NULL OR UPPER(COALESCE(v_sale."paymentStatus", '''')) = ''VOIDED'' THEN\n    RAISE EXCEPTION USING\n      MESSAGE = ''This bill is cancelled. Restore it first, then edit.'',\n      HINT = ''BILL_NOT_LIVE'';\n  END IF;\n  -- 20270234: money taken at the till cannot vanish. A credit bill''s paid is\n  -- its client''s receipts only (_fifo_replay_client_payments), so making a\n  -- bill holding till money CREDIT dropped that money from the cash book.\n  -- Till money = paid - receipt money - later collections (net). A bill with\n  -- later collections is refused by 20270227''s guard with its own sentence\n  -- (reverse the collection first); this check stands aside for it.\n  -- One case is allowed, the same one credit_bill_paid_is_replay_owned\n  -- allows: a client''s bill paid in full at the till, no receipt money and no\n  -- collections, sent with paid 0. The web sends that when a credit sale was\n  -- rung up as cash and only the method is corrected.\n  IF UPPER(COALESCE(p_payment_method, ''CASH'')) = ''CREDIT''\n     AND UPPER(COALESCE(v_sale."paymentMethod", ''CASH'')) <> ''CREDIT'' THEN\n    DECLARE\n      v_nl_coll NUMERIC;\n      v_nl_till NUMERIC;\n    BEGIN\n      SELECT COALESCE(SUM(CASE WHEN note = ''Collection reversed'' THEN -amount ELSE amount END), 0)\n        INTO v_nl_coll\n        FROM public.account_transactions\n       WHERE ref_type = ''SALE'' AND ref_id = p_id AND tenant_id = v_tenant_id\n         AND note IN (''Collection on sale'', ''Collection reversed'');\n      v_nl_till := ROUND((COALESCE(v_sale."paidAmount", 0) - COALESCE(v_sale.receipt_paid, 0) - v_nl_coll)::numeric, 2);\n      IF v_nl_coll <= 0 AND v_nl_till > 0\n         AND NOT (COALESCE(p_paid_amount, -1) = 0 AND v_nl_coll = 0 AND COALESCE(v_sale.receipt_paid, 0) = 0\n                  AND v_nl_till >= ROUND(COALESCE(v_sale."totalAmount", 0)::numeric, 2)\n                  AND p_shop_id IS NOT NULL\n                  AND EXISTS (SELECT 1 FROM public.clients WHERE id = p_shop_id AND tenant_id = v_tenant_id)) THEN\n        RAISE EXCEPTION USING\n          MESSAGE = chr(8377) || to_char(v_nl_till, ''FM999999999990.00'')\n                    || '' was taken at the till for this bill. A credit bill cannot hold till money: keep it a cash bill''\n                    || '' (the rest stays owed), or lower paid by '' || chr(8377) || to_char(v_nl_till, ''FM999999999990.00'')\n                    || '' first (it goes back to the customer), then make it credit.'',\n          HINT = ''TILL_MONEY_ON_BILL'';\n      END IF;\n    END;\n  END IF;\n',
    E'  IF NOT FOUND THEN RAISE EXCEPTION ''Sale % not found'', p_id; END IF;\n',
    'live');

  -- Same arguments and return type: CREATE OR REPLACE keeps the grants
  -- and adds no overload.
  EXECUTE v_def;
  DROP FUNCTION pg_temp.sw_20270234(text, text, text, text);
  NOTIFY pgrst, 'reload schema';

  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname = 'edit_sale' AND prosrc LIKE '%20270234%') THEN
    RAISE EXCEPTION 'undo 20270234: edit_sale still carries 20270234';
  END IF;
END
$undo$;
