-- 20270315, before and after the apply. Reads only.
-- before: guard = 0, the other two empty. after: guard = 1, body = 0ee87cc16daee39abd83595bca66a761, apps_can_call = f.
SELECT (SELECT count(*) FROM pg_trigger WHERE tgname = 'trg_refuse_credit_bill_payments_twice' AND tgrelid = 'public.sales'::regclass AND tgenabled = 'O') AS guard,
       (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.refuse_credit_bill_payments_twice()')) AS body,
       (SELECT has_function_privilege('authenticated', oid, 'EXECUTE') FROM pg_proc WHERE oid = to_regprocedure('public.refuse_credit_bill_payments_twice()')) AS apps_can_call;
