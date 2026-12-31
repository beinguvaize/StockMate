-- A bill payment sent twice is one payment, and the second answer says so (20270302). One DO block
-- ending in RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'): nothing persists. Local replay only.
DO $t$
DECLARE
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); t2 uuid := gen_random_uuid(); u2 uuid := gen_random_uuid();
  c record; r text; before text; got text;
  -- everything a payment moves: bills, supplier, payments, cash book, ledger
  s text := $q$SELECT concat_ws(' / ',
    (SELECT string_agg(id || ' ' || COALESCE(paid_amount, 0)::numeric(12,2), ', ' ORDER BY id) FROM public.purchases WHERE tenant_id = $1),
    (SELECT string_agg(id || ' ' || balance::numeric(12,2), ', ' ORDER BY id) FROM public.suppliers WHERE tenant_id = $1),
    (SELECT string_agg(id || ' ' || amount::numeric(12,2) || CASE WHEN deleted_at IS NULL THEN '' ELSE ' deleted' END, ', ' ORDER BY id) FROM public.supplier_payments WHERE tenant_id = $1),
    (SELECT count(*) || ' ' || COALESCE(sum(CASE direction WHEN 'OUT' THEN amount ELSE -amount END), 0)::numeric(12,2) FROM public.account_transactions WHERE tenant_id = $1),
    (SELECT count(*) || ' ' || COALESCE(sum(l.debit), 0)::numeric(12,2) FROM public.gl_journals g JOIN public.gl_lines l ON l.journal_id = g.id WHERE g.tenant_id = $1))$q$;
