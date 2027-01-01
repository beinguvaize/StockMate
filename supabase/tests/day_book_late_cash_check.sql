-- READ-ONLY check of 20270316. Writes nothing; no shop's name, id or amount comes out.
-- Before applying: the two bodies must say "20270269", the columns "missing".
-- After: "20270316" and "there". `closed_since` and `with_total` must be equal once every
-- app closes through save_day_book; an older phone's close has no total.
SELECT 'body of ' || p.proname AS what,
       CASE md5(p.prosrc)
         WHEN 'fa7ecbf87561cce6f89b1acd49fcbe99' THEN '20270269' WHEN '803e1fe6307dbdc7efa02379c40d56b4' THEN '20270269'
         WHEN '30a189dc8a4df20f49e2f7c1ad82dc4d' THEN '20270316' WHEN 'e133029684e1582535509bfe8f9fa085' THEN '20270316'
         ELSE 'ANOTHER: ' || md5(p.prosrc) END AS says
  FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname IN ('day_book_stamp', 'save_day_book')
UNION ALL
SELECT 'column ' || c, CASE WHEN a.attname IS NULL THEN 'missing'
         WHEN a.attnotnull THEN 'THERE, BUT NOT NULLABLE: a restore would break' ELSE 'there' END
  FROM unnest(ARRAY['cash_book_total', 'cash_book_before', 'cash_book_opening', 'cash_book_account_id', 'late_cash']) c
  LEFT JOIN pg_attribute a ON a.attrelid = 'public.day_book'::regclass AND a.attname = c AND NOT a.attisdropped
UNION ALL
SELECT 'apps may call ' || p.proname, has_function_privilege('authenticated', p.oid, 'EXECUTE')::text || ', signed out: ' || has_function_privilege('anon', p.oid, 'EXECUTE')::text
  FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace
   AND p.proname IN ('day_book_stamp', 'save_day_book', 'day_book_late_cash', 'day_book_cash_total', 'day_book_drawer')
UNION ALL
-- to_jsonb, so this also runs before the column is there
SELECT 'closed days of the last 14 days: closed_since / with_total',
       count(*) || ' / ' || count(to_jsonb(d) ->> 'cash_book_total')
  FROM public.day_book d WHERE d.is_closed AND d.deleted_at IS NULL AND d.closed_at > now() - interval '14 days'
UNION ALL
SELECT 'open days that hold a total (must be 0)', count(to_jsonb(d) ->> 'cash_book_total')::text
  FROM public.day_book d WHERE NOT COALESCE(d.is_closed, false)
 ORDER BY 1;
