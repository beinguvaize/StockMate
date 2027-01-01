-- After 20270220: one read-only query, every row must say ok = true.
WITH want(name, md5) AS (VALUES
  ('pay_loan_emi', 'f775dd8426c47958dc39854dcf1ab2f6'), ('reverse_loan_emi', '5f92f75787fe66929c3c4a8d0eb50d61'),
  ('post_expense_to_ledger', '32682f4f1d9ce9315a091ecd1d4d8104'), ('gl_post_expenses', '7a7feaeea68ca59e606a1ff716abae27'),
  ('seed_tenant_chart_of_accounts', '8d1e86fa66b4279369112be2936380c4'), ('_restore_optional_tables', '82bc6435ec46bc910746f6a6f36f33bb'))
SELECT 'function ' || w.name AS what,
       (SELECT count(*) = 1 AND bool_and(md5(p.prosrc) = w.md5) FROM pg_proc p
         WHERE p.proname = w.name AND p.pronamespace = 'public'::regnamespace) AS ok
  FROM want w
UNION ALL SELECT 'triggers', count(*) = 4 FROM pg_trigger
 WHERE tgname IN ('trg_loan_emi_guard', 'trg_gl_loan_payments', 'trg_loan_delete_guard') AND tgenabled = 'O'
UNION ALL SELECT 'anon cannot pay or undo',
  NOT has_function_privilege('anon', 'public.pay_loan_emi(text,text,text,numeric,date,text)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.reverse_loan_emi(text,text)', 'EXECUTE')
UNION ALL SELECT 'every shop has 2300', NOT EXISTS (SELECT 1 FROM public.tenants t WHERE public.gl_account_id(t.id, '2300') IS NULL)
UNION ALL SELECT 'no loan payment with a second cash row', NOT EXISTS (
  SELECT 1 FROM public.account_transactions x WHERE x.ref_type = 'EXPENSE' AND x.ref_id LIKE 'EXP-EMI-%');
