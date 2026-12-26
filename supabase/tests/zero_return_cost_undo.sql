-- Undo of 20270301: gives back the body before it. Journals it posted stay until their return is written again.
DO $patch$
DECLARE
  v_fn  regprocedure := to_regprocedure('public.gl_post_sales_return_row(public.sales_returns)');
  v_def text;
  v_p   text[];
BEGIN
  PERFORM set_config('lock_timeout', '5s', true);
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_fn) IS DISTINCT FROM '1b6b6b42bb59f2dda0a9383c02715fbb' THEN
    RAISE EXCEPTION 'undo 20270301: gl_post_sales_return_row is not the body this was written against; nothing changed';
  END IF;
  v_def := pg_get_functiondef(v_fn);
  FOREACH v_p SLICE 1 IN ARRAY ARRAY[
    ARRAY[$a$  IF v_total <> 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (r.tenant_id, v_journal_id, public.gl_account_id(r.tenant_id, v_credit_acct), v_total);
  END IF;
$a$,
          $b$  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
  VALUES (r.tenant_id, v_journal_id, public.gl_account_id(r.tenant_id, v_credit_acct), v_total);
$b$],
    ARRAY[$a$  IF v_total <> 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
    VALUES (r.tenant_id, v_journal_id, public.gl_account_id(r.tenant_id,'4000'), v_net);
  END IF;
$a$,
          $b$  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
  VALUES (r.tenant_id, v_journal_id, public.gl_account_id(r.tenant_id,'4000'), v_net);
$b$],
    ARRAY[$a$  v_cogs := ROUND(v_cogs, 2);

  -- zero_return_cost (20270301): a return worth 0.00 still brought its goods back.
  -- Only the two cost lines are posted then; without a cost there is nothing to post.
  IF v_total = 0 AND v_cogs <= 0 THEN RETURN; END IF;
$a$,
          $b$  v_cogs := ROUND(v_cogs, 2);
$b$],
    ARRAY[$a$  v_total := COALESCE(r.total_amount, 0);
$a$,
          $b$  v_total := COALESCE(r.total_amount, 0);
  IF v_total = 0 THEN RETURN; END IF;
$b$]
  ] LOOP
    IF (length(v_def) - length(replace(v_def, v_p[1], ''))) / length(v_p[1]) <> 1 THEN
      RAISE EXCEPTION 'undo 20270301: anchor not found exactly once; nothing changed';
    END IF;
    v_def := replace(v_def, v_p[1], v_p[2]);
  END LOOP;
  EXECUTE v_def;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_fn) IS DISTINCT FROM '5b2c26ccc7b522bf19261c77636f2009' THEN
    RAISE EXCEPTION 'undo 20270301: gl_post_sales_return_row did not come out as expected; nothing changed';
  END IF;
END
$patch$;
