-- GSTR-3B net tax to pay (20270169): gst_setoff and get_gstr3b_setoff.
--
--   * the rule's cases: spare IGST covers CGST and SGST gaps; spare CGST
--     never pays SGST (nor SGST pays CGST); CGST/SGST credit pays IGST; all
--     zero; credit above everything; cess only against cess; a reversal above
--     the credit is owed; returns above sales owe nothing
--   * 500 seeded random cases: every head adds up (liability = paid via ITC +
--     cash; credit = used + carried forward), nothing negative, IGST credit
--     used up before CGST/SGST credit pays CGST/SGST (Rule 88A), no head left
--     in cash while credit that may pay it is carried forward
--   * get_gstr3b_setoff for a real DEV shop = gst_setoff of the shop's own
--     get_gstr3b_outward 3.1(a) and get_gstr3b_inward itc, for each month of
--     2026 and the year
--   * another shop, a bad period and anon refused; gst_setoff not callable by
--     a signed-in user; one signature each; nothing written
--
-- Run over MCP execute_sql on DEV. One DO block that always ends in a RAISE
-- (PASS list or FAIL), so nothing persists.

DO $t$
DECLARE
  ok   text[] := '{}';
  r    jsonb;
  c    record;
  i    int;
  l    jsonb;  cr jsonb;
  h    text;
  v_tenant uuid;  v_user text;  v_other uuid;
  m    int;  f date;  t date;
  o    jsonb;  n jsonb;  s jsonb;
  bad  text;
  v_rows bigint;
