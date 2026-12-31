-- ==============================================================
-- 20270165  Input GST receivable: claimable purchase GST leaves Inventory
-- ==============================================================
-- Since 20270163 a purchase line's total_amount is what the supplier is
-- owed, GST included, and a line whose GST is claimed back is costed before
-- GST. gl_post_purchase_row still debited the whole total to 1200 Inventory,
-- so the claimable GST sat in Inventory and the books carried more stock than
-- the stock records.
--
-- ONE rule (owner, 7 Dec 2026): stock is costed before GST if and only if the
-- line's GST is posted here to 1250. Both read purchase_line_input_gst
-- (created by 20270163); this file has no condition of its own. After it, for
-- every line: Dr 1200 = quantity x unit cost + round-off.
--
-- What this does
--   * New account 1250 "Input GST Receivable" (ASSET, Current Assets,
--     DEBIT). 1300 is left alone (earmarked for staff advances).
--     Added for every shop now; new shops get it from
--     seed_tenant_chart_of_accounts; gl_input_gst_account() creates it on
--     first use for any shop that still lacks it.
--   * gl_post_purchase_row: Dr 1250 purchase_line_input_gst(line), Dr 1200
--     the rest of the total. That is the line's GST for a line saved under
--     20270163's meaning (prices_include_gst IS NOT NULL) whose saved verdict
--     says the GST is claimable (itc_eligible) with total > 0, else 0. Credits are
--     unchanged (Cash for what was paid at the counter, Payables the rest).
--     Every other line posts exactly as before: composition, unregistered and
--     no-GST shops, supplier with no GSTIN, lines with no GST, negative lines,
--     and every line saved before 20270163 (prices_include_gst NULL).
--   * gl_post_purchases re-posts when the tax on a line changes (GST added
--     later to a bill whose total stays the same), not only the total.
--
-- What it does not touch
--   * Profit / COGS: sales post COGS from sales.totalCogs, which this does
--     not read or write. Stock cost is 20270163's, and reads the same rule.
--   * Journals already posted: left alone, no back-fill. Every production
--     line has prices_include_gst NULL, so even a later re-post of an old line
--     posts as before.
--
-- Undo (in one transaction)
--   1. Re-create gl_post_purchase_row, gl_post_purchases and
--      seed_tenant_chart_of_accounts from
--      supabase/tests/prod_bodies_20261206/gl/*.def.sql.
--   2. Re-post the lines that used 1250, so their GST goes back to 1200:
--        SELECT public.gl_post_purchase_row(p) FROM public.purchases p
--         WHERE EXISTS (SELECT 1 FROM public.gl_lines l JOIN public.gl_journals j ON j.id = l.journal_id
--                        WHERE j.tenant_id = p.tenant_id AND j.reference_type = 'PURCHASE'
--                          AND j.reference_id = p.id::text AND l.account_id = public.gl_account_id(p.tenant_id, '1250'));
--   3. DELETE FROM public.gl_accounts a WHERE a.code = '1250'
--        AND NOT EXISTS (SELECT 1 FROM public.gl_lines l WHERE l.account_id = a.id);
--   4. DROP FUNCTION public.gl_input_gst_account(uuid);
--   (then 20270163's undo, if that is going too)
--
-- No signature changes: no new overloads, grants kept.

DO $pre$
DECLARE
  v_want jsonb := '{
    "gl_post_purchase_row": "0cf522bd2981e027c7cfb12cc50624bb",
    "gl_post_purchases": "a06d01c580d58ca24a5a26ceb9a2006f",
    "seed_tenant_chart_of_accounts": "ccb8317b0625615185b738bf7a533ebc",
    "gl_account_id": "ecc11dc4c28da0f97287e8435986835b",
    "gl_drop_source_journal": "babc418d823c477200bd092e58504fd9",
    "gl_txn_date": "87b2c426040dd974f0583d522ef870da",
    "gl_is_credit_purchase": "2cb42ada6e7f7d112b40dc1c12bffa48",
    "purchase_paid_at_counter": "8c57b40b21edd8fdc9c13273769ee7e5",
    "is_restoring": "3f9de2eeb72c30a9cd1e013c65703ad8",
    "purchase_line_input_gst": "875edb9074036d6b065547b5fa55285c",
    "purchase_line_stock_amount": "f48f4bf7256436fa06d8a093d016edee"
  }';
  v_name text; v_md5 text; v_n int; v_got text;
BEGIN
  FOR v_name, v_md5 IN SELECT key, value FROM jsonb_each_text(v_want) LOOP
    SELECT count(*), max(md5(pg_get_functiondef(p.oid))) INTO v_n, v_got
      FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname = v_name;
    IF v_n <> 1 THEN
      RAISE EXCEPTION '20270165: expected one %, found %', v_name, v_n;
    END IF;
    IF v_got <> v_md5 THEN
      RAISE EXCEPTION '20270165: % is not the definition this was written against (md5 %)', v_name, v_got;
    END IF;
  END LOOP;
  -- 20270163 first: the split reads prices_include_gst through
  -- purchase_line_input_gst (both pinned above).
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                  WHERE table_schema = 'public' AND table_name = 'purchases' AND column_name = 'prices_include_gst') THEN
    RAISE EXCEPTION '20270165: apply 20270163 first (purchases.prices_include_gst is missing)';
  END IF;
  IF to_regprocedure('public.gl_input_gst_account(uuid)') IS NOT NULL THEN
    RAISE EXCEPTION '20270165: gl_input_gst_account already exists';
  END IF;
  -- 1250 must be free in every shop's chart (or already be this account).
  IF EXISTS (SELECT 1 FROM public.gl_accounts WHERE code = '1250'
              AND (name <> 'Input GST Receivable' OR type::text <> 'ASSET')) THEN
    RAISE EXCEPTION '20270165: code 1250 is already used for another account';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_gl_purchases'
                  AND tgrelid = 'public.purchases'::regclass AND NOT tgisinternal) THEN
    RAISE EXCEPTION '20270165: trg_gl_purchases is not on purchases';
  END IF;
END
$pre$;

CREATE FUNCTION pg_temp.pgst_swap(p_src text, p_from text, p_to text, p_what text)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
BEGIN
  IF v_n <> 1 THEN
    RAISE EXCEPTION '20270165: anchor "%" found % times', p_what, v_n;
  END IF;
  RETURN replace(p_src, p_from, p_to);
END $$;

-- ── 1. The account, for every shop now ─────────────────────────────────────
INSERT INTO public.gl_accounts (tenant_id, code, name, type, category, normal_balance)
SELECT t.id, '1250', 'Input GST Receivable', 'ASSET', 'Current Assets', 'DEBIT'
  FROM public.tenants t
ON CONFLICT (tenant_id, code) DO NOTHING;

-- ── 2. ...and for any shop that lacks it when it is first needed ──────────
CREATE FUNCTION public.gl_input_gst_account(p_tenant_id uuid)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
-- input_gst_receivable_account (20270165)
DECLARE v_id uuid;
BEGIN
  v_id := public.gl_account_id(p_tenant_id, '1250');
  IF v_id IS NULL THEN
    INSERT INTO public.gl_accounts (tenant_id, code, name, type, category, normal_balance)
    VALUES (p_tenant_id, '1250', 'Input GST Receivable', 'ASSET', 'Current Assets', 'DEBIT')
    ON CONFLICT (tenant_id, code) DO NOTHING;
    v_id := public.gl_account_id(p_tenant_id, '1250');
  END IF;
  RETURN v_id;
END
$function$;
REVOKE ALL ON FUNCTION public.gl_input_gst_account(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.gl_input_gst_account(uuid) TO service_role;

-- ── 3. New shops ────────────────────────────────────────────────────────────
DO $seed$
DECLARE v_def text := pg_get_functiondef('public.seed_tenant_chart_of_accounts()'::regprocedure);
BEGIN
  v_def := pg_temp.pgst_swap(v_def,
    E'        (NEW.id, ''1200'', ''Inventory'', ''ASSET'', ''Current Assets'', ''DEBIT''),\n',
    E'        (NEW.id, ''1200'', ''Inventory'', ''ASSET'', ''Current Assets'', ''DEBIT''),\n'
    '        (NEW.id, ''1250'', ''Input GST Receivable'', ''ASSET'', ''Current Assets'', ''DEBIT''),\n',
    'seed 1200 row');
  EXECUTE v_def;
END
$seed$;

-- ── 4. The purchase journal ────────────────────────────────────────────────
-- Same signature, header, owner and grants; only the body changes.
CREATE OR REPLACE FUNCTION public.gl_post_purchase_row(p purchases)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- purchase_posts_what_was_paid (20270108)
-- input_gst_receivable_account (20270165)
DECLARE
  v_total numeric := COALESCE(p.total_amount, 0);
  v_journal_id uuid;
  v_paid numeric;
  v_itc numeric := 0;
  v_input_gst uuid;
BEGIN
  PERFORM public.gl_drop_source_journal(p.tenant_id, 'PURCHASE', p.id::text);
  IF p.deleted_at IS NOT NULL OR v_total = 0 THEN
    RETURN;
  END IF;
  -- Claimable GST goes to 1250 Input GST Receivable, not Inventory: the
  -- amount purchase_line_input_gst gives, the same rule that costs the stock
  -- before GST (20270163). Everything else posts the whole total to
  -- Inventory, as before.
  v_itc := public.purchase_line_input_gst(p);
  IF v_itc > 0 THEN
    v_input_gst := public.gl_input_gst_account(p.tenant_id);
  END IF;
  INSERT INTO public.gl_journals (tenant_id, date, reference_type, reference_id, description)
  VALUES (p.tenant_id, public.gl_txn_date(p.date, COALESCE(p.created_at::date, CURRENT_DATE)),
          'PURCHASE', p.id::text, 'Stock purchase')
  RETURNING id INTO v_journal_id;
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
  VALUES (p.tenant_id, v_journal_id, public.gl_account_id(p.tenant_id, '1200'), v_total - v_itc);
  IF v_itc > 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
    VALUES (p.tenant_id, v_journal_id, v_input_gst, v_itc);
  END IF;
  IF v_total < 0 THEN
    -- A negative line: as before, one credit line.
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (p.tenant_id, v_journal_id,
            public.gl_account_id(p.tenant_id, CASE WHEN public.gl_is_credit_purchase(p.payment_type) THEN '2000' ELSE '1000' END),
            v_total);
    RETURN;
  END IF;
  -- Cash for what was paid at the counter (the same figure the cash book
  -- posts), Payables for the rest. Later payments post Dr 2000 / Cr 1000 on
  -- their own journal (gl_post_supplier_payment_row).
  v_paid := public.purchase_paid_at_counter(p.tenant_id, p.id, p.total_amount, p.paid_amount, p.payment_type);
  IF v_paid > 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (p.tenant_id, v_journal_id, public.gl_account_id(p.tenant_id, '1000'), v_paid);
  END IF;
  IF v_total - v_paid > 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (p.tenant_id, v_journal_id, public.gl_account_id(p.tenant_id, '2000'), v_total - v_paid);
  END IF;
END
$function$;

-- ── 5. Re-post when the tax changes, not only the total ────────────────────
DO $trg$
DECLARE v_def text := pg_get_functiondef('public.gl_post_purchases()'::regprocedure);
BEGIN
  v_def := pg_temp.pgst_swap(v_def,
    E'     AND NEW.payment_type IS NOT DISTINCT FROM OLD.payment_type\n',
    E'     AND NEW.payment_type IS NOT DISTINCT FROM OLD.payment_type\n'
    '     -- 20270165: the tax decides how much goes to Input GST Receivable, so\n'
    '     -- GST added to a bill whose total stays the same re-posts it.\n'
    '     AND NEW.cgst_amount  IS NOT DISTINCT FROM OLD.cgst_amount\n'
    '     AND NEW.sgst_amount  IS NOT DISTINCT FROM OLD.sgst_amount\n'
    '     AND NEW.igst_amount  IS NOT DISTINCT FROM OLD.igst_amount\n'
    '     AND NEW.itc_eligible IS NOT DISTINCT FROM OLD.itc_eligible\n'
    '     AND NEW.prices_include_gst IS NOT DISTINCT FROM OLD.prices_include_gst\n',
    'trigger payment_type check');
  EXECUTE v_def;
END
$trg$;

-- ── Self-check, in this transaction ─────────────────────────────────────────
DO $post$
DECLARE v_src text; v_acl text;
BEGIN
  SELECT prosrc, proacl::text INTO v_src, v_acl FROM pg_proc WHERE oid = 'public.gl_post_purchase_row(purchases)'::regprocedure;
  -- ONE rule: the split is purchase_line_input_gst's amount, with no
  -- condition of its own that could drift from the stock cost.
  IF position('gl_input_gst_account' IN v_src) = 0 OR position('v_itc := public.purchase_line_input_gst(p);' IN v_src) = 0
     OR position('itc_eligible' IN v_src) > 0 OR position('prices_include_gst' IN v_src) > 0
     OR position('v_total - v_itc' IN v_src) = 0 THEN
    RAISE EXCEPTION '20270165 self-check: gl_post_purchase_row is not the new body';
  END IF;
  IF v_acl ~ '(^|[{,])=X' OR v_acl ~ 'anon=' OR v_acl ~ 'authenticated=' THEN
    RAISE EXCEPTION '20270165 self-check: gl_post_purchase_row grants changed: %', v_acl;
  END IF;
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.gl_post_purchases()'::regprocedure;
  IF position('NEW.itc_eligible IS NOT DISTINCT FROM OLD.itc_eligible' IN v_src) = 0
     OR position('public.is_restoring()' IN v_src) = 0 THEN
    RAISE EXCEPTION '20270165 self-check: gl_post_purchases lost the tax check or the restore guard';
  END IF;
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.seed_tenant_chart_of_accounts()'::regprocedure;
  IF position('''1250'', ''Input GST Receivable''' IN v_src) = 0 THEN
    RAISE EXCEPTION '20270165 self-check: new shops would not get 1250';
  END IF;
  IF EXISTS (SELECT 1 FROM public.tenants t WHERE public.gl_account_id(t.id, '1250') IS NULL) THEN
    RAISE EXCEPTION '20270165 self-check: a shop has no 1250 account';
  END IF;
  SELECT proacl::text INTO v_acl FROM pg_proc WHERE oid = 'public.gl_input_gst_account(uuid)'::regprocedure;
  IF v_acl IS NULL OR v_acl ~ '(^|[{,])=X' OR v_acl ~ 'anon=' OR v_acl ~ 'authenticated=' THEN
    RAISE EXCEPTION '20270165 self-check: gl_input_gst_account is open: %', v_acl;
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname IN ('gl_post_purchase_row', 'gl_post_purchases', 'seed_tenant_chart_of_accounts', 'gl_input_gst_account')) <> 4 THEN
    RAISE EXCEPTION '20270165 self-check: an overload appeared';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_gl_purchases' AND tgrelid = 'public.purchases'::regclass) THEN
    RAISE EXCEPTION '20270165 self-check: trg_gl_purchases is gone';
  END IF;
END
$post$;
