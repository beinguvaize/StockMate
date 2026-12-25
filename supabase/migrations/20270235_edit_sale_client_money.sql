-- ==============================================================
-- 20270235  edit_sale_client_money
--
-- A client's CREDIT bill holds money that is not its own: what was paid at
-- the counter is booked as the client's payment ('CP-' || bill, 20270101,
-- unallocated) and older unallocated receipts are spread over credit bills
-- by age (_fifo_replay_client_payments). Both sit in the bill's paidAmount
-- but not in receipt_paid, and their cash-book row is the PAYMENT row.
-- edit_sale switching such a bill to CASH/UPI read that money as till money:
-- it posted it again ("POS sale (edited)") and the client's balance dropped
-- by it (DEV probe: 1000 credit bill, 200 at the counter -> cash: two cash
-- rows for the 200, owed 600 instead of 800). Same on main before 20270233.
--
-- Now refused, hint CLIENT_MONEY_ON_BILL, decided by the bill's OWN payment:
--   * a live 'CP-' || this bill (its money can sit on an older credit bill
--     by age, so the bill itself may show 0):
--     "Rs 300 was taken at the counter for this bill and is recorded as a
--      payment from <client> (CP-...). Delete that payment on the client's
--      page first, then make it a cash bill."
--   * else other payments' money on the bill (another bill's counter money
--     or an older receipt, spread by age): the sentence names them and the
--     way out:
--     "Rs X on this credit bill is <client>'s money from another payment:
--      paid at the counter for bill N. It sits here because this is the
--      oldest open credit bill. A cash bill cannot hold it: keep it a credit
--      bill, or delete that payment (CP-...) on the client's page first."
-- (delete_client_payment soft-deletes a payment; its triggers drop the cash
-- row and re-spread the client's money; the bill can then be switched.)
-- Money = paid - receipt_paid - net later collections ('Collection on sale'
-- less 'Collection reversed'). Unchanged: an unpaid credit bill -> cash, a
-- credit bill of no client (its counter money is on the bill only), credit
-- -> credit.
--
-- Anchored before the returns check, so it applies with or without
-- 20270233 / 20270234 in any order, and each undo stays exact.
-- 20270233 must not reach prod without this one.
-- Undo: supabase/tests/edit_sale_client_money_undo.sql (exact).
-- ==============================================================
DO $mig$
DECLARE
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname = 'edit_sale' AND prosrc LIKE '%20270235%') THEN
    RAISE EXCEPTION '20270235: already applied';
  END IF;
  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.sw_20270235(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION '%: anchor "%" found % times', '20270235', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_get_functiondef('public.edit_sale(text, jsonb, numeric, text, text, numeric, text, text, uuid, uuid, boolean, numeric)'::regprocedure);

  v_def := pg_temp.sw_20270235(v_def,
    E'  IF EXISTS (SELECT 1 FROM public.sales_returns WHERE sale_id = p_id AND tenant_id = v_tenant_id) THEN\n',
    E'  -- edit_sale_client_money (20270235): a client''s CREDIT bill made non-credit.\n  -- Money on a credit bill beyond its own receipts and later collections is\n  -- the client''s money booked as a payment: what was paid at the counter for\n  -- a bill (''CP-'' || bill, 20270101) and older unallocated receipts, spread\n  -- over the client''s credit bills by age. A non-credit bill reads it as till\n  -- money: the edit posted it again as a sale row and the client''s balance\n  -- dropped by it. Decided by the bill''s OWN payment first:\n  --   a live ''CP-'' || this bill exists -> refused, the sentence names it (its\n  --     money may sit on an older bill by age, so this bill can show 0);\n  --   else money of other payments on the bill -> refused, the sentence names\n  --     those payments and the way out (delete them on the client''s page).\n  -- An unpaid credit bill, a credit bill of no client, and credit -> credit\n  -- stay as they were.\n  IF UPPER(COALESCE(v_sale."paymentMethod", ''CASH'')) = ''CREDIT''\n     AND UPPER(COALESCE(p_payment_method, ''CASH'')) <> ''CREDIT''\n     AND v_sale."shopId" IS NOT NULL\n     AND EXISTS (SELECT 1 FROM public.clients WHERE id = v_sale."shopId" AND tenant_id = v_tenant_id) THEN\n    DECLARE\n      v_cm NUMERIC; v_cm_cp RECORD; v_cm_who TEXT; v_cm_src TEXT; v_cm_ids TEXT; v_cm_n BIGINT;\n    BEGIN\n      SELECT COALESCE(NULLIF(TRIM(name), ''''), ''the client'') INTO v_cm_who\n        FROM public.clients WHERE id = v_sale."shopId" AND tenant_id = v_tenant_id;\n      SELECT id, amount INTO v_cm_cp\n        FROM public.client_payments\n       WHERE id = ''CP-'' || p_id AND tenant_id = v_tenant_id AND deleted_at IS NULL;\n      IF FOUND THEN\n        RAISE EXCEPTION USING\n          MESSAGE = chr(8377) || to_char(v_cm_cp.amount, ''FM999999999990.00'')\n                    || '' was taken at the counter for this bill and is recorded as a payment from ''\n                    || v_cm_who || '' ('' || v_cm_cp.id || ''). Delete that payment on the client''''s page first,''\n                    || '' then make it a cash bill.'',\n          HINT = ''CLIENT_MONEY_ON_BILL'';\n      END IF;\n      SELECT ROUND((COALESCE(v_sale."paidAmount", 0) - COALESCE(v_sale.receipt_paid, 0)\n                    - COALESCE(SUM(CASE WHEN note = ''Collection reversed'' THEN -amount ELSE amount END), 0))::numeric, 2)\n        INTO v_cm\n        FROM public.account_transactions\n       WHERE ref_type = ''SALE'' AND ref_id = p_id AND tenant_id = v_tenant_id\n         AND note IN (''Collection on sale'', ''Collection reversed'');\n      IF v_cm > 0 THEN\n        SELECT string_agg(src, '', '' ORDER BY rn) FILTER (WHERE rn <= 3)\n               || CASE WHEN count(*) > 3 THEN '' and '' || (count(*) - 3) || '' more'' ELSE '''' END,\n               string_agg(id, '', '' ORDER BY rn) FILTER (WHERE rn <= 3)\n               || CASE WHEN count(*) > 3 THEN '' and '' || (count(*) - 3) || '' more'' ELSE '''' END,\n               count(*)\n          INTO v_cm_src, v_cm_ids, v_cm_n\n          FROM (SELECT row_number() OVER (ORDER BY cp.date, cp.created_at, cp.id) rn, cp.id,\n                       CASE WHEN cp.id LIKE ''CP-%''\n                            THEN ''paid at the counter for bill ''\n                                 || COALESCE((SELECT s.bill_no::text FROM public.sales s\n                                               WHERE s.id = substr(cp.id, 4) AND s.tenant_id = v_tenant_id),\n                                             substr(cp.id, 4))\n                            ELSE ''a receipt'' END AS src\n                  FROM public.client_payments cp\n                 WHERE cp.tenant_id = v_tenant_id AND cp.client_id = v_sale."shopId"\n                   AND cp.deleted_at IS NULL AND cp.allocated_to IS NULL) x;\n        RAISE EXCEPTION USING\n          MESSAGE = chr(8377) || to_char(v_cm, ''FM999999999990.00'')\n                    || '' on this credit bill is '' || v_cm_who || ''''''s money from ''\n                    || CASE WHEN COALESCE(v_cm_n, 0) > 1 THEN ''other payments: '' ELSE ''another payment: '' END\n                    || COALESCE(v_cm_src, ''an older payment'')\n                    || ''. It sits here because this is the oldest open credit bill.''\n                    || '' A cash bill cannot hold it: keep it a credit bill, or delete ''\n                    || CASE WHEN COALESCE(v_cm_n, 0) > 1 THEN ''those payments ('' ELSE ''that payment ('' END\n                    || COALESCE(v_cm_ids, ''-'') || '') on the client''''s page first.'',\n          HINT = ''CLIENT_MONEY_ON_BILL'';\n      END IF;\n    END;\n  END IF;\n  IF EXISTS (SELECT 1 FROM public.sales_returns WHERE sale_id = p_id AND tenant_id = v_tenant_id) THEN\n',
    'client_money');

  -- Same arguments and return type: CREATE OR REPLACE keeps the grants
  -- and adds no overload.
  EXECUTE v_def;
  DROP FUNCTION pg_temp.sw_20270235(text, text, text, text);
  NOTIFY pgrst, 'reload schema';

  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname = 'edit_sale' AND prosrc LIKE '%20270235%' AND prosrc LIKE '%CLIENT_MONEY_ON_BILL%') <> 1 THEN
    RAISE EXCEPTION '20270235: self-check failed';
  END IF;
END
$mig$;