BEGIN
  INSERT INTO public.tenants (id, name, plan, status) VALUES (t, 'resend', 'PRO', 'ACTIVE'), (t2, 'other', 'PRO', 'ACTIVE');
  INSERT INTO public.gl_accounts (tenant_id, code, name, type, category, normal_balance)
  SELECT x.t, v.c, v.c, v.y, v.y, v.n FROM (VALUES (t), (t2)) x(t), (VALUES ('1000', 'ASSET', 'DEBIT'), ('1100', 'ASSET', 'DEBIT'), ('1200', 'ASSET', 'DEBIT'), ('1250', 'ASSET', 'DEBIT'), ('1300', 'ASSET', 'DEBIT'),
    ('2000', 'LIABILITY', 'CREDIT'), ('2200', 'LIABILITY', 'CREDIT'), ('4000', 'REVENUE', 'CREDIT'), ('5000', 'EXPENSE', 'DEBIT')) v(c, y, n)
   WHERE NOT EXISTS (SELECT 1 FROM public.gl_accounts WHERE tenant_id = x.t);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'owner', t, ARRAY['OWNER']), (u2::text, 'owner', t2, ARRAY['OWNER']);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES ('PPR-CASH', t, 'Cash', 'CASH', 0, true), ('PPR-CASH2', t2, 'Cash', 'CASH', 0, true);
  INSERT INTO public.suppliers (id, tenant_id, name, balance) VALUES ('PPR-S1', t, 'One', 1000), ('PPR-S2', t, 'Two', 1000), ('PPR-X', t2, 'One', 1000);
  INSERT INTO public.purchases (id, tenant_id, supplier_id, supplier_name, date, payment_type, total_amount, paid_amount)
  VALUES ('PPR-B1', t, 'PPR-S1', 'One', '2026-12-01', 'CREDIT', 500, 0), ('PPR-B2', t, 'PPR-S1', 'One', '2026-12-01', 'CREDIT', 500, 0),
         ('PPR-B3', t2, 'PPR-X', 'One', '2026-12-01', 'CREDIT', 500, 0);
  UPDATE public.suppliers SET balance = 1000 WHERE id LIKE 'PPR-%';
  PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', u2, 'role', 'authenticated')::text, true), set_config('request.jwt.claim.sub', u2::text, true);
  PERFORM public.settle_purchase_payment('PPR-other', t2, 'PPR-X', 'PPR-B3', 100, 'CASH', '2026-12-05');
  PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', u, 'role', 'authenticated')::text, true), set_config('request.jwt.claim.sub', u::text, true);

  -- what each call answers, and whether it moved anything
  FOR c IN SELECT * FROM (VALUES
    ( 1, 'PPR-1', 'PPR-S1', 'PPR-B1', 100.00, true,  'ok'),               -- a payment
    ( 2, 'PPR-1', 'PPR-S1', 'PPR-B1', 100,    false, 'ok'),               -- sent again: already recorded
    ( 3, 'PPR-1', 'PPR-S1', 'PPR-B1', 60,     false, '23505'),            -- its id, another amount
    ( 4, 'PPR-1', 'PPR-S1', 'PPR-B2', 100,    false, '23505'),            -- its id, another bill
    ( 5, 'PPR-1', 'PPR-S1', NULL,     100,    false, '23505'),            -- its id, on account
    ( 6, 'PPR-1', 'PPR-S2', NULL,     100,    false, '23505'),            -- its id, another supplier
    ( 7, 'PPR-2', 'PPR-S1', 'PPR-B1', 500,    false, 'P0001 That is more'), -- refused for its amount
    ( 8, 'PPR-2', 'PPR-S1', 'PPR-B1', 400,    true,  'ok'),               -- the same id with the right one
    ( 9, 'PPR-2', 'PPR-S1', 'PPR-B1', 400,    false, 'ok'),               -- sent again on a bill now fully paid
    (10, 'PPR-3', 'PPR-S1', 'PPR-B1', 100,    false, 'P0001 That is more'), -- a new payment on it is still refused
    (11, 'PPR-4', 'PPR-S1', 'PPR-B2', 100,    true,  'ok'),               -- two of the same amount
    (12, 'PPR-5', 'PPR-S1', 'PPR-B2', 100,    true,  'ok'),               -- are two payments
    (13, 'PPR-6', 'PPR-S1', NULL,     50,     true,  'ok'),               -- on account
    (14, 'PPR-6', 'PPR-S1', NULL,     50,     false, 'ok'),
    (15, 'PPR-other', 'PPR-S1', 'PPR-B2', 100, false, '23505'),           -- another shop's payment
    (16, 'PPR-1', 'PPR-S1', 'PPR-B1', 0,      false, 'P0001 amount must')
  ) v(no, id, sup, bill, amount, moves, want) ORDER BY no LOOP
    EXECUTE s INTO before USING t;
    BEGIN
      PERFORM public.settle_purchase_payment(c.id, t, c.sup, c.bill, c.amount, 'CASH', '2026-12-05');
      got := 'ok';
    EXCEPTION WHEN OTHERS THEN got := SQLSTATE || ' ' || SQLERRM;
    END;
    EXECUTE s INTO r USING t;
    IF got NOT LIKE c.want || '%' THEN RAISE EXCEPTION 'FAIL %: %', c.no, got; END IF;
    IF (r <> before) <> c.moves THEN RAISE EXCEPTION 'FAIL %: % -> %', c.no, before, r; END IF;
  END LOOP;

  -- the money, once each
  SELECT string_agg(id || ' ' || paid_amount::numeric(12,2), ', ' ORDER BY id) INTO r FROM public.purchases WHERE tenant_id = t;
  IF r <> 'PPR-B1 500.00, PPR-B2 200.00' THEN RAISE EXCEPTION 'FAIL 17: %', r; END IF;
  SELECT balance::numeric(12,2)::text INTO r FROM public.suppliers WHERE id = 'PPR-S1';
  IF r <> '250.00' THEN RAISE EXCEPTION 'FAIL 18: %', r; END IF;
  SELECT count(*) || ' ' || sum(amount)::numeric(12,2) INTO r FROM public.account_transactions WHERE tenant_id = t AND direction = 'OUT';
  IF r <> '5 750.00' THEN RAISE EXCEPTION 'FAIL 19: %', r; END IF;

  -- a deleted payment: its id does not come back to life, and is not called recorded
  PERFORM public.delete_supplier_payment(t, 'PPR-4');
  EXECUTE s INTO before USING t;
  BEGIN PERFORM public.settle_purchase_payment('PPR-4', t, 'PPR-S1', 'PPR-B2', 100, 'CASH', '2026-12-05'); got := 'ok';
  EXCEPTION WHEN OTHERS THEN got := SQLSTATE; END;
  EXECUTE s INTO r USING t;
  IF got <> '23505' OR r <> before THEN RAISE EXCEPTION 'FAIL 20: % %', got, r; END IF;

  -- another shop's caller, with an id that is recorded
  BEGIN PERFORM public.settle_purchase_payment('PPR-other', t2, 'PPR-X', 'PPR-B3', 100, 'CASH', '2026-12-05'); got := 'ok';
  EXCEPTION WHEN OTHERS THEN got := SQLERRM; END;
  IF got <> 'Access denied' THEN RAISE EXCEPTION 'FAIL 21: %', got; END IF;

  RAISE EXCEPTION 'ALL OK purchase_payment_resend';
END
$t$;
