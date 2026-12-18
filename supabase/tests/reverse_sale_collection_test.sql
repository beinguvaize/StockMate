-- ==============================================================
-- Reverse a wrong later collection (20270230)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back. DEV only.
-- Needs 20270225, 20270227, 20270228, 20270229, 20270230, 20270233 (case k).
--   h  reason required; cashier refused
--   a  partial reversal: OUT row, paid, status, GL, P&L, nightly audit, audit_log
--   b  resend by op id
--   c  cap at what is left; auto-pick; nothing left
--   d  fully reversed bill can be lowered / made CREDIT; pair stays
--   e  partial: floors follow what is left; edit_sale sentence
--   f  voided bill refused
--   g  only a later collection on this bill
--   i  named client: outstanding and invoice follow
--   j  restore guard first

CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.rows(p_id text) RETURNS text
LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(format('%s %s %s %s', date, mode, amount::numeric(12,2), note), ' ; '
           ORDER BY note, date, mode, amount), '-')
    FROM public.account_transactions WHERE ref_type = 'SALE' AND ref_id = p_id
$$;

CREATE OR REPLACE FUNCTION pg_temp.state(p_id text) RETURNS text
LANGUAGE sql AS $$
  SELECT format('%s %s %s | %s', "paidAmount"::numeric(12,2), "paymentMethod", "paymentStatus", pg_temp.rows(p_id))
    FROM public.sales WHERE id = p_id
$$;

CREATE OR REPLACE FUNCTION pg_temp.try_sql(p_sql text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_state text; v_msg text; v_hint text;
BEGIN
  EXECUTE p_sql;
  RETURN 'ok';
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT, v_hint = PG_EXCEPTION_HINT;
  RETURN format('%s|%s|%s', v_state, v_hint, v_msg);
END $$;


CREATE OR REPLACE FUNCTION pg_temp.rev(p_sale text, p_coll text, p_amt numeric, p_reason text, p_op text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_state text; v_msg text; v_hint text; v jsonb;
BEGIN
  v := public.reverse_sale_collection(p_sale, p_coll, p_amt, p_reason, p_op);
  RETURN format('%s %s %s %s', v->>'reversed', v->>'paid_amount', v->>'status', v->>'duplicate');
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT, v_hint = PG_EXCEPTION_HINT;
  RETURN format('%s|%s|%s', v_state, v_hint, v_msg);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_user uuid) RETURNS void
LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true),
         set_config('request.jwt.claim.sub', p_user::text, true);
$$;

CREATE OR REPLACE FUNCTION pg_temp.gl(p_tenant uuid, p_type text, p_ref text) RETURNS text
LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(format('%s Dr%s Cr%s', a.code, l.debit::numeric(12,2), l.credit::numeric(12,2)), ' ; '
           ORDER BY a.code, l.debit, l.credit), '-')
    FROM public.gl_journals j JOIN public.gl_lines l ON l.journal_id = j.id
    JOIN public.gl_accounts a ON a.id = l.account_id
   WHERE j.tenant_id = p_tenant AND j.reference_type = p_type AND j.reference_id = p_ref
$$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); c uuid := gen_random_uuid(); k text; ok text[] := '{}';
  v_coll text; v_rev text; v_sale_gl text; v_today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_cl text; v_bal0 numeric; v_bal1 numeric;
