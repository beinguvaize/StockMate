-- ============================================================================
-- A return worth 0.00 puts its cost back in the ledger too
-- ============================================================================
--
-- NOT APPLIED. On its own, right before 20270253.
--
-- A return can be worth 0.00 while its goods have a cost: the bill has nothing left to
-- give back, or nothing was paid on it. The stock goes back and the profit report takes
-- the cost off, but gl_post_sales_return_row stopped at a total of 0, so the ledger kept
-- the cost of goods. The two reports then differ by that cost.
--
-- Now such a return posts a journal with the cost only: stock (1200) debit, cost of goods
-- (5000) credit. No revenue, GST, cash or customer line. The cost is the one stored on the
-- return's lines, read exactly as before; nothing about how it is worked out changes.
--
-- As before: any other return, line for line; a return of 0.00 without a cost (no journal);
-- a voided bill's return (none, and back again on an unvoid). A restore still posts nothing
-- (the triggers that call this function stand aside).
-- Returns already stored are not posted by this step.
--
-- One function body changes; signature, owner and grants stay.
-- Undo: supabase/tests/zero_return_cost_undo.sql
-- ============================================================================
DO $patch$
DECLARE
  v_fn  regprocedure := to_regprocedure('public.gl_post_sales_return_row(public.sales_returns)');
  v_def text;
  v_p   text[];
BEGIN
  PERFORM set_config('lock_timeout', '5s', true);
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_fn) IS DISTINCT FROM '5b2c26ccc7b522bf19261c77636f2009' THEN
    RAISE EXCEPTION '20270301: gl_post_sales_return_row is not the body this was written against; nothing changed';
  END IF;
  v_def := pg_get_functiondef(v_fn);
  FOREACH v_p SLICE 1 IN ARRAY ARRAY[
    ARRAY[$a$  v_total := COALESCE(r.total_amount, 0);
  IF v_total = 0 THEN RETURN; END IF;
$a$,
          $b$  v_total := COALESCE(r.total_amount, 0);
$b$],
    ARRAY[$a$  v_cogs := ROUND(v_cogs, 2);
$a$,
          $b$  v_cogs := ROUND(v_cogs, 2);

  -- zero_return_cost (20270301): a return worth 0.00 still brought its goods back.
  -- Only the two cost lines are posted then; without a cost there is nothing to post.
  IF v_total = 0 AND v_cogs <= 0 THEN RETURN; END IF;
$b$],
    ARRAY[$a$  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
  VALUES (r.tenant_id, v_journal_id, public.gl_account_id(r.tenant_id,'4000'), v_net);
$a$,
          $b$  IF v_total <> 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
    VALUES (r.tenant_id, v_journal_id, public.gl_account_id(r.tenant_id,'4000'), v_net);
  END IF;
$b$],
    ARRAY[$a$  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
  VALUES (r.tenant_id, v_journal_id, public.gl_account_id(r.tenant_id, v_credit_acct), v_total);
$a$,
          $b$  IF v_total <> 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (r.tenant_id, v_journal_id, public.gl_account_id(r.tenant_id, v_credit_acct), v_total);
  END IF;
$b$]
  ] LOOP
    IF (length(v_def) - length(replace(v_def, v_p[1], ''))) / length(v_p[1]) <> 1 THEN
      RAISE EXCEPTION '20270301: anchor not found exactly once; nothing changed';
    END IF;
    v_def := replace(v_def, v_p[1], v_p[2]);
  END LOOP;
  EXECUTE v_def;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_fn) IS DISTINCT FROM '1b6b6b42bb59f2dda0a9383c02715fbb' THEN
    RAISE EXCEPTION '20270301: gl_post_sales_return_row did not come out as expected; nothing changed';
  END IF;
END
$patch$;
