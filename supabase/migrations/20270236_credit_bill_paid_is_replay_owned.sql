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
-- Now a typed paid on a client's credit bill is ignored: the bill keeps the
-- paid it has (a bill made credit by this edit starts at 0) and the replay
-- sets it whenever the total, date, method or client changes. Money is
-- taken on Collect payment / Record payment. A credit bill of no client
-- (walk-in) is unchanged.
--
-- Anchored on a line every edit_sale since 20270107 has, so it applies with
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
    E'\n  END IF;\n  v_outstanding := GREATEST(0, v_total_rounded - v_paid);\n\n  -- credit_bill_paid_is_replay_owned (20270236): a client''s CREDIT bill holds\n  -- only what the client''s payments give it, and the replay\n  -- (_fifo_replay_client_payments) decides that: counter payments\n  -- (''CP-'' || bill) and older receipts spread over credit bills by age, new\n  -- receipts on the bills they name or by age. The paid typed on the edit\n  -- was written as is, and the sales trigger does not re-spread a credit bill\n  -- for a paid change: typed 300 on a bill whose counter money sits on an\n  -- older bill counted the 300 twice (the client''s balance dropped by it);\n  -- typed 0 (what the web sends for a credit bill) dropped money the bill\n  -- did hold. The typed paid is ignored: the bill keeps the paid it has (a\n  -- bill made credit by this edit starts at 0), and the replay sets it when\n  -- the total, date, method or client changes. Money is taken on Collect\n  -- payment / Record payment. A credit bill of no client is unchanged.\n  IF UPPER(COALESCE(p_payment_method, ''CASH'')) = ''CREDIT'' AND p_shop_id IS NOT NULL\n     AND EXISTS (SELECT 1 FROM public.clients WHERE id = p_shop_id AND tenant_id = v_tenant_id) THEN\n    v_paid := CASE WHEN UPPER(COALESCE(v_sale."paymentMethod", ''CASH'')) = ''CREDIT''\n                   THEN LEAST(v_total_rounded, GREATEST(0, ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2)))\n                   ELSE 0 END;\n    v_status := CASE WHEN v_paid >= v_total_rounded AND v_total_rounded > 0 THEN ''PAID''\n                     WHEN v_paid > 0 THEN ''PARTIAL'' ELSE ''UNPAID'' END;\n    v_outstanding := GREATEST(0, v_total_rounded - v_paid);\n  END IF;\n',
    'credit_paid');

  -- Same arguments and return type: CREATE OR REPLACE keeps the grants
  -- and adds no overload.
  EXECUTE v_def;
  DROP FUNCTION pg_temp.sw_20270236(text, text, text, text);
  NOTIFY pgrst, 'reload schema';

  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname = 'edit_sale' AND prosrc LIKE '%20270236%') <> 1 THEN
    RAISE EXCEPTION '20270236: self-check failed';
  END IF;
END
$mig$;