BEGIN
  k := 'RC' || tag || '-';
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'reverse coll test ' || tag, 'rc-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'test owner', t, ARRAY['OWNER']),
    (c::text, 'test cashier', t, ARRAY['STAFF']);
  PERFORM pg_temp.as_user(u);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES
    (k || 'CASH', t, 'Cash', 'CASH', 0, true), (k || 'UPI', t, 'UPI', 'UPI', 0, true), (k || 'BANK', t, 'Bank', 'BANK', 0, true);

  -- Bill 700, 60 at the till; the cashier records 600 collected instead of 60.
  PERFORM public.process_sale(p_id => k || 'A', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 700,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 60);
  PERFORM public.settle_sale_payment(p_sale_id => k || 'A', p_amount => 600, p_tenant_id => t, p_method => 'CASH', p_date => '2026-12-12');
  PERFORM pg_temp.eqt('a0', pg_temp.state(k || 'A'),
    '660.00 CASH PARTIAL | 2026-12-12 CASH 600.00 Collection on sale ; 2026-12-10 CASH 60.00 POS sale');
  SELECT id INTO v_coll FROM public.account_transactions WHERE ref_id = k || 'A' AND note = 'Collection on sale';
  v_sale_gl := pg_temp.gl(t, 'SALE', k || 'A');

  -- h: a reason is required; a cashier cannot
  PERFORM pg_temp.eqt('h1 reason', pg_temp.rev(k || 'A', v_coll, 540, '  ', 'op1'),
    '22023|REVERSE_REASON_REQUIRED|Say why this collection is being reversed.');
  PERFORM pg_temp.as_user(c);
  PERFORM pg_temp.eqt('h2 cashier', pg_temp.rev(k || 'A', v_coll, 540, 'typed 600 not 60', 'op1'),
    '42501|COLLECTION_REVERSE_NOT_ALLOWED|Only the shop owner or a login with Sales edit rights can reverse a collection.');
  PERFORM pg_temp.as_user(u);
  ok := ok || 'h: reason required; cashier (STAFF) refused'::text;

  -- a: partial reversal 540
  PERFORM pg_temp.eqt('a1', pg_temp.rev(k || 'A', v_coll, 540, 'typed 600 not 60', 'op1'), '540.00 120.00 PARTIAL false');
  PERFORM pg_temp.eqt('a2 rows', pg_temp.state(k || 'A'),
    format('120.00 CASH PARTIAL | 2026-12-12 CASH 600.00 Collection on sale ; %s CASH 540.00 Collection reversed ; 2026-12-10 CASH 60.00 POS sale', v_today));
  SELECT id INTO v_rev FROM public.account_transactions WHERE ref_id = k || 'A' AND note = 'Collection reversed';
  PERFORM pg_temp.eqt('a3 link/dir/acct', (SELECT format('%s %s %s', reverses_id = v_coll, direction, account_id) FROM public.account_transactions WHERE id = v_rev),
    format('t OUT %s', k || 'CASH'));
  PERFORM pg_temp.eqt('a4 GL reversal', pg_temp.gl(t, 'SALE_RECEIPT', v_rev), '1000 Dr0.00 Cr540.00 ; 1100 Dr540.00 Cr0.00');
  PERFORM pg_temp.eqt('a5 sale journal (P&L) unchanged', pg_temp.gl(t, 'SALE', k || 'A'), v_sale_gl);
  PERFORM pg_temp.eqt('a6 nightly audit clean', (SELECT count(*)::text FROM public.audit_sale_ledger(t)), '0');
  PERFORM pg_temp.eqt('a7 audit line', (SELECT format('%s %s %s %s', metadata->>'actor' = u::text, action, metadata->>'reason', metadata->>'amount')
      FROM public.audit_log WHERE tenant_id = t AND entity_id = k || 'A'), 't COLLECTION_REVERSED typed 600 not 60 540.00');
  ok := ok || 'a: 540 of 600 reversed: OUT row today on same account/mode linked to the collection, paid 660->120 PARTIAL, GL Dr AR Cr cash, sale journal unchanged, audit clean, audit_log who+why'::text;

  -- b: resend
  PERFORM pg_temp.eqt('b1 resend', pg_temp.rev(k || 'A', v_coll, 540, 'typed 600 not 60', 'op1'), '540.00 120.00 PARTIAL true');
  PERFORM pg_temp.eqt('b2 one row', (SELECT count(*)::text FROM public.account_transactions WHERE ref_id = k || 'A' AND note = 'Collection reversed'), '1');
  ok := ok || 'b: same op id again writes nothing, answers duplicate'::text;

  -- c: cap and auto-pick
  PERFORM pg_temp.eqt('c1 cap', pg_temp.rev(k || 'A', v_coll, 61, 'x', 'op2'),
    'P0001|REVERSE_MORE_THAN_LEFT|Only ' || chr(8377) || '60.00 of this collection is left to reverse.');
  PERFORM pg_temp.eqt('c2 zero', pg_temp.rev(k || 'A', v_coll, 0, 'x', 'op2'),
    '22023|REVERSE_AMOUNT|The amount to reverse must be more than zero.');
  PERFORM pg_temp.eqt('c3 rest, auto', pg_temp.rev(k || 'A', NULL, NULL, 'all of it was wrong', 'op3'), '60.00 60.00 PARTIAL false');
  PERFORM pg_temp.eqt('c4 none left', pg_temp.rev(k || 'A', NULL, NULL, 'x', 'op4'),
    'P0001|NOTHING_TO_REVERSE|This bill has no collection left to reverse.');
  PERFORM pg_temp.eqt('c5 audit clean', (SELECT count(*)::text FROM public.audit_sale_ledger(t)), '0');
  ok := ok || 'c: cannot reverse more than left (61 of 60), not 0; rest reversed with no id; then nothing left'::text;

  -- d: after full reversal the bill can be edited / lowered again; the pair stays
  PERFORM pg_temp.eqt('d1 plain lower', pg_temp.try_sql(format('UPDATE public.sales SET "paidAmount" = 0, "paymentStatus" = %L WHERE id = %L', 'UNPAID', k || 'A')), 'ok');
  PERFORM pg_temp.eqt('d2 pair kept', pg_temp.rows(k || 'A'),
    format('2026-12-12 CASH 600.00 Collection on sale ; %s CASH 60.00 Collection reversed ; %s CASH 540.00 Collection reversed', v_today, v_today));
  PERFORM pg_temp.eqt('d3 to credit', pg_temp.try_sql(format('UPDATE public.sales SET "paymentMethod" = %L WHERE id = %L', 'CREDIT', k || 'A')), 'ok');
  PERFORM pg_temp.eqt('d4 pair still kept', (SELECT count(*)::text FROM public.account_transactions WHERE ref_id = k || 'A'), '3');
  ok := ok || 'd: fully reversed: paid can go to 0 and to CREDIT; the collection and its reversals stay in the cash book'::text;

  -- e: partial reversal floors edit / unvoid on what is left
  PERFORM public.process_sale(p_id => k || 'E', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 60);
  PERFORM public.settle_sale_payment(p_sale_id => k || 'E', p_amount => 120, p_tenant_id => t, p_method => 'BANK', p_date => '2026-12-12');
  PERFORM pg_temp.eqt('e1', pg_temp.rev(k || 'E', NULL, 100, 'only 20 came', 'op5'), '100.00 80.00 PARTIAL false');
  PERFORM pg_temp.eqt('e2 floor is 20 now', pg_temp.try_sql(format('UPDATE public.sales SET "paidAmount" = 19 WHERE id = %L', k || 'E')),
    'P0001|PAID_BELOW_COLLECTED|PAID_BELOW_COLLECTED: This bill has ' || chr(8377) || '20.00 collected later; paid cannot go below that.');
  PERFORM pg_temp.eqt('e3 20 ok', pg_temp.try_sql(format('UPDATE public.sales SET "paidAmount" = 20 WHERE id = %L', k || 'E')), 'ok');
  PERFORM pg_temp.eqt('e4 rows', pg_temp.rows(k || 'E'),
    format('2026-12-12 BANK 120.00 Collection on sale ; %s BANK 100.00 Collection reversed', v_today));
  PERFORM pg_temp.eqt('e5 edit wording', pg_temp.try_sql(format(
      'SELECT public.edit_sale(p_id => %L, p_items => %L::jsonb, p_total_amount => 10, p_payment_method => %L, p_payment_status => %L, p_paid_amount => 10, p_date => %L, p_shop_id => NULL, p_user_id => %L, p_tenant_id => %L)',
      k || 'E', '[]', 'CASH', 'PAID', '2026-12-10', u, t)),
    'P0001|PAID_BELOW_COLLECTED|PAID_BELOW_COLLECTED: ' || chr(8377) || '20.00 was collected on this bill later, more than the new total '
    || chr(8377) || '10.00. Reverse ' || chr(8377) || '10.00 of that collection first (Reverse collection on this bill), then edit.');
  PERFORM pg_temp.eqt('e6 audit clean', (SELECT count(*)::text FROM public.audit_sale_ledger(t)), '0');
  ok := ok || 'e: 100 of 120 reversed: floor for plain UPDATE / edit is 20; edit_sale sentence names Reverse collection'::text;

  -- f: void / delete refused
  PERFORM public.process_sale(p_id => k || 'F', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 60);
  PERFORM public.settle_sale_payment(p_sale_id => k || 'F', p_amount => 120, p_tenant_id => t, p_method => 'CASH', p_date => '2026-12-12');
  SELECT id INTO v_coll FROM public.account_transactions WHERE ref_id = k || 'F' AND note = 'Collection on sale';
  PERFORM public.void_sale(p_id => k || 'F', p_reason => 'test', p_user_id => u);
  PERFORM pg_temp.eqt('f1 voided', pg_temp.rev(k || 'F', v_coll, 10, 'x', 'op6'),
    'P0001|BILL_NOT_LIVE|This bill is voided or deleted, so there is no collection to reverse on it.');
  ok := ok || 'f: voided bill refused'::text;

  -- g: only a later collection: not the till row, not another bill's row
  PERFORM public.process_sale(p_id => k || 'G', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 100,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 50);
  PERFORM public.settle_sale_payment(p_sale_id => k || 'G', p_amount => 50, p_tenant_id => t, p_method => 'CASH', p_date => '2026-12-12');
  SELECT id INTO v_coll FROM public.account_transactions WHERE ref_id = k || 'G' AND note = 'POS sale';
  PERFORM pg_temp.eqt('g0 till row exists', (v_coll IS NOT NULL)::text, 'true');
  PERFORM pg_temp.eqt('g1 till row', left(pg_temp.rev(k || 'G', v_coll, 10, 'x', 'op7'), 25), 'P0001|NOT_A_COLLECTION|Th');
  SELECT id INTO v_coll FROM public.account_transactions WHERE ref_id = k || 'E' AND note = 'Collection on sale';
  PERFORM pg_temp.eqt('g2 other bill', left(pg_temp.rev(k || 'G', v_coll, 10, 'x', 'op8'), 25), 'P0001|NOT_A_COLLECTION|Th');
  PERFORM pg_temp.eqt('g3 unchanged', pg_temp.state(k || 'G'),
    '100.00 CASH PAID | 2026-12-12 CASH 50.00 Collection on sale ; 2026-12-10 CASH 50.00 POS sale');
  ok := ok || 'g: till row and another bill''s collection refused (NOT_A_COLLECTION)'::text;

  -- i: named client with a collection (direct raise): balance follows
  v_cl := k || 'CL';
  INSERT INTO public.clients (id, tenant_id, name) VALUES (v_cl, t, 'test client');
  PERFORM public.process_sale(p_id => k || 'I', p_shop_id => v_cl, p_items => '[]'::jsonb, p_total_amount => 300,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 100);
  UPDATE public.sales SET "paidAmount" = 300, "paymentStatus" = 'PAID' WHERE id = k || 'I';
  SELECT COALESCE(outstanding_balance, 0) INTO v_bal0 FROM public.clients WHERE id = v_cl;
  PERFORM pg_temp.eqt('i1', pg_temp.rev(k || 'I', NULL, 150, 'client paid 50', 'op9'), '150.00 150.00 PARTIAL false');
  SELECT COALESCE(outstanding_balance, 0) INTO v_bal1 FROM public.clients WHERE id = v_cl;
  PERFORM pg_temp.eqt('i2 balance +150', (v_bal1 - v_bal0)::numeric(12,2)::text, '150.00');
  PERFORM pg_temp.eqt('i3 invoice follows', (SELECT format('%s %s', paid_amount::numeric(12,2), payment_status)
      FROM public.invoices WHERE id = 'INV-' || k || 'I' AND deleted_at IS NULL), '150.00 PARTIAL');
  PERFORM pg_temp.eqt('i4 audit clean', (SELECT count(*)::text FROM public.audit_sale_ledger(t)), '0');
  ok := ok || format('i: named client: 150 of 200 reversed, outstanding %s -> %s; invoice follows', v_bal0, v_bal1);

  -- k: Tester's case: named client, receipt 500 + a collection of 100, edit to 300.
  -- Only 100 can be reversed here; the other 200 is receipt money.
  INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'CL2', t, 'test client 2');
  PERFORM public.process_sale(p_id => k || 'K', p_shop_id => k || 'CL2', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CASH', p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM public.settle_client_payment(p_id => k || 'P1', p_tenant_id => t, p_client_id => k || 'CL2', p_amount => 500,
    p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text, p_bills => ARRAY[k || 'K']);
  UPDATE public.sales SET "paidAmount" = 600 WHERE id = k || 'K';
  PERFORM pg_temp.eqt('k0', (SELECT format('%s %s | %s', "paidAmount"::numeric(12,2), receipt_paid::numeric(12,2), pg_temp.rows(k || 'K'))
      FROM public.sales WHERE id = k || 'K'), '600.00 500.00 | 2026-12-11 CASH 100.00 Collection on sale');
  PERFORM pg_temp.eqt('k1 sentence', pg_temp.try_sql(format(
      'SELECT public.edit_sale(p_id => %L, p_items => %L::jsonb, p_total_amount => 50, p_payment_method => %L, p_payment_status => %L, p_paid_amount => 50, p_date => %L, p_shop_id => %L, p_user_id => %L, p_tenant_id => %L)',
      k || 'K', '[]', 'CASH', 'PAID', '2026-12-10', k || 'CL2', u, t)),
    -- 20270233: the floor is the collection only; receipt money re-spreads
    -- (receipt_money_respreads_test.sql), so the sentence names only the collection.
    'P0001|PAID_BELOW_COLLECTED|PAID_BELOW_COLLECTED: ' || chr(8377) || '100.00 was collected on this bill later, more than the new total '
    || chr(8377) || '50.00. Reverse ' || chr(8377) || '50.00 of that collection first (Reverse collection on this bill), then edit.');
  ok := ok || 'k: receipt 500 + collection 100, edit to 50: asks to reverse 50 of the collection only (20270233)'::text;

  -- l: same op id on another bill; m: NaN / Infinity; n: deleted account
  PERFORM pg_temp.eqt('l1 op reused', pg_temp.rev(k || 'K', NULL, 10, 'x', 'op1'),
    '22023|OP_ID_REUSED|This operation id was already used for another action. Send a new one.');
  PERFORM pg_temp.eqt('l2 nothing written', pg_temp.rows(k || 'K'), '2026-12-11 CASH 100.00 Collection on sale');
  PERFORM pg_temp.eqt('m1 NaN', pg_temp.rev(k || 'K', NULL, 'NaN'::numeric, 'x', 'op10'),
    '22023|REVERSE_AMOUNT|The amount to reverse must be more than zero.');
  PERFORM pg_temp.eqt('m2 Infinity', pg_temp.rev(k || 'K', NULL, 'Infinity'::numeric, 'x', 'op11'),
    '22023|REVERSE_AMOUNT|The amount to reverse must be more than zero.');
  PERFORM pg_temp.eqt('m3 -1', pg_temp.rev(k || 'K', NULL, -1, 'x', 'op12'),
    '22023|REVERSE_AMOUNT|The amount to reverse must be more than zero.');
  ok := ok || 'l: same op id on another bill refused (OP_ID_REUSED), nothing written; m: NaN, Infinity, -1 refused (REVERSE_AMOUNT)'::text;

  PERFORM public.process_sale(p_id => k || 'N', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 100,
    p_payment_method => 'CASH', p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM public.settle_sale_payment(p_sale_id => k || 'N', p_amount => 80, p_tenant_id => t, p_method => 'BANK', p_date => '2026-12-12');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'BANK2', t, 'Bank 2', 'BANK', 0, false);
  UPDATE public.accounts SET deleted_at = now() WHERE id = k || 'BANK';
  PERFORM pg_temp.eqt('n1', pg_temp.rev(k || 'N', NULL, 30, 'x', 'op13'), '30.00 50.00 PARTIAL false');
  PERFORM pg_temp.eqt('n2 routed', (SELECT format('%s %s', account_id, mode) FROM public.account_transactions
      WHERE ref_id = k || 'N' AND note = 'Collection reversed'), k || 'BANK2 BANK');
  SELECT id INTO v_coll FROM public.account_transactions WHERE ref_id = k || 'N' AND note = 'Collection on sale';
  PERFORM pg_temp.eqt('n3 rest', pg_temp.rev(k || 'N', v_coll, NULL, 'x', 'op14'), '50.00 0.00 UNPAID false');
  PERFORM pg_temp.eqt('n4 full', pg_temp.rev(k || 'N', v_coll, NULL, 'x', 'op15'),
    'P0001|NOTHING_TO_REVERSE|This collection has already been reversed in full.');
  ok := ok || 'n: collection account deleted: reversal goes to the shop''s BANK account (as a cash refund routes); fully reversed by id: NOTHING_TO_REVERSE'::text;

  -- j: restore guard still first; one function each
  PERFORM pg_temp.eqt('j1', (SELECT (position('is_restoring()' in prosrc) < position('app.collection_reverse' in prosrc))::text
     FROM pg_proc WHERE oid = 'public.post_sale_to_ledger()'::regprocedure), 'true');
  PERFORM pg_temp.eqt('j2', (SELECT count(*)::text FROM pg_proc WHERE proname = 'reverse_sale_collection'), '1');
  ok := ok || 'j: restore guard first; one reverse_sale_collection'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, E'\n  ');
END
$t$;
