-- A voided bill takes its returns out of the books
-- ============================================================================
--
-- PREPARED ONLY. Touches the profit report, so it waits for the owner's yes.
-- Apply after 20270161 (which stops a return being recorded or undone on a
-- voided bill; a bill can still be voided AFTER a return).
--
-- The fault (fixture return-15-RECORDED): a bill is voided after part of it
-- was returned.
--   * get_pl_ranged drops the voided bill (revenue, GST, cost) but keeps its
--     return, so the period shows minus the return's revenue and minus the
--     cost the return carries: profit moves by a bill that no longer exists.
--   * The GL does the same: gl_post_sale_row drops the bill's SALE journal
--     on void, but the SALE_RETURN journal (Dr 4000/2200, Cr 1100 or 1000,
--     Dr 1200 / Cr 5000) stays.
--
-- The change, one rule for both surfaces:
--   * sale_void_for_books(tenant, sale_id): true when the bill exists and is
--     voided by the same test gl_post_sale_row and get_pl_ranged already use
--     to drop a bill (voided_at set, or status / "paymentStatus" in VOIDED,
--     VOID, CANCELLED, FAILED, REFUNDED). A deleted bill is NOT counted here:
--     delete_sale refuses a bill with a return (20270134), and production has
--     no live return on a deleted bill.
--   * get_pl_ranged: the returns CTE skips a return whose bill is voided.
--     Nothing else in the function moves; the sales CTE, the cost rule (stored
--     "totalCogs" in full, return lines' quantity x cost_price), expenses and
--     the rounding are as they were.
--   * gl_post_sales_return_row(sales_returns): the body of the
--     gl_post_sales_returns trigger, moved out unchanged so it can be called
--     for one row, plus one test: a return whose bill is voided has its
--     journal dropped and no new one posted.
--   * gl_post_sales_returns: calls it (DELETE still just drops the journal).
--   * gl_post_sales: when an UPDATE flips a bill between counted and voided,
--     every return of the bill is re-posted through gl_post_sales_return_row,
--     so a void drops the return journals and an unvoid puts them back.
--
-- NOT changed: how a sale is costed (FIFO + costPrice fallback, "totalCogs"),
-- how a return is costed (20270117, cost_price on the return lines), FIFO,
-- recompute_product_cost, the cash book, client balances, the GST readers
-- (gst_outward_rows) and the AI readers. Same signatures for the three
-- existing functions (CREATE OR REPLACE keeps owner and grants); the two new
-- ones are new names (no overload) and are closed like gl_post_sale_row:
-- only postgres and service_role may execute them.
--
-- Rows already written: production had 0 live returns on a voided bill
-- (6 voided bills, 16 live returns, no overlap, 7 Dec 2026). This migration
-- refuses to run if any exist, so a GL change to old rows stays a separate,
-- reviewed step. With none, no journal moves; the closing check proves it.
--
-- Undo (one statement): put back the three bodies saved in
-- snap.void_return_fn_defs_20270167, then drop the two new functions.
--   DO $u$ DECLARE r record; BEGIN
--     FOR r IN SELECT def FROM snap.void_return_fn_defs_20270167 LOOP EXECUTE r.def; END LOOP;
--     DROP FUNCTION public.gl_post_sales_return_row(public.sales_returns);
--     DROP FUNCTION public.sale_void_for_books(uuid, text);
--   END $u$;

DO $pre$
DECLARE r record; n int;
BEGIN
  IF public.is_restoring() THEN
    RAISE EXCEPTION '20270167 refused: a shop restore is running';
  END IF;
  FOR r IN SELECT * FROM (VALUES
      ('public.get_pl_ranged(uuid,date,date)', '9c2777f1b0b0c50724745e770324cc9c'),
      ('public.gl_post_sales()',               '8d947881d5bd421becc7074ceec2c1a5'),
      ('public.gl_post_sales_returns()',       'c13990b73488a3983fdfb954903a095b')) v(sig, m) LOOP
    IF to_regprocedure(r.sig) IS NULL
       OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(r.sig)) IS DISTINCT FROM r.m THEN
      RAISE EXCEPTION '% is missing or not the production body this was written against; re-read it before applying', r.sig;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname IN ('get_pl_ranged', 'gl_post_sales', 'gl_post_sales_returns')) <> 3 THEN
    RAISE EXCEPTION 'one of the three has more than one signature: resolve that first';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname IN ('sale_void_for_books', 'gl_post_sales_return_row')) THEN
    RAISE EXCEPTION 'sale_void_for_books or gl_post_sales_return_row already exists';
  END IF;

  SELECT count(*) INTO n
    FROM public.sales_returns sr JOIN public.sales s ON s.id = sr.sale_id AND s.tenant_id = sr.tenant_id
   WHERE s.voided_at IS NOT NULL
      OR upper(COALESCE(s.status, ''))          IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
      OR upper(COALESCE(s."paymentStatus", '')) IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED');
  IF n <> 0 THEN
    RAISE EXCEPTION '20270167 refused: % return(s) already sit on a voided bill; their journals would move. Review them first', n;
  END IF;

  -- The whole GL, to prove no journal moves.
  CREATE TEMP TABLE void_0167_before ON COMMIT DROP AS
  SELECT md5(COALESCE(string_agg(l.id::text || ':' || l.debit::text || ':' || l.credit::text, ',' ORDER BY l.id), '')) AS gl_hash,
         count(*) AS gl_rows
    FROM public.gl_lines l WHERE l.deleted_at IS NULL;
