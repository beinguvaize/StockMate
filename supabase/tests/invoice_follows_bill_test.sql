-- ==============================================================
-- A bill's invoices follow the bill (20270178)
-- ==============================================================
-- Exercises trg_sales_invoice_follows_bill through the real functions.
-- Side-effect-free: one DO block that ends in RAISE EXCEPTION, so it always
-- rolls back. A pass ends with 'ALL OK' and the list of checks; a failed
-- check raises 'FAIL ...'. Builds its own throwaway shop (fresh ids per run).
-- Run on DEV. Before 20270178, check a fails (invoice stays UNPAID).
--
--   a  phone UPI follow-up: a direct sales update to PAID -> invoice PAID
--   b  settle_sale_payment on a part-paid cash bill -> invoice follows, and a
--      GST invoice linked to the bill (sale_id) follows too
--   c  settle_client_payment over a credit bill -> invoice follows
--   d  void_sale -> automatic invoice CANCELLED, kept; unvoid_sale -> DRAFT,
--      paid figures follow the bill again
--   e  restore guard: with app.restoring on, the invoice is not touched
--   f  delete_sale -> the invoice is soft-deleted by delete_sale, as before
--   g  edit_sale on a paid bill -> invoice follows, stays live
--   h  sales return + reversal -> invoice still equals the bill

