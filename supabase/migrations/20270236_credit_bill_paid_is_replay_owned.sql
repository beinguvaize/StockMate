-- ==============================================================
-- 20270236  credit_bill_paid_is_replay_owned
--
-- A client's CREDIT bill holds only what the client's payments give it:
-- _fifo_replay_client_payments spreads counter payments ('CP-' || bill,
-- 20270101) and older unallocated receipts over the client's credit bills
-- oldest first, and new receipts on the bills they name or by age.
--
-- edit_sale wrote the paid it was sent on a credit bill as is, and the sales
-- trigger re-spreads a credit bill only when its total, date, method, client
-- or live state changes, not for a paid change. So:
--   * K1 credit 500 (older, unpaid), K2 credit 1000 with 300 at the counter:
--     CP-K2's 300 sits on K1 by age, K2 shows 0. Editing K2 with paid 300
--     left K2 at 300 while K1 kept the 300: Rs 300 counted twice, the
--     client's balance 1200 -> 900. Same editing K1.
--   * the web sends paid 0 for a credit bill: an edit that changed nothing
--     the trigger watches took the bill's counter / receipt money off it
--     (the client's balance rose by it).
-- (Old bug; on main before 20270233..235.)
--
-- Now the typed paid on a client's credit bill is read against the bill's
-- stored paid (capped at the new total; for a bill made credit by this edit,
-- its client receipt money):
--   * above: refused, nothing saved, hint CREDIT_PAID_IS_PAYMENTS:
--     "Money for a credit bill is recorded as a payment. Take the Rs 500 on
--      <client>'s page (Collect payment), then edit the bill."
--   * below (a lower figure, or 0 from a cleared field): the stored paid
--     stays and the rest of the edit saves; the transaction setting
--     app.edit_sale_paid_kept holds the stored paid (20270233's answer
--     carries it as paid_kept);
--   * equal, or none sent: the stored paid stays.
-- A cash (UPI, card) bill made credit by the edit:
--   * it took no money of its own: as above (typed money is a payment);
--   * it holds till money: refused, hint TILL_MONEY_ON_BILL, whether the
--     figure is left as it was, changed, cleared or not sent: "Rs 400 was
--     already taken at the counter on this bill ...". The old refusal said to
--     take the Rs 400 on the client's page, which booked it twice; a cleared
--     field saved and the Rs 400 silently left the cash book;
--   * allowed: paid in full at the till and sent with paid 0. The web leaves
--     Received blank on a fully paid bill and sends 0 for a blank field on a
--     credit bill, so this is a credit sale rung up as cash by mistake and
--     then corrected. The till row goes, as today.
-- 20270227 (later collections) and 20270234 (till money) refuse first, with
-- their own sentences, once applied.
-- The replay sets the paid whenever the total, date, method or client
-- changes. Money is taken on Collect payment / Record payment. A credit bill
-- of no client (walk-in) is unchanged.
-- What the web and desktop send (useSales.editSale, online and queued): the
-- form is prefilled with the stored paid, so an untouched field is equal; a
-- cleared field sends 0; a total lowered under the paid sends the total.
--
-- Anchored on two lines every edit_sale since 20270107 has, so it applies with
-- or without 20270233 / 20270234 / 20270235, in any order; each undo stays
-- exact. Same arguments and return type (CREATE OR REPLACE, grants kept).
-- Undo: supabase/tests/credit_bill_paid_is_replay_owned_undo.sql (exact).
-- ==============================================================
DO $mig$
DECLARE
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname = 'edit_sale' AND prosrc LIKE '%20270236%') THEN
    RAISE EXCEPTION '20270236: already applied';
  END IF;
  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.sw_20270236(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION '%: anchor "%" found % times', '20270236', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_get_functiondef('public.edit_sale(text, jsonb, numeric, text, text, numeric, text, text, uuid, uuid, boolean, numeric)'::regprocedure);

  v_def := pg_temp.sw_20270236(v_def,
    E'\n  END IF;\n  v_outstanding := GREATEST(0, v_total_rounded - v_paid);\n',
    E'\n  END IF;\n  v_outstanding := GREATEST(0, v_total_rounded - v_paid);\n\n  -- credit_bill_paid_is_replay_owned (20270236): a client''s CREDIT bill holds\n  -- only what the client''s payments give it, and the replay\n  -- (_fifo_replay_client_payments) decides that: counter payments\n  -- (''CP-'' || bill) and older receipts spread over credit bills by age, new\n  -- receipts on the bills they name or by age. The paid typed on the edit\n  -- was written as is, and the sales trigger does not re-spread a credit bill\n  -- for a paid change: typed 300 on a bill whose counter money sits on an\n  -- older bill counted the 300 twice; typed 0 dropped money the bill held.\n  -- Now, against the bill''s stored paid (capped at the new total; a bill\n  -- made credit by this edit: its client receipt money):\n  --   typed above  -> refused, nothing saved: money for a credit bill is a\n  --                   payment (Collect payment on the client''s page);\n  --   typed below  -> the stored paid stays, the rest of the edit saves, and\n  --                   app.edit_sale_paid_kept says so (edit_sale''s answer\n  --                   carries it as paid_kept where it returns one);\n  --   equal / none -> the stored paid stays.\n  -- A cash (UPI, card) bill made credit while it holds money of its own is\n  -- refused after write_sale_lines below, with its own sentence: that money\n  -- was taken already, so "take it on the client''s page" would book it twice.\n  -- The replay sets the paid when the total, date, method or client changes.\n  -- A credit bill of no client is unchanged.\n  PERFORM set_config(''app.edit_sale_paid_kept'', '''', true);\n  IF UPPER(COALESCE(p_payment_method, ''CASH'')) = ''CREDIT'' AND p_shop_id IS NOT NULL\n     AND EXISTS (SELECT 1 FROM public.clients WHERE id = p_shop_id AND tenant_id = v_tenant_id) THEN\n    DECLARE\n      v_cb_base NUMERIC; v_cb_typed NUMERIC; v_cb_who TEXT;\n    BEGIN\n      v_cb_base := LEAST(v_total_rounded, GREATEST(0, ROUND((CASE\n                     WHEN UPPER(COALESCE(v_sale."paymentMethod", ''CASH'')) = ''CREDIT'' THEN COALESCE(v_sale."paidAmount", 0)\n                     ELSE COALESCE(v_sale.receipt_paid, 0) END)::numeric, 2)));\n      IF p_paid_amount IS NOT NULL THEN\n        v_cb_typed := LEAST(v_total_rounded, GREATEST(0, ROUND(p_paid_amount, 2)));\n        IF v_cb_typed > v_cb_base\n           AND (UPPER(COALESCE(v_sale."paymentMethod", ''CASH'')) = ''CREDIT''\n                OR ROUND((COALESCE(v_sale."paidAmount", 0) - COALESCE(v_sale.receipt_paid, 0))::numeric, 2) <= 0) THEN\n          SELECT COALESCE(NULLIF(TRIM(name), ''''), ''the client'') INTO v_cb_who\n            FROM public.clients WHERE id = p_shop_id AND tenant_id = v_tenant_id;\n          RAISE EXCEPTION USING\n            MESSAGE = ''Money for a credit bill is recorded as a payment. Take the '' || chr(8377)\n                      || to_char(v_cb_typed - v_cb_base, ''FM999999999990.00'') || '' on ''\n                      || v_cb_who || ''''''s page (Collect payment), then edit the bill.'',\n            HINT = ''CREDIT_PAID_IS_PAYMENTS'';\n        ELSIF v_cb_typed < v_cb_base THEN\n          PERFORM set_config(''app.edit_sale_paid_kept'', v_cb_base::text, true);\n        END IF;\n      END IF;\n    END;\n    v_paid := CASE WHEN UPPER(COALESCE(v_sale."paymentMethod", ''CASH'')) = ''CREDIT''\n                   THEN LEAST(v_total_rounded, GREATEST(0, ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2)))\n                   ELSE 0 END;\n    v_status := CASE WHEN v_paid >= v_total_rounded AND v_total_rounded > 0 THEN ''PAID''\n                     WHEN v_paid > 0 THEN ''PARTIAL'' ELSE ''UNPAID'' END;\n    v_outstanding := GREATEST(0, v_total_rounded - v_paid);\n  END IF;\n',
    'credit_paid');

  v_def := pg_temp.sw_20270236(v_def,
    E'  PERFORM public.write_sale_lines(p_id, v_tenant_id, p_items);\n',
    E'  PERFORM public.write_sale_lines(p_id, v_tenant_id, p_items);\n  -- credit_bill_paid_is_replay_owned (20270236): a bill holding money of its\n  -- own (till money, later collections: paid less client receipts) is not made\n  -- credit: a credit bill holds only the client''s payments, so that money left\n  -- the cash book, whatever was typed. One case stays allowed: a bill paid in\n  -- full at the till, sent with paid 0. That is what the web sends when a\n  -- credit sale was rung up as cash and only the method is corrected.\n  -- Here, after sale_edit_keeps_collections'' check (later collections: its\n  -- sentence wins when it is applied); a refusal rolls the whole edit back.\n  IF UPPER(COALESCE(p_payment_method, ''CASH'')) = ''CREDIT''\n     AND UPPER(COALESCE(v_sale."paymentMethod", ''CASH'')) <> ''CREDIT'' AND p_shop_id IS NOT NULL\n     AND EXISTS (SELECT 1 FROM public.clients WHERE id = p_shop_id AND tenant_id = v_tenant_id) THEN\n    DECLARE\n      v_cb_own NUMERIC := ROUND((COALESCE(v_sale."paidAmount", 0) - COALESCE(v_sale.receipt_paid, 0))::numeric, 2);\n      v_cb_coll NUMERIC;\n    BEGIN\n      SELECT COALESCE(SUM(CASE WHEN note = ''Collection reversed'' THEN -amount ELSE amount END), 0) INTO v_cb_coll\n        FROM public.account_transactions\n       WHERE ref_type = ''SALE'' AND ref_id = p_id AND tenant_id = v_tenant_id\n         AND note IN (''Collection on sale'', ''Collection reversed'');\n      IF v_cb_own > 0\n         AND NOT (COALESCE(p_paid_amount, -1) = 0 AND v_cb_coll = 0 AND COALESCE(v_sale.receipt_paid, 0) = 0\n                  AND v_cb_own >= ROUND(COALESCE(v_sale."totalAmount", 0)::numeric, 2)) THEN\n        RAISE EXCEPTION USING\n          MESSAGE = chr(8377) || to_char(v_cb_own, ''FM999999999990.00'')\n                    || CASE WHEN v_cb_coll > 0 THEN '' was already collected on this bill.''\n                            ELSE '' was already taken at the counter on this bill.'' END\n                    || '' A credit bill cannot hold counter money: keep the payment method as it is (the rest stays owed).''\n                    || CASE WHEN v_cb_coll > 0 THEN ''''\n                            ELSE '' Only if the money was given back: save the bill with Received 0 first, then make it credit.'' END,\n          HINT = ''TILL_MONEY_ON_BILL'';\n      END IF;\n    END;\n  END IF;\n',
    'till_money');

  -- Same arguments and return type: CREATE OR REPLACE keeps the grants
  -- and adds no overload.
  EXECUTE v_def;
  DROP FUNCTION pg_temp.sw_20270236(text, text, text, text);
  NOTIFY pgrst, 'reload schema';

  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname = 'edit_sale' AND prosrc LIKE '%20270236%' AND prosrc LIKE '%TILL_MONEY_ON_BILL%') <> 1 THEN
    RAISE EXCEPTION '20270236: self-check failed';
  END IF;
END
$mig$;
