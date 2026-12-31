-- ==============================================================
-- 20270255  A voided bill takes its money out of the cash book
-- ==============================================================
-- Before: void_sale sets voided_at (and status, paymentStatus) only, and
-- post_sale_to_ledger looks at deleted_at, never at voided_at. A bill that
-- took money and was voided but not deleted kept its SALE rows: the Day Book
-- and the account balance still held money of a bill that no longer counts.
-- Deleting a bill has always removed them.
--
-- The books (GL) had half of it: the void drops the bill's SALE journal
-- (Dr Receivables / Cr Sales, GST), but each cash row has its own
-- SALE_RECEIPT journal (Dr Cash / Cr Receivables), and that one stayed. Cash
-- was too high and Receivables too low by the same amount. trg_gl_sale_receipts
-- drops and posts that journal with its cash row, so nothing changes in the
-- GL functions: with the row gone the journal goes, with the row back it is
-- back. Cash book and GL move together, and no payment rewrites a sale journal.
--
-- After:
--   void     the bill's SALE rows leave the cash book, as for a delete. They
--            are kept, whole, on the bill: sales.void_cash_rows.
--   un-void  the same rows come back: same id, date, account, method, amount,
--            note. Then the bill's paid money is compared with what the cash
--            book holds, and only a difference is posted, by the code that
--            was already there.
--
-- Why kept and put back, and not posted again from the bill: a bill can hold
-- several rows. 'Collection on sale' rows carry the day, method and account
-- the money really came in on, which is written nowhere else. One new row
-- from paidAmount would move a collection of the 12th, in the bank, to the
-- till on the 10th: two days wrong, and a bank balance.
--
-- Why on the bill and not in a table of its own: it travels with the bill in
-- a backup and a restore, and an older backup without the column still
-- restores (it reads as NULL). A new shop table would make every older backup
-- of a shop with a voided bill refuse to restore.
--
-- The column belongs to trg_sales_void_cash_rows: whatever a client sends for
-- it is ignored, so nobody can hand the un-void rows of their own.
--
-- Also:
--   * An un-void that sets paid below the money collected later is refused
--     (PAID_BELOW_COLLECTED, the sentence and hint of 20270228 / 20270229,
--     whose own check reads the cash book and would find it empty here).
--   * While a bill is voided, an edit of its date, method or paid no longer
--     posts its money again. Money taken on it is still booked, as today
--     (20270240 refuses it).
--   * A bill voided before this keeps its rows until it is un-voided or
--     deleted: nothing stored is rewritten. The un-void finds them there and
--     does not double them. The NOTICE below counts such bills.
--
-- A void changes the day the money was booked on, closed or not, exactly as
-- deleting the bill does.
--
-- Not touched: void_sale, unvoid_sale, till_void_sale, GL / P&L functions,
-- profit / COGS, client receipts (client_payments), refunds, offline-sales
-- code. No signature changes. Both triggers stand aside while a shop is
-- restored (is_restoring()).
--
-- Order: works before or after 20270225, 20270229 and 20270230 (own anchors).
-- Atomic: one DO statement. A second apply is refused.
-- Undo: supabase/tests/void_takes_its_cash_rows_undo.sql

