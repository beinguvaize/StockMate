-- The bill number Edit bill writes (20270304). Ends in RAISE EXCEPTION, so it always rolls
-- back: 'RESULT n of m wrong'. Each check is a NOTICE: ok or WRONG.
CREATE TEMP TABLE res (n serial, ok boolean) ON COMMIT PRESERVE ROWS;
CREATE OR REPLACE FUNCTION pg_temp.eq(p_label text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO res (ok) VALUES (p_got IS NOT DISTINCT FROM p_want);
  RAISE NOTICE '%', CASE WHEN p_got IS NOT DISTINCT FROM p_want THEN 'ok     ' || p_label ELSE 'WRONG  ' || p_label || ': ' || COALESCE(p_got, 'none') || ', want ' || COALESCE(p_want, 'none') END;
END $$;
CREATE TEMP TABLE shop (t uuid, u uuid, other uuid) ON COMMIT PRESERVE ROWS;
INSERT INTO shop VALUES (gen_random_uuid(), gen_random_uuid(), gen_random_uuid());
-- A bill of one line per number, saved the way the apps save it, then put on one bill_id.
CREATE OR REPLACE FUNCTION pg_temp.bill(p_bill text, p_nos text[]) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  FOR i IN 1 .. array_length(p_nos, 1) LOOP
    PERFORM public.process_purchase(p_id => p_bill || '-' || i, p_product_id => 'EBN-P', p_quantity => 1, p_total_amount => 100 * i, p_supplier_id => 'EBN-S', p_payment_type => 'CREDIT',
      p_date => '2026-12-20', p_notes => 'note ' || i, p_user_id => (SELECT u::text FROM shop), p_tenant_id => (SELECT t FROM shop), p_bill_no => p_nos[i]);
    UPDATE public.purchases SET bill_id = p_bill, bill_no = p_nos[i] WHERE id = p_bill || '-' || i;
  END LOOP;
END $$;
-- Edit bill with every line as it is and this number in the field
CREATE OR REPLACE FUNCTION pg_temp.edit(p_bill text, p_no text) RETURNS text LANGUAGE sql AS $$
  SELECT public.edit_purchase_bill((SELECT t FROM shop), p_bill, 'EBN-S', 'CREDIT', '2026-12-20', p_no,
    (SELECT jsonb_agg(jsonb_build_object('id', id, 'product_id', linked_product_id, 'quantity', quantity, 'total_amount', total_amount, 'notes', notes) ORDER BY id)
       FROM public.purchases WHERE tenant_id = (SELECT t FROM shop) AND bill_id = p_bill AND deleted_at IS NULL), (SELECT u::text FROM shop)) ->> 'lines_updated' $$;
CREATE OR REPLACE FUNCTION pg_temp.nos(p_bill text) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(COALESCE(quote_literal(bill_no), 'none'), ' ' ORDER BY id) FROM public.purchases WHERE tenant_id = (SELECT t FROM shop) AND bill_id = p_bill AND deleted_at IS NULL $$;
CREATE OR REPLACE FUNCTION pg_temp.rest(p_bill text) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(concat_ws(',', id, linked_product_id, quantity, total_amount, notes, supplier_id, date, payment_type, paid_amount), ' ' ORDER BY id) FROM public.purchases WHERE bill_id = p_bill AND tenant_id = (SELECT t FROM shop) $$;

DO $t$
DECLARE t uuid := (SELECT s.t FROM shop s); u uuid := (SELECT s.u FROM shop s); o uuid := (SELECT s.other FROM shop s); m text; r record;
BEGIN
  INSERT INTO public.tenants (id, name, plan, status) VALUES (t, 'one', 'PRO', 'ACTIVE'), (o, 'two', 'PRO', 'ACTIVE');
  INSERT INTO public.gl_accounts (tenant_id, code, name, type, category, normal_balance)
  SELECT s, c, c, y, y, b FROM unnest(ARRAY[t, o]) s, (VALUES ('1000', 'ASSET', 'DEBIT'), ('1100', 'ASSET', 'DEBIT'), ('1200', 'ASSET', 'DEBIT'), ('1250', 'ASSET', 'DEBIT'), ('1300', 'ASSET', 'DEBIT'), ('2000', 'LIABILITY', 'CREDIT'),
    ('2200', 'LIABILITY', 'CREDIT'), ('4000', 'REVENUE', 'CREDIT'), ('5000', 'EXPENSE', 'DEBIT')) a(c, y, b) WHERE NOT EXISTS (SELECT 1 FROM public.gl_accounts g WHERE g.tenant_id = s);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'owner', t, ARRAY['OWNER']);
  INSERT INTO public.business_profile (id, tenant_id, tax_mode) VALUES ('EBN-BP', t, 'NONE');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES ('EBN-CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (tenant_id, name, type) VALUES (t, 'W', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice") VALUES ('EBN-P', t, 'p', 5, 10), ('EBN-P2', o, 'p', 5, 10);
  INSERT INTO public.suppliers (id, tenant_id, name) VALUES ('EBN-S', t, 's'), ('EBN-S2', o, 's');
  PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', u, 'role', 'authenticated')::text, true), set_config('request.jwt.claim.sub', u::text, true);

  FOR r IN SELECT * FROM (VALUES
    -- the number was not changed
    ('EBN-01', ARRAY['INV 1', 'INV 2'],          'INV 1',   '''INV 1'' ''INV 2''',          'two numbers, saved with the first'),
    ('EBN-02', ARRAY['INV 1', 'INV 2'],          'INV 2',   '''INV 1'' ''INV 2''',          'two numbers, saved with the second'),
    ('EBN-03', ARRAY['INV 1', 'INV 2'],          ' INV 1 ', '''INV 1'' ''INV 2''',          'spaces around it'),
    ('EBN-04', ARRAY[NULL, 'INV 3'],             NULL,      'none ''INV 3''',               'none and a number, saved with an empty field'),
    ('EBN-05', ARRAY[NULL, 'INV 3'],             '',        'none ''INV 3''',               'the same, empty text'),
    ('EBN-06', ARRAY[NULL, 'INV 3'],             'INV 3',   'none ''INV 3''',               'none and a number, saved with the number'),
    ('EBN-07', ARRAY['INV 1', 'INV 2', 'INV 1'], 'INV 1',   '''INV 1'' ''INV 2'' ''INV 1''', 'three lines, two numbers'),
    -- the number was changed
    ('EBN-08', ARRAY['INV 1', 'INV 2'],          'INV 9',   '''INV 9'' ''INV 9''',          'a new number goes on every line'),
    ('EBN-09', ARRAY[NULL, 'INV 3'],             'INV 9',   '''INV 9'' ''INV 9''',          'also where a line had none'),
    ('EBN-10', ARRAY['INV 1', 'INV 2'],          NULL,      'none none',                    'an emptied field takes it off every line'),
    -- a bill with one number, or none
    ('EBN-11', ARRAY['INV 1', 'INV 1'],          'INV 1',   '''INV 1'' ''INV 1''',          'one number, not changed'),
    ('EBN-12', ARRAY['INV 1', 'INV 1'],          'INV 9',   '''INV 9'' ''INV 9''',          'one number, changed'),
    ('EBN-13', ARRAY['INV 1', 'INV 1'],          NULL,      'none none',                    'one number, taken off'),
    ('EBN-14', ARRAY[NULL, NULL]::text[],        NULL,      'none none',                    'no number, not changed'),
    ('EBN-15', ARRAY[NULL, NULL]::text[],        'INV 9',   '''INV 9'' ''INV 9''',          'no number, given one'),
    ('EBN-16', ARRAY['INV 1'],                   'INV 1',   '''INV 1''',                    'one line, not changed'),
    ('EBN-17', ARRAY['INV 1'],                   'INV 9',   '''INV 9''',                    'one line, changed'),
    -- the same number in another spelling: only its own lines take it
    ('EBN-31', ARRAY['INV 1', 'INV 2'],          'inv 1',   '''inv 1'' ''INV 2''',          'small letters: the other line keeps its number'),
    ('EBN-32', ARRAY['INV 1', 'INV 2'],          'INV2',    '''INV 1'' ''INV2''',           'without its space: the same'),
    ('EBN-33', ARRAY['INV 1', 'INV 1'],          'inv 1',   '''inv 1'' ''inv 1''',          'one number, another spelling: every line'),
    ('EBN-34', ARRAY['INV 1', 'inv1'],           'INV 1',   '''INV 1'' ''inv1''',           'two spellings, not changed'),
    ('EBN-35', ARRAY[NULL, 'INV 3'],             'inv 3',   'none ''inv 3''',               'none and a number, another spelling'),
    ('EBN-36', ARRAY['INV 1'],                   'INV1',    '''INV1''',                     'one line, another spelling'),
    ('EBN-18', ARRAY['INV 1'],                   NULL,      'none',                         'one line, taken off')
  ) c(bill, nos, sent, want, label) LOOP
    PERFORM pg_temp.bill(r.bill, r.nos);
    m := pg_temp.rest(r.bill);
    PERFORM pg_temp.edit(r.bill, r.sent);
    PERFORM pg_temp.eq(r.label, pg_temp.nos(r.bill), r.want);
    IF r.bill = 'EBN-01' THEN PERFORM pg_temp.eq('nothing else on the lines moves', pg_temp.rest(r.bill), m); END IF;
  END LOOP;

  -- another shop with a bill of the same id: not written to, and its number does not count
  PERFORM pg_temp.bill('EBN-20', ARRAY['INV 1', 'INV 2']);
  INSERT INTO public.purchases (id, tenant_id, bill_id, bill_no, linked_product_id, quantity, total_amount, supplier_id, payment_type, date)
  VALUES ('EBN-20-other', o, 'EBN-20', 'INV 9', 'EBN-P2', 1, 10, 'EBN-S2', 'CREDIT', '2026-12-20');
  m := pg_temp.nos('EBN-07');
  PERFORM pg_temp.edit('EBN-20', 'INV 9');
  PERFORM pg_temp.eq('a number only another shop''s bill has is a new number', pg_temp.nos('EBN-20'), '''INV 9'' ''INV 9''');
  PERFORM pg_temp.edit('EBN-20', 'INV 8');
  PERFORM pg_temp.eq('another shop''s bill is not touched', (SELECT bill_no FROM public.purchases WHERE id = 'EBN-20-other'), 'INV 9');
  PERFORM pg_temp.eq('no other bill of this shop is touched', pg_temp.nos('EBN-07'), m);

  RAISE EXCEPTION 'RESULT % of % wrong', (SELECT count(*) FROM res WHERE NOT ok), (SELECT count(*) FROM res);
END $t$;
