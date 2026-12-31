-- ==============================================================
-- pay_loan_emi (20270220): interest exactly on 50 paise goes up
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back. Throwaway shop.
-- The web (src/lib/loanInterest.js, PR 571) and the server must give the same
-- split for every rate from 0.25% to 24%.
--   a  75,000 at 13%, 6,699 paid: 813 + 5,886, 69,114 left (was 812 / 5,887);
--      the second payment replays the first: interest 749, 5,950, 63,164 left
--   b  every rate from 0.25% to 24.00%: one payment on a balance whose interest
--      is exactly on 50 paise where the rate allows it, checked against whole
--      numbers (balance x rate in hundredths, no division before the last)
DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 8);
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); d date := DATE '2026-12-10';
  res jsonb; v_got text; bp int; b bigint; want bigint; ties int := 0; bad text := ''; n int := 0;
BEGIN
  INSERT INTO public.tenants (id, name, slug, plan, status, plan_paid_until)
  VALUES (t, 'emi interest ' || tag, 'emi-i-' || tag, 'PRO', 'ACTIVE', now() + interval '60 days');
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.users (id, name, tenant_id, roles, status, permissions) VALUES (u::text, 'owner', t, ARRAY['OWNER'], 'ACTIVE', '{}');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance) VALUES ('BK' || tag, t, 'Bank', 'BANK', 0);
  INSERT INTO public.accounts (id, tenant_id, name, type, loan_principal, loan_rate, loan_tenure_months, loan_emi, loan_start)
  VALUES ('LA' || tag, t, 'Loan', 'LOAN', 75000, 13, 12, 6699, d - 30);
  -- g = gcd(rate, 120000); balance x rate = 60000 (mod 120000) has an answer
  -- when g divides 60000. Otherwise any balance does.
  INSERT INTO public.accounts (id, tenant_id, name, type, loan_principal, loan_rate, loan_tenure_months, loan_emi, loan_start)
  SELECT 'L' || r || '-' || tag, t, 'Loan ' || r, 'LOAN',
         COALESCE((SELECT min(x) FROM generate_series(1, 120000 / gcd(r, 120000)) x WHERE (x::bigint * r) % 120000 = 60000), 77777),
         r / 100.0, 12, 1, d - 30
    FROM generate_series(25, 2400) r;
  PERFORM set_config('app.restoring', '', true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);

  res := public.pay_loan_emi('ia' || tag, 'LA' || tag, 'BK' || tag, 6699, d, 'BANK');
  v_got := concat_ws('/', res->>'interest', res->>'principal', res->>'outstanding_after');
  IF v_got IS DISTINCT FROM '813/5886/69114' THEN RAISE EXCEPTION 'FAIL a1: got % want 813/5886/69114', v_got; END IF;
  res := public.pay_loan_emi('ib' || tag, 'LA' || tag, 'BK' || tag, 6699, d, 'BANK');
  v_got := concat_ws('/', res->>'interest', res->>'principal', res->>'outstanding_after');
  IF v_got IS DISTINCT FROM '749/5950/63164' THEN RAISE EXCEPTION 'FAIL a2: got % want 749/5950/63164', v_got; END IF;

  FOR bp IN 25 .. 2400 LOOP
    SELECT loan_principal::bigint INTO b FROM public.accounts WHERE id = 'L' || bp || '-' || tag;
    want := (b * bp * 2 + 120000) / 240000; -- half up, whole numbers only
    IF (b * bp) % 120000 = 60000 THEN ties := ties + 1; END IF;
    -- all that is owed, and more: the payment is held to balance + interest
    res := public.pay_loan_emi('r' || bp || '-' || tag, 'L' || bp || '-' || tag, 'BK' || tag, b * 2 + 10, d, 'BANK');
    IF (res->>'interest')::numeric <> want OR (res->>'principal')::numeric <> b THEN
      n := n + 1; bad := left(bad || format(' %s at %s: %s not %s;', b, bp / 100.0, res->>'interest', want), 300);
    END IF;
  END LOOP;
  IF n > 0 THEN RAISE EXCEPTION 'FAIL b: % rates wrong:%', n, bad; END IF;
  IF ties < 1000 THEN RAISE EXCEPTION 'FAIL b: only % rates tried on exactly 50 paise', ties; END IF;
  RAISE EXCEPTION 'ALL OK (rolled back): a: 812.50 is 813, and the next payment follows it | b: 2376 rates, % of them on exactly 50 paise', ties;
END $t$;