DO $mig$
DECLARE
  v_def text;
  v_src text;
  v_n   int;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);

  IF EXISTS (SELECT 1 FROM information_schema.columns
              WHERE table_schema = 'public' AND table_name = 'sales' AND column_name = 'void_cash_rows') THEN
    RAISE EXCEPTION '20270255: already applied';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname = 'post_sale_to_ledger') <> 1 THEN
    RAISE EXCEPTION '20270255: expected exactly one post_sale_to_ledger';
  END IF;

  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.vc_swap(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION '20270255: anchor "%" found % times', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  -- ── the kept rows ─────────────────────────────────────────────────────────
  ALTER TABLE public.sales ADD COLUMN void_cash_rows jsonb;
  COMMENT ON COLUMN public.sales.void_cash_rows IS
    'The cash book rows (account_transactions, ref SALE) this bill had when it was voided; '
    'put back by an un-void, NULL otherwise. Written only by trg_sales_void_cash_rows (20270255).';

  EXECUTE $ddl$
    CREATE FUNCTION public.tg_sales_void_cash_rows()
     RETURNS trigger
     LANGUAGE plpgsql
     SECURITY DEFINER
     SET search_path TO 'public'
    AS $function$
    -- void_takes_its_cash_rows (20270255)
    BEGIN
      -- A restore puts back exactly what was saved.
      IF public.is_restoring() THEN
        RETURN NEW;
      END IF;
      IF TG_OP = 'INSERT' OR NEW.voided_at IS NULL THEN
        NEW.void_cash_rows := NULL;
      ELSIF OLD.voided_at IS NOT NULL THEN
        NEW.void_cash_rows := OLD.void_cash_rows;
      ELSE
        SELECT jsonb_agg(to_jsonb(a) ORDER BY a.date, a.created_at, a.id) INTO NEW.void_cash_rows
          FROM public.account_transactions a
         WHERE a.ref_type = 'SALE' AND a.ref_id = NEW.id AND a.tenant_id = NEW.tenant_id;
      END IF;
      RETURN NEW;
    END
    $function$
  $ddl$;
  REVOKE ALL ON FUNCTION public.tg_sales_void_cash_rows() FROM PUBLIC, anon, authenticated;
  CREATE TRIGGER trg_sales_void_cash_rows BEFORE INSERT OR UPDATE ON public.sales
    FOR EACH ROW EXECUTE FUNCTION public.tg_sales_void_cash_rows();

  -- ── post_sale_to_ledger ───────────────────────────────────────────────────
  v_def := pg_get_functiondef('public.post_sale_to_ledger()'::regprocedure);
  v_def := pg_temp.vc_swap(v_def,
    E'  v_coll_sum numeric;\nBEGIN\n',
    E'  v_coll_sum numeric;\n'
    '  v_posted   numeric;  -- 20270255\n'
    '  v_rows     int;\n'
    'BEGIN\n',
    'declare');
  v_def := pg_temp.vc_swap(v_def,
    E'                OR COALESCE(OLD.date,'''') <> COALESCE(NEW.date,'''');\n',
    E'                OR COALESCE(OLD.date,'''') <> COALESCE(NEW.date,'''');\n'
    '\n'
    '    -- void_takes_its_cash_rows (20270255)\n'
    '    IF NEW.voided_at IS NOT NULL THEN\n'
    '      IF OLD.voided_at IS NULL THEN\n'
    '        -- Voided now: its rows go, as for a delete. trg_sales_void_cash_rows\n'
    '        -- has just kept them on the bill.\n'
    '        DELETE FROM public.account_transactions a\n'
    '         WHERE a.ref_type = ''SALE'' AND a.ref_id = NEW.id AND a.tenant_id = NEW.tenant_id;\n'
    '        RETURN NEW;\n'
    '      END IF;\n'
    '      -- Still voided: nothing is posted again. Only money taken on it is booked.\n'
    '      -- (edit_sale''s mark of 20270225, spelled in two parts: that migration\n'
    '      -- looks for its name here to know whether it has run.)\n'
    '      IF v_edited OR v_delta <= 0 OR v_method = ''CREDIT''\n'
    '         OR COALESCE(current_setting(''app.'' || ''sale_edit'', true), '''') = ''on'' THEN\n'
    '        RETURN NEW;\n'
    '      END IF;\n'
    '    ELSIF OLD.voided_at IS NOT NULL THEN\n'
    '      -- Un-voided: the same rows come back, each on its own day, account and\n'
    '      -- method. updated_at is left to its trigger, so a copy that followed the\n'
    '      -- deletion takes them again.\n'
    '      INSERT INTO public.account_transactions\n'
    '      SELECT (jsonb_populate_record(NULL::public.account_transactions, r.x - ''updated_at'')).*\n'
    '        FROM jsonb_array_elements(COALESCE(OLD.void_cash_rows, ''[]''::jsonb)) AS r(x)\n'
    '      ON CONFLICT (id) DO NOTHING;\n'
    '\n'
    '      SELECT count(*),\n'
    '             COALESCE(SUM(CASE WHEN UPPER(COALESCE(a.direction, ''IN'')) = ''OUT'' THEN -a.amount ELSE a.amount END), 0),\n'
    '             COALESCE(SUM(CASE WHEN UPPER(COALESCE(a.direction, ''IN'')) = ''OUT'' THEN -a.amount ELSE a.amount END)\n'
    '                        FILTER (WHERE a.note IN (''Collection on sale'', ''Collection reversed'')), 0)\n'
    '        INTO v_rows, v_posted, v_coll_sum\n'
    '        FROM public.account_transactions a\n'
    '       WHERE a.ref_type = ''SALE'' AND a.ref_id = NEW.id AND a.tenant_id = NEW.tenant_id;\n'
    '\n'
    '      IF v_coll_sum > 0 AND (v_method = ''CREDIT'' OR v_amount < v_coll_sum) THEN\n'
    '        RAISE EXCEPTION USING\n'
    '          MESSAGE = ''PAID_BELOW_COLLECTED: This bill has '' || chr(8377)\n'
    '                    || to_char(v_coll_sum + COALESCE(NEW.receipt_paid, 0), ''FM999999999990.00'')\n'
    '                    || '' collected later; paid cannot go below that.'',\n'
    '          HINT = ''PAID_BELOW_COLLECTED'';\n'
    '      END IF;\n'
    '\n'
    '      -- From here the code below posts only what the cash book does not hold.\n'
    '      -- A bill with no rows (older than the cash book, or unpaid) goes by its\n'
    '      -- change of paid, as before.\n'
    '      IF v_rows > 0 THEN\n'
    '        v_delta  := v_amount - v_posted;\n'
    '        v_edited := v_edited OR v_method = ''CREDIT'';\n'
    '      END IF;\n'
    '    END IF;\n',
    'after v_edited');
  EXECUTE v_def;

  -- ── Self-check ────────────────────────────────────────────────────────────
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.post_sale_to_ledger()'::regprocedure;
  IF position('void_takes_its_cash_rows (20270255)' IN v_src) = 0
     OR position('public.is_restoring()' IN v_src) = 0
     OR position('public.is_restoring()' IN v_src) > position('20270255)' IN v_src)
     OR position('NEW.deleted_at IS NOT NULL' IN v_src) > position('20270255)' IN v_src) THEN
    RAISE EXCEPTION '20270255 self-check: restore and delete must stand before the void';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname IN ('post_sale_to_ledger', 'tg_sales_void_cash_rows')) <> 2 THEN
    RAISE EXCEPTION '20270255 self-check: an overload appeared';
  END IF;

  SELECT count(DISTINCT s.id) INTO v_n
    FROM public.sales s
    JOIN public.account_transactions a ON a.ref_type = 'SALE' AND a.ref_id = s.id AND a.tenant_id = s.tenant_id
   WHERE s.voided_at IS NOT NULL AND s.deleted_at IS NULL;
  RAISE NOTICE '20270255: % voided bill(s) already hold cash rows; not changed', v_n;

  DROP FUNCTION pg_temp.vc_swap(text, text, text, text);
END
$mig$;

NOTIFY pgrst, 'reload schema';