CREATE OR REPLACE FUNCTION pg_temp.inv(p_label text, p_id text, p_paid numeric, p_ps text, p_status text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE r record;
BEGIN
  SELECT paid_amount, payment_status, status, deleted_at INTO r FROM public.invoices WHERE id = p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'FAIL %: invoice % missing', p_label, p_id; END IF;
  IF r.paid_amount IS DISTINCT FROM p_paid OR r.payment_status IS DISTINCT FROM p_ps
     OR r.status IS DISTINCT FROM p_status OR r.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL %: invoice % is % % % (deleted %), want % % %',
      p_label, p_id, r.paid_amount, r.payment_status, r.status, r.deleted_at, p_paid, p_ps, p_status;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.sell(p_id text, p_client text, p_total numeric, p_method text, p_status text, p_paid numeric)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sale(
    p_id             => p_id,
    p_shop_id        => p_client,
    p_items          => '[]'::jsonb,
    p_total_amount   => p_total,
    p_payment_method => p_method,
    p_payment_status => p_status,
    p_date           => '2026-12-01',
    p_user_id        => current_setting('ifb_test.user')::uuid,
    p_tenant_id      => current_setting('ifb_test.tenant')::uuid,
    p_paid_amount    => p_paid);
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t   uuid := gen_random_uuid();
  u   uuid := gen_random_uuid();
  k   text;
  c   text;
  r   jsonb;
  ok  text[] := ARRAY[]::text[];
BEGIN
  k := 'IFB' || tag || '-';
  c := k || 'C1';
  PERFORM set_config('ifb_test.tenant', t::text, true);
  PERFORM set_config('ifb_test.user', u::text, true);
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'Invoice follows bill test ' || tag, 'ifb-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'ifb test owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default)
  VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.clients (id, tenant_id, name, credit_limit) VALUES (c, t, 'ifb client', 0);

  -- a. UPI bill saved unpaid, then the phone's follow-up marks it paid directly
  PERFORM pg_temp.sell(k || 'A', c, 100, 'UPI', 'UNPAID', 0);
  PERFORM pg_temp.inv('a before', 'INV-' || k || 'A', 0, 'UNPAID', 'DRAFT');
  UPDATE public.sales SET "paymentStatus" = 'PAID', "paidAmount" = 100 WHERE id = k || 'A';
  PERFORM pg_temp.inv('a after direct update', 'INV-' || k || 'A', 100, 'PAID', 'DRAFT');
  ok := ok || 'a: direct sales update to PAID -> invoice PAID 100'::text;

  -- b. cash bill part paid, then Record payment on the bill; a linked GST invoice follows too
  PERFORM pg_temp.sell(k || 'B', c, 200, 'CASH', 'PARTIAL', 50);
  PERFORM pg_temp.inv('b before', 'INV-' || k || 'B', 50, 'PARTIAL', 'DRAFT');
  INSERT INTO public.invoices (id, tenant_id, invoice_number, client_id, client_name, sale_id,
                               invoice_date, grand_total, paid_amount, payment_status, status)
  VALUES (k || 'GST', t, k || 'GST', c, 'ifb client', k || 'B', '2026-12-01', 200, 50, 'PARTIAL', 'ISSUED');
  r := public.settle_sale_payment(k || 'B', 150, t, 'CASH', DATE '2026-12-02', NULL);
  PERFORM pg_temp.inv('b auto', 'INV-' || k || 'B', 200, 'PAID', 'DRAFT');
  PERFORM pg_temp.inv('b gst', k || 'GST', 200, 'PAID', 'ISSUED');
  ok := ok || 'b: settle_sale_payment 150 -> automatic and GST invoice PAID 200'::text;

  -- c. credit bill, then a client collection
  PERFORM pg_temp.sell(k || 'CR', c, 80, 'CREDIT', 'UNPAID', NULL);
  PERFORM pg_temp.inv('c before', 'INV-' || k || 'CR', 0, 'UNPAID', 'DRAFT');
  r := public.settle_client_payment(k || 'P1', t, c, 30, DATE '2026-12-03', 'CASH', NULL, NULL, ARRAY[k || 'CR']);
  PERFORM pg_temp.inv('c after', 'INV-' || k || 'CR', 30, 'PARTIAL', 'DRAFT');
  ok := ok || 'c: collection 30 on the credit bill -> invoice PARTIAL 30'::text;

  -- d. void, then unvoid
  PERFORM public.void_sale(k || 'A', 'test', u);
  PERFORM pg_temp.inv('d voided', 'INV-' || k || 'A', 100, 'PAID', 'CANCELLED');
  -- Since 20270228 unvoid cannot set paid below money collected later on the
  -- bill (case a's direct update posted a 100 collection): 60 is refused.
  BEGIN
    PERFORM public.unvoid_sale(k || 'A', 60, u);
    RAISE EXCEPTION 'FAIL d: unvoid below the 100 collected was allowed';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'PAID_BELOW_COLLECTED%' THEN RAISE; END IF;
  END;
  PERFORM public.unvoid_sale(k || 'A', 100, u);
  PERFORM pg_temp.inv('d unvoided', 'INV-' || k || 'A', 100, 'PAID', 'DRAFT');
  ok := ok || 'd: void -> CANCELLED kept; unvoid below collected refused; unvoid with 100 -> DRAFT, paid 100 as the bill'::text;

  -- e. restore guard
  PERFORM set_config('app.restoring', 'on', true);
  UPDATE public.sales SET "paidAmount" = 10, "paymentStatus" = 'PARTIAL' WHERE id = k || 'A';
  PERFORM pg_temp.inv('e restoring', 'INV-' || k || 'A', 100, 'PAID', 'DRAFT');
  PERFORM set_config('app.restoring', '', true);
  ok := ok || 'e: app.restoring on -> invoice untouched'::text;

  -- f. delete_sale still soft-deletes the invoice
  PERFORM public.delete_sale(k || 'CR', t, u);
  IF (SELECT deleted_at FROM public.invoices WHERE id = 'INV-' || k || 'CR') IS NULL THEN
    RAISE EXCEPTION 'FAIL f: invoice of a deleted bill still live';
  END IF;
  ok := ok || 'f: delete_sale -> invoice soft-deleted'::text;

  -- g. edit_sale: cash 200 paid -> 150 paid; invoice follows and stays live
  PERFORM pg_temp.sell(k || 'G', c, 200, 'CASH', 'PAID', 200);
  PERFORM public.edit_sale(p_id => k || 'G', p_items => '[]'::jsonb, p_total_amount => 150, p_payment_method => 'CASH',
    p_payment_status => 'PAID', p_paid_amount => 150, p_date => '2026-12-01', p_shop_id => c, p_user_id => u, p_tenant_id => t);
  PERFORM pg_temp.inv('g edit', 'INV-' || k || 'G', 150, 'PAID', 'DRAFT');
  ok := ok || 'g: edit_sale 200 -> 150 paid -> invoice PAID 150, live'::text;

  -- h. a return and its reversal on a part-paid credit bill: invoice still equals the bill
  PERFORM pg_temp.sell(k || 'H', c, 100, 'CREDIT', 'PARTIAL', 30);
  PERFORM public.process_sales_return(k || 'R1', t, k || 'H', 'INV-' || k || 'H', c, 'ifb client', '[]'::jsonb, 40, 'test', DATE '2026-12-03');
  PERFORM public.reverse_sales_return(k || 'R1', t);
  PERFORM pg_temp.inv('h return', 'INV-' || k || 'H',
    (SELECT round("paidAmount"::numeric, 2) FROM public.sales WHERE id = k || 'H'),
    (SELECT "paymentStatus" FROM public.sales WHERE id = k || 'H'), 'DRAFT');
  ok := ok || 'h: return + reversal -> invoice equals the bill'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END
$t$;