BEGIN
  -- 1. The rule's cases (liability, credit, cash, carried forward).
  FOR c IN SELECT * FROM (VALUES
    ('igst spare covers cgst and sgst gaps', '{"igst":0,"cgst":100,"sgst":100}'::jsonb, '{"igst":150,"cgst":60,"sgst":60}'::jsonb,
       '{"igst":0,"cgst":0,"sgst":0,"cess":0}'::jsonb, '{"igst":0,"cgst":60,"sgst":10,"cess":0}'::jsonb),
    ('igst goes to the sgst gap, not all to cgst', '{"igst":0,"cgst":100,"sgst":100}'::jsonb, '{"igst":100,"cgst":100,"sgst":0}'::jsonb,
       '{"igst":0,"cgst":0,"sgst":0,"cess":0}'::jsonb, '{"igst":0,"cgst":0,"sgst":0,"cess":0}'::jsonb),
    ('cgst spare never pays sgst', '{"igst":0,"cgst":0,"sgst":100}'::jsonb, '{"igst":0,"cgst":100,"sgst":0}'::jsonb,
       '{"igst":0,"cgst":0,"sgst":100,"cess":0}'::jsonb, '{"igst":0,"cgst":100,"sgst":0,"cess":0}'::jsonb),
    ('sgst spare never pays cgst', '{"igst":0,"cgst":100,"sgst":0}'::jsonb, '{"igst":0,"cgst":0,"sgst":100}'::jsonb,
       '{"igst":0,"cgst":100,"sgst":0,"cess":0}'::jsonb, '{"igst":0,"cgst":0,"sgst":100,"cess":0}'::jsonb),
    ('cgst and sgst credit pay igst', '{"igst":100,"cgst":10,"sgst":10}'::jsonb, '{"igst":0,"cgst":60,"sgst":70}'::jsonb,
       '{"igst":0,"cgst":0,"sgst":0,"cess":0}'::jsonb, '{"igst":0,"cgst":0,"sgst":10,"cess":0}'::jsonb),
    ('all zero', '{}'::jsonb, '{}'::jsonb,
       '{"igst":0,"cgst":0,"sgst":0,"cess":0}'::jsonb, '{"igst":0,"cgst":0,"sgst":0,"cess":0}'::jsonb),
    ('credit above everything', '{"igst":10,"cgst":10,"sgst":10,"cess":5}'::jsonb, '{"igst":100,"cgst":100,"sgst":100,"cess":100}'::jsonb,
       '{"igst":0,"cgst":0,"sgst":0,"cess":0}'::jsonb, '{"igst":70,"cgst":100,"sgst":100,"cess":95}'::jsonb),
    ('cess only against cess', '{"igst":0,"cgst":0,"sgst":0,"cess":50}'::jsonb, '{"igst":100,"cgst":100,"sgst":100,"cess":20}'::jsonb,
       '{"igst":0,"cgst":0,"sgst":0,"cess":30}'::jsonb, '{"igst":100,"cgst":100,"sgst":100,"cess":0}'::jsonb),
    ('reversal above credit is owed', '{"igst":0,"cgst":50,"sgst":50}'::jsonb, '{"igst":0,"cgst":-20,"sgst":10}'::jsonb,
       '{"igst":0,"cgst":70,"sgst":40,"cess":0}'::jsonb, '{"igst":0,"cgst":0,"sgst":0,"cess":0}'::jsonb),
    ('returns above sales owe nothing', '{"igst":-30,"cgst":20,"sgst":20}'::jsonb, '{"igst":0,"cgst":5,"sgst":5}'::jsonb,
       '{"igst":0,"cgst":15,"sgst":15,"cess":0}'::jsonb, '{"igst":0,"cgst":0,"sgst":0,"cess":0}'::jsonb),
    ('paise kept', '{"igst":0,"cgst":417.14,"sgst":417.67}'::jsonb, '{"igst":168.72,"cgst":363.29,"sgst":363.29}'::jsonb,
       '{"igst":0,"cgst":0,"sgst":0,"cess":0}'::jsonb, '{"igst":0,"cgst":60.49,"sgst":0,"cess":0}'::jsonb)
  ) v(name, l, cr, cash, left_) LOOP
    r := public.gst_setoff(c.l, c.cr);
    IF r -> 'cash' IS DISTINCT FROM c.cash OR r -> 'leftover' IS DISTINCT FROM c.left_ THEN
      RAISE EXCEPTION 'FAIL case "%": cash % (want %), carried forward % (want %)', c.name, r -> 'cash', c.cash, r -> 'leftover', c.left_;
    END IF;
    IF (r ->> 'cash_total')::numeric <> (SELECT sum(value::numeric) FROM jsonb_each_text(c.cash)) THEN
      RAISE EXCEPTION 'FAIL case "%": cash_total %', c.name, r ->> 'cash_total';
    END IF;
  END LOOP;
  IF (public.gst_setoff('{"igst":0,"cgst":-30,"sgst":0}', '{}') #>> '{liability_below_zero,cgst}')::numeric <> 30
     OR (public.gst_setoff('{}', '{"sgst":-7}') #>> '{reversal_owed,sgst}')::numeric <> 7 THEN
    RAISE EXCEPTION 'FAIL: below-zero liability / reversal above credit not reported';
  END IF;
  ok := ok || 'rule cases'::text;

  -- 2. Random cases: the books add up and Rule 88A holds.
  PERFORM setseed(0.4242);
  FOR i IN 1..500 LOOP
    l  := jsonb_build_object('igst', round((random() * 1000)::numeric * (random() > 0.3)::int, 2),
                             'cgst', round((random() * 1000)::numeric * (random() > 0.2)::int, 2),
                             'sgst', round((random() * 1000)::numeric * (random() > 0.2)::int, 2),
                             'cess', round((random() * 100)::numeric * (random() > 0.7)::int, 2));
    cr := jsonb_build_object('igst', round((random() * 1000)::numeric * (random() > 0.3)::int, 2),
                             'cgst', round((random() * 1000)::numeric * (random() > 0.2)::int, 2),
                             'sgst', round((random() * 1000)::numeric * (random() > 0.2)::int, 2),
                             'cess', round((random() * 100)::numeric * (random() > 0.7)::int, 2));
    r := public.gst_setoff(l, cr);
    FOREACH h IN ARRAY ARRAY['igst', 'cgst', 'sgst', 'cess'] LOOP
      IF (l ->> h)::numeric <> (r #>> ARRAY['paid_via_itc', h])::numeric + (r #>> ARRAY['cash', h])::numeric
         OR (cr ->> h)::numeric <> (r #>> ARRAY['itc_used', h])::numeric + (r #>> ARRAY['leftover', h])::numeric
         OR (r #>> ARRAY['cash', h])::numeric < 0 OR (r #>> ARRAY['leftover', h])::numeric < 0 THEN
        RAISE EXCEPTION 'FAIL random %: % does not add up for %: %', i, h, l || jsonb_build_object('credit', cr), r;
      END IF;
    END LOOP;
    -- IGST credit left over means IGST, CGST and SGST are all paid.
    IF (r #>> '{leftover,igst}')::numeric > 0
       AND ((r #>> '{cash,igst}')::numeric > 0 OR (r #>> '{cash,cgst}')::numeric > 0 OR (r #>> '{cash,sgst}')::numeric > 0) THEN
      RAISE EXCEPTION 'FAIL random %: IGST credit carried forward with tax in cash: %', i, r;
    END IF;
    -- CGST credit left over: CGST and IGST paid. SGST likewise.
    IF ((r #>> '{leftover,cgst}')::numeric > 0 AND ((r #>> '{cash,cgst}')::numeric > 0 OR (r #>> '{cash,igst}')::numeric > 0))
       OR ((r #>> '{leftover,sgst}')::numeric > 0 AND ((r #>> '{cash,sgst}')::numeric > 0 OR (r #>> '{cash,igst}')::numeric > 0))
       OR ((r #>> '{leftover,cess}')::numeric > 0 AND (r #>> '{cash,cess}')::numeric > 0) THEN
      RAISE EXCEPTION 'FAIL random %: credit carried forward while a head it may pay is in cash: %', i, r;
    END IF;
    -- Rule 88A: CGST/SGST credit pays CGST/SGST only once IGST credit is gone.
    IF (r #>> '{leftover,igst}')::numeric > 0
       AND ((r #>> '{used,cgst_cgst}')::numeric > 0 OR (r #>> '{used,sgst_sgst}')::numeric > 0) THEN
      RAISE EXCEPTION 'FAIL random %: CGST/SGST credit used while IGST credit is left: %', i, r;
    END IF;
  END LOOP;
  ok := ok || '500 random cases add up, Rule 88A holds'::text;

  -- 3. A real DEV shop: the server figure is the rule on the shop's own figures.
  SELECT u.tenant_id, min(u.id) INTO v_tenant, v_user
    FROM public.users u
   WHERE EXISTS (SELECT 1 FROM public.purchases p WHERE p.tenant_id = u.tenant_id
                  AND COALESCE(p.cgst_amount, 0) + COALESCE(p.igst_amount, 0) > 0)
   GROUP BY u.tenant_id ORDER BY count(*) DESC, u.tenant_id LIMIT 1;
  IF v_tenant IS NULL THEN RAISE EXCEPTION 'FAIL: no DEV shop with purchase GST to test against'; END IF;
  SELECT tenant_id INTO v_other FROM public.users WHERE tenant_id <> v_tenant LIMIT 1;
  PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', v_user, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', v_user, true);
  SELECT count(*) INTO v_rows FROM public.account_transactions WHERE tenant_id = v_tenant;
  FOR m IN 0..12 LOOP
    IF m = 0 THEN f := DATE '2026-01-01'; t := DATE '2026-12-31';
    ELSE f := make_date(2026, m, 1); t := (make_date(2026, m, 1) + interval '1 month - 1 day')::date; END IF;
    o := public.get_gstr3b_outward(v_tenant, f, t);
    n := public.get_gstr3b_inward(v_tenant, f, t);
    s := public.get_gstr3b_setoff(v_tenant, f, t);
    IF (s - 'period_from' - 'period_to') IS DISTINCT FROM public.gst_setoff(o #> '{section3_1,a}', n -> 'itc')
       OR (s ->> 'period_from')::date <> f OR (s ->> 'period_to')::date <> t THEN
      RAISE EXCEPTION 'FAIL shop % to %: get_gstr3b_setoff % is not the rule on the shop''s figures', f, t, s;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM public.account_transactions WHERE tenant_id = v_tenant) <> v_rows THEN
    RAISE EXCEPTION 'FAIL: reading the figure wrote something';
  END IF;
  ok := ok || ('shop figure = rule on its outward + inward, 12 months + year; year: ' || (s ->> 'cash_total') || ' cash, ' || (s ->> 'leftover_total') || ' carried')::text;

  -- 4. Refusals.
  bad := NULL;
  BEGIN PERFORM public.get_gstr3b_setoff(v_other, DATE '2026-11-01', DATE '2026-11-30');
  EXCEPTION WHEN OTHERS THEN bad := SQLERRM; END;
  IF bad IS DISTINCT FROM 'Access denied' THEN RAISE EXCEPTION 'FAIL: another shop not refused (%)', bad; END IF;
  bad := NULL;
  BEGIN PERFORM public.get_gstr3b_setoff(v_tenant, DATE '2026-11-30', DATE '2026-11-01');
  EXCEPTION WHEN OTHERS THEN bad := SQLERRM; END;
  IF bad NOT LIKE 'GSTR3B_PERIOD_INVALID%' THEN RAISE EXCEPTION 'FAIL: bad period not refused (%)', bad; END IF;
  IF has_function_privilege('anon', 'public.get_gstr3b_setoff(uuid,date,date)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.get_gstr3b_setoff(uuid,date,date)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.gst_setoff(jsonb,jsonb)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.gst_setoff(jsonb,jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL: grants (get_gstr3b_setoff signed-in only, gst_setoff internal)';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname IN ('gst_setoff', 'get_gstr3b_setoff')) <> 2 THEN
    RAISE EXCEPTION 'FAIL: more than one signature';
  END IF;
  ok := ok || 'other shop, bad period, anon refused; gst_setoff internal; one signature each'::text;

  RAISE EXCEPTION 'PASS: %', array_to_string(ok, ' | ');
END
$t$;
