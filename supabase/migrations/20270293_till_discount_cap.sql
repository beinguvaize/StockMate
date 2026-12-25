-- ============================================================================
-- A till bill whose discount is all of its goods comes to exactly 0
-- ============================================================================
--
-- With GST, till_bill_totals could give such a bill a total of -0.01, which the
-- server refuses. Two ways led there:
--   1. the discount was capped at the goods ROUNDED to paise: goods of 2.675,
--      discount 2.68. Without GST the cap was already the exact goods.
--   2. each line's share of the discount is rounded to paise. Four lines of
--      10.005 at 28% and one of 10.00 at 0%, all discounted, exclusive: the
--      first four end half a paisa below zero and the GST at -0.0056.
--   3. (0.01 instead of -0.01) the goods are a fraction of a paisa more than
--      the discount: goods of 4.444868, discount 4.44. That fraction was taxed.
-- Now the cap is the exact goods in every tax mode, and a discount equal to
-- the goods, exact or rounded to paise, means GST 0 and total 0.
--
-- A bill whose discount is less than its rounded goods gets the same figures as
-- before.
--
-- HELD: the till works the same figures out itself (desktop-rs/core/src/bill.rs,
-- server_rule). Both change together.
-- No signature changes. Undo: supabase/tests/till_discount_cap_undo.sql
-- ============================================================================
DO $patch$
DECLARE
  v_fn  regprocedure := to_regprocedure('public.till_bill_totals(jsonb,numeric,text)');
  v_src text;
  v_def text;
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = v_fn;
  IF md5(v_src) IS DISTINCT FROM '928e5a8057951939a253b69a0c80a367' THEN
    RAISE EXCEPTION '20270293: till_bill_totals is not the body this was written against; nothing changed';
  END IF;
  v_def := replace(pg_get_functiondef(v_fn), '0), ROUND(v_sub, 2));', '0), v_sub);  -- 20270293: the exact goods');
  v_def := replace(v_def, 'CASE WHEN gr[i] <= 0 THEN 0', 'CASE WHEN gr[i] <= 0 OR (d > 0 AND d >= LEAST(v_sub, ROUND(v_sub, 2))) THEN 0  -- 20270293: nothing left to tax');
  EXECUTE v_def;
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = v_fn;
  IF md5(v_src) <> 'c284ccf4c70e0fa32bc8242cd8610483' THEN
    RAISE EXCEPTION '20270293: till_bill_totals did not come out as expected (%); nothing changed', md5(v_src);
  END IF;
END
$patch$;