END
$pre$;

-- The three bodies as they are, for the undo.
CREATE TABLE snap.void_return_fn_defs_20270167 AS
SELECT p.oid::regprocedure::text AS sig, pg_get_functiondef(p.oid) AS def
  FROM pg_proc p
 WHERE p.pronamespace = 'public'::regnamespace
   AND p.proname IN ('get_pl_ranged', 'gl_post_sales', 'gl_post_sales_returns');
INSERT INTO snap.registry (table_name, reason, row_count, expires_at)
VALUES ('void_return_fn_defs_20270167',
        '20270167: get_pl_ranged, gl_post_sales, gl_post_sales_returns before a voided bill dropped its returns (undo source)',
        3, NULL);

-- ---------------------------------------------------------------------------
-- One test of "this bill is voided", the one the books already drop a bill by.
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.sale_void_for_books(p_tenant_id uuid, p_sale_id text)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $function$
  -- Same set as gl_post_sale_row and get_pl_ranged's sales CTE. Keep them the same.
  SELECT EXISTS (
    SELECT 1 FROM public.sales s
     WHERE s.tenant_id = p_tenant_id AND s.id = p_sale_id
       AND (s.voided_at IS NOT NULL
            OR upper(COALESCE(s.status, ''))          IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
            OR upper(COALESCE(s."paymentStatus", '')) IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')))
$function$;

REVOKE ALL ON FUNCTION public.sale_void_for_books(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.sale_void_for_books(uuid, text) TO service_role;

-- ---------------------------------------------------------------------------
-- One return's journal. gl_post_sales_returns' body, NEW -> r, plus the void test.
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.gl_post_sales_return_row(r public.sales_returns)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_total numeric; v_journal_id uuid;
  v_tax_mode text; v_gst numeric := 0; v_cogs numeric := 0; v_net numeric;
  v_credit_acct text; v_date date;
BEGIN
  PERFORM public.gl_drop_source_journal(r.tenant_id, 'SALE_RETURN', r.id::text);

  -- 20270167: the bill was voided, so its return is out of the books with it
  -- (gl_post_sale_row dropped the bill's own journal). An unvoid re-posts it.
  IF r.sale_id IS NOT NULL AND public.sale_void_for_books(r.tenant_id, r.sale_id) THEN
    RETURN;
  END IF;

  v_total := COALESCE(r.total_amount, 0);
  IF v_total = 0 THEN RETURN; END IF;

  BEGIN
    v_date := COALESCE(r.date::date, CURRENT_DATE);
  EXCEPTION WHEN OTHERS THEN
    v_date := CURRENT_DATE;
  END;

  SELECT COALESCE(bp.tax_mode, 'EXCLUSIVE') INTO v_tax_mode
    FROM public.business_profile bp WHERE bp.tenant_id = r.tenant_id;

  v_gst := public.sales_return_gst_amount(r.id, r.tenant_id, v_tax_mode, v_total);

  -- The cost is READ, never recomputed. cost_price was recorded at the moment
  -- of return precisely so it cannot drift away from what the P&L reports.
  SELECT COALESCE(SUM(si.quantity * COALESCE(si.cost_price, 0)), 0)
    INTO v_cogs
    FROM public.sales_return_items si
   WHERE si.return_id = r.id AND si.deleted_at IS NULL;
  v_cogs := ROUND(v_cogs, 2);

  v_net := v_total - v_gst;

  v_credit_acct := CASE WHEN r.client_id IS NOT NULL AND r.client_id <> '' THEN '1100' ELSE '1000' END;

  INSERT INTO public.gl_journals (tenant_id, date, reference_type, reference_id, description)
  VALUES (r.tenant_id, v_date, 'SALE_RETURN', r.id::text, 'Sales return posting') RETURNING id INTO v_journal_id;

  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
  VALUES (r.tenant_id, v_journal_id, public.gl_account_id(r.tenant_id,'4000'), v_net);
  IF v_gst > 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
    VALUES (r.tenant_id, v_journal_id, public.gl_account_id(r.tenant_id,'2200'), v_gst);
  END IF;
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
  VALUES (r.tenant_id, v_journal_id, public.gl_account_id(r.tenant_id, v_credit_acct), v_total);
  IF v_cogs > 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
    VALUES (r.tenant_id, v_journal_id, public.gl_account_id(r.tenant_id,'1200'), v_cogs);
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (r.tenant_id, v_journal_id, public.gl_account_id(r.tenant_id,'5000'), v_cogs);
  END IF;
END;
$function$;

REVOKE ALL ON FUNCTION public.gl_post_sales_return_row(public.sales_returns) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.gl_post_sales_return_row(public.sales_returns) TO service_role;

-- ---------------------------------------------------------------------------
-- The return trigger: same events, the posting now in gl_post_sales_return_row.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.gl_post_sales_returns()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'DELETE' THEN
    PERFORM public.gl_drop_source_journal(OLD.tenant_id, 'SALE_RETURN', OLD.id::text);
    RETURN OLD;
  END IF;

  -- Drops the journal, then posts it again unless the total is 0 or (20270167)
  -- the bill is voided.
  PERFORM public.gl_post_sales_return_row(NEW);
  RETURN NEW;
END;
$function$;

-- ---------------------------------------------------------------------------
-- The sale trigger: a void or unvoid re-posts the bill's returns.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.gl_post_sales()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_ret public.sales_returns;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;
  IF TG_OP = 'DELETE' THEN
    PERFORM public.gl_drop_source_journal(OLD.tenant_id, 'SALE', OLD.id::text);
    RETURN OLD;
  END IF;
  IF TG_OP = 'UPDATE'
     AND NEW."totalAmount" IS NOT DISTINCT FROM OLD."totalAmount"
     AND NEW."totalCogs"   IS NOT DISTINCT FROM OLD."totalCogs"
     AND NEW.date          IS NOT DISTINCT FROM OLD.date
     AND NEW.items::text   IS NOT DISTINCT FROM OLD.items::text
     AND (NEW.deleted_at IS NULL) = (OLD.deleted_at IS NULL)
     AND (NEW.voided_at  IS NULL) = (OLD.voided_at  IS NULL)
     AND upper(COALESCE(NEW.status, '')) IS NOT DISTINCT FROM upper(COALESCE(OLD.status, ''))
     AND (upper(COALESCE(NEW."paymentStatus", '')) IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED'))
       = (upper(COALESCE(OLD."paymentStatus", '')) IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED'))
  THEN
    RETURN NEW;
  END IF;
  PERFORM public.gl_post_sale_row(NEW);

  -- 20270167: the bill moved between counted and voided (sale_void_for_books'
  -- test), so its returns follow it out of, or back into, the books.
  IF TG_OP = 'UPDATE'
     AND (OLD.voided_at IS NOT NULL
          OR upper(COALESCE(OLD.status, ''))          IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
          OR upper(COALESCE(OLD."paymentStatus", '')) IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED'))
     IS DISTINCT FROM
         (NEW.voided_at IS NOT NULL
          OR upper(COALESCE(NEW.status, ''))          IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
          OR upper(COALESCE(NEW."paymentStatus", '')) IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED'))
  THEN
    FOR v_ret IN SELECT * FROM public.sales_returns
                  WHERE tenant_id = NEW.tenant_id AND sale_id = NEW.id ORDER BY id LOOP
      PERFORM public.gl_post_sales_return_row(v_ret);
    END LOOP;
  END IF;
  RETURN NEW;
END
$function$;

-- ---------------------------------------------------------------------------
-- The P&L: one line added to the returns CTE.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_pl_ranged(p_tenant_id uuid, p_from date, p_to date)
 RETURNS TABLE(revenue_net numeric, output_gst numeric, cogs numeric, returns_total numeric, expenses numeric, gross_profit numeric, net_profit numeric)
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE v_tax_mode text;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  SELECT COALESCE(tax_mode,'EXCLUSIVE') INTO v_tax_mode
    FROM public.business_profile WHERE tenant_id = p_tenant_id;

  RETURN QUERY
  WITH sale_gst AS (
    -- The GST rule is NOT restated here any more; it is called. The join to
    -- sale_items and the GROUP BY went with it.
    SELECT sr.id, sr.gross, sr.ic,
           public.sale_gst_amount(sr.id, v_tax_mode, sr.gross) AS ig
    FROM (
      SELECT s.id, s."totalAmount" AS gross, COALESCE(s."totalCogs",0) AS ic
      FROM public.sales s
      WHERE s.tenant_id = p_tenant_id AND s.deleted_at IS NULL
        AND s.voided_at IS NULL
        -- Identical to gl_post_sales's exclusion set. Keep them the same.
        AND upper(COALESCE(s.status,''))          NOT IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
        AND upper(COALESCE(s."paymentStatus",'')) NOT IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
        AND s.date::date BETWEEN p_from AND p_to
    ) sr
  ),
  agg AS (
    SELECT COALESCE(SUM(gross),0) AS rev_gross,
           COALESCE(SUM(ig),0)    AS tgst,
           -- In full. Was ic * (gross - ig) / gross.
           COALESCE(SUM(ic),0)    AS tcogs
    FROM sale_gst
  ),
  ret AS (
    SELECT COALESCE(SUM(rg.gross),0) AS tret_gross,
           COALESCE(SUM(rg.rgst),0)  AS tret_gst,
           -- In full. Was rcogs * (gross - rgst) / gross.
           COALESCE(SUM(rg.rcogs),0) AS tret_cogs
    FROM (
      SELECT r.id, r.total_amount AS gross,
        public.sales_return_gst_amount(r.id, p_tenant_id, v_tax_mode, r.total_amount) AS rgst,
        (SELECT COALESCE(SUM(si.quantity * COALESCE(si.cost_price,0)), 0)
           FROM public.sales_return_items si
          WHERE si.return_id = r.id AND si.deleted_at IS NULL) AS rcogs
      FROM public.sales_returns r
      -- The ledger drops a deleted return's journal; the P&L must drop the
      -- return. Same rows excluded on both surfaces.
      WHERE r.tenant_id = p_tenant_id AND r.deleted_at IS NULL
        AND r.date::date BETWEEN p_from AND p_to
        -- 20270167: a voided bill's return goes with the bill, as in the GL.
        AND NOT (r.sale_id IS NOT NULL AND public.sale_void_for_books(p_tenant_id, r.sale_id))
    ) rg
  ),
  exp AS (
    SELECT COALESCE(SUM(amount),0) AS texp
    FROM public.expenses
    WHERE tenant_id = p_tenant_id AND deleted_at IS NULL
      AND COALESCE(exclude_from_pl, false) = false
      AND date::date BETWEEN p_from AND p_to
  )
  SELECT
    ROUND(a.rev_gross - a.tgst - (r.tret_gross - r.tret_gst), 2),
    ROUND(a.tgst - r.tret_gst, 2),
    ROUND(a.tcogs - r.tret_cogs, 2),
    ROUND(r.tret_gross, 2),
    ROUND(e.texp, 2),
    ROUND((a.rev_gross - a.tgst - (r.tret_gross - r.tret_gst)) - (a.tcogs - r.tret_cogs), 2),
    ROUND((a.rev_gross - a.tgst - (r.tret_gross - r.tret_gst)) - (a.tcogs - r.tret_cogs) - e.texp, 2)
  FROM agg a, ret r, exp e;
END;
$function$;

DO $post$
DECLARE r record; b record;
BEGIN
  -- Exactly one signature each, nobody but postgres/service_role on the new
  -- two, signed-in users keep get_pl_ranged, nobody gains PUBLIC or anon.
  FOR r IN SELECT * FROM (VALUES
      ('get_pl_ranged', true), ('gl_post_sales', false), ('gl_post_sales_returns', false),
      ('sale_void_for_books', false), ('gl_post_sales_return_row', false)) v(n, signed_in) LOOP
    IF (SELECT count(*) FROM pg_proc WHERE proname = r.n AND pronamespace = 'public'::regnamespace) <> 1 THEN
      RAISE EXCEPTION '%: not exactly one signature', r.n;
    END IF;
    IF EXISTS (SELECT 1 FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
                WHERE p.proname = r.n AND p.pronamespace = 'public'::regnamespace
                  AND a.privilege_type = 'EXECUTE'
                  AND (a.grantee = 0 OR a.grantee = (SELECT oid FROM pg_roles WHERE rolname = 'anon'))) THEN
      RAISE EXCEPTION '%: PUBLIC or anon may execute it', r.n;
    END IF;
    IF has_function_privilege('authenticated',
         (SELECT oid FROM pg_proc WHERE proname = r.n AND pronamespace = 'public'::regnamespace), 'EXECUTE')
       IS DISTINCT FROM r.signed_in THEN
      RAISE EXCEPTION '%: signed-in EXECUTE is not %', r.n, r.signed_in;
    END IF;
  END LOOP;
  IF NOT (SELECT prosecdef FROM pg_proc WHERE proname = 'gl_post_sales_return_row' AND pronamespace = 'public'::regnamespace) THEN
    RAISE EXCEPTION 'gl_post_sales_return_row is not SECURITY DEFINER';
  END IF;

  -- No journal moved.
  SELECT * INTO b FROM void_0167_before;
  IF (SELECT md5(COALESCE(string_agg(l.id::text || ':' || l.debit::text || ':' || l.credit::text, ',' ORDER BY l.id), ''))
        FROM public.gl_lines l WHERE l.deleted_at IS NULL) IS DISTINCT FROM b.gl_hash THEN
    RAISE EXCEPTION '20270167: the GL changed while only functions were replaced';
  END IF;
END
$post$;

NOTIFY pgrst, 'reload schema';
