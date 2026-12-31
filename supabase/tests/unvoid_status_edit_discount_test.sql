-- ==============================================================
-- Un-void restores the invoice status; edit_sale saves the discount (20270179)
-- ==============================================================
-- Side-effect-free: one DO block that ends in RAISE EXCEPTION, so it always
-- rolls back. A pass ends with 'ALL OK' and the list of checks; a failed
-- check raises 'FAIL ...'. Builds its own throwaway shop (fresh ids per run).
-- Run on DEV. Before 20270179, check a1 fails (un-void writes DRAFT) and
-- check b1 fails (edit_sale has no p_discount).
--
--   a1 ISSUED automatic invoice: void -> CANCELLED; un-void -> ISSUED, memory cleared
--   a2 PAID-status automatic invoice: void / un-void -> PAID
--   a3 cancelled by 20270178 before this fix (nothing remembered) -> DRAFT
--   a4 already CANCELLED before the void -> stays CANCELLED after un-void
--   a5 a GST invoice of the voided bill is not touched
--   a6 restore guard: app.restoring on -> void leaves the invoice alone
--   b1 edit_sale(p_discount => 25) stores 25; every other figure equals a twin
--      edited without the discount (no calculation changed)
--   b2 the old call (no p_discount) leaves the stored discount as it is
--   b3 p_discount => 0 clears it
--   b4 exactly one edit_sale; authenticated may call it, anon may not

CREATE OR REPLACE FUNCTION pg_temp.st(p_label text, p_id text, p_status text, p_before text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE r record;
BEGIN
  SELECT status, status_before_cancel AS sbc, deleted_at INTO r FROM public.invoices WHERE id = p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'FAIL %: invoice % missing', p_label, p_id; END IF;
  IF r.status IS DISTINCT FROM p_status OR r.sbc IS DISTINCT FROM p_before OR r.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL %: invoice % is status % (remembered %), want % (remembered %)',
      p_label, p_id, r.status, r.sbc, p_status, p_before;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.sell(p_id text, p_client text, p_total numeric, p_method text, p_status text, p_paid numeric, p_disc numeric DEFAULT 0)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sale(
    p_id             => p_id,
    p_shop_id        => p_client,
    p_items          => '[]'::jsonb,
    p_total_amount   => p_total,
    p_discount       => p_disc,
    p_payment_method => p_method,
    p_payment_status => p_status,
    p_date           => '2026-12-01',
    p_user_id        => current_setting('uvd_test.user')::uuid,
    p_tenant_id      => current_setting('uvd_test.tenant')::uuid,
    p_paid_amount    => p_paid);
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t   uuid := gen_random_uuid();
  u   uuid := gen_random_uuid();
  k   text;
  c   text;
  s1  record;
  s2  record;
  ok  text[] := ARRAY[]::text[];
BEGIN
  k := 'UVD' || tag || '-';
  c := k || 'C1';
  PERFORM set_config('uvd_test.tenant', t::text, true);
  PERFORM set_config('uvd_test.user', u::text, true);
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'Unvoid status test ' || tag, 'uvd-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'uvd test owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default)
  VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.clients (id, tenant_id, name, credit_limit) VALUES (c, t, 'uvd client', 0);

  -- a1. ISSUED automatic invoice
  PERFORM pg_temp.sell(k || 'A1', c, 100, 'CASH', 'PAID', 100);
  UPDATE public.invoices SET status = 'ISSUED' WHERE id = 'INV-' || k || 'A1';
  PERFORM public.void_sale(k || 'A1', 'test', u);
  PERFORM pg_temp.st('a1 voided', 'INV-' || k || 'A1', 'CANCELLED', 'ISSUED');
  PERFORM public.unvoid_sale(k || 'A1', 100, u);
  PERFORM pg_temp.st('a1 unvoided', 'INV-' || k || 'A1', 'ISSUED', NULL);
  ok := ok || 'a1: ISSUED -> void CANCELLED -> unvoid ISSUED'::text;

  -- a2. PAID status
  PERFORM pg_temp.sell(k || 'A2', c, 100, 'CASH', 'PAID', 100);
  UPDATE public.invoices SET status = 'PAID' WHERE id = 'INV-' || k || 'A2';
  PERFORM public.void_sale(k || 'A2', 'test', u);
  PERFORM pg_temp.st('a2 voided', 'INV-' || k || 'A2', 'CANCELLED', 'PAID');
  PERFORM public.unvoid_sale(k || 'A2', 100, u);
  PERFORM pg_temp.st('a2 unvoided', 'INV-' || k || 'A2', 'PAID', NULL);
  ok := ok || 'a2: PAID -> void -> unvoid PAID'::text;

  -- a3. cancelled before this fix: nothing remembered -> DRAFT
  PERFORM pg_temp.sell(k || 'A3', c, 100, 'CASH', 'PAID', 100);
  UPDATE public.invoices SET status = 'ISSUED' WHERE id = 'INV-' || k || 'A3';
  PERFORM public.void_sale(k || 'A3', 'test', u);
  UPDATE public.invoices SET status_before_cancel = NULL WHERE id = 'INV-' || k || 'A3';
  PERFORM public.unvoid_sale(k || 'A3', 100, u);
  PERFORM pg_temp.st('a3 legacy', 'INV-' || k || 'A3', 'DRAFT', NULL);
  ok := ok || 'a3: cancelled with nothing remembered -> unvoid DRAFT'::text;

  -- a4. already cancelled before the void
  PERFORM pg_temp.sell(k || 'A4', c, 100, 'CASH', 'PAID', 100);
  UPDATE public.invoices SET status = 'CANCELLED' WHERE id = 'INV-' || k || 'A4';
  PERFORM public.void_sale(k || 'A4', 'test', u);
  PERFORM pg_temp.st('a4 voided', 'INV-' || k || 'A4', 'CANCELLED', 'CANCELLED');
  PERFORM public.unvoid_sale(k || 'A4', 100, u);
  PERFORM pg_temp.st('a4 unvoided', 'INV-' || k || 'A4', 'CANCELLED', NULL);
  ok := ok || 'a4: cancelled before the void stays CANCELLED'::text;

  -- a5. GST invoice of the bill untouched by void / unvoid
  PERFORM pg_temp.sell(k || 'A5', c, 100, 'CASH', 'PAID', 100);
  INSERT INTO public.invoices (id, tenant_id, invoice_number, client_id, client_name, sale_id,
                               invoice_date, grand_total, paid_amount, payment_status, status)
  VALUES (k || 'GST', t, k || 'GST', c, 'uvd client', k || 'A5', '2026-12-01', 100, 100, 'PAID', 'ISSUED');
  PERFORM public.void_sale(k || 'A5', 'test', u);
  PERFORM pg_temp.st('a5 gst voided', k || 'GST', 'ISSUED', NULL);
  PERFORM public.unvoid_sale(k || 'A5', 100, u);
  PERFORM pg_temp.st('a5 gst unvoided', k || 'GST', 'ISSUED', NULL);
  ok := ok || 'a5: GST invoice untouched'::text;

  -- a6. restore guard
  PERFORM pg_temp.sell(k || 'A6', c, 100, 'CASH', 'PAID', 100);
  UPDATE public.invoices SET status = 'ISSUED' WHERE id = 'INV-' || k || 'A6';
  PERFORM set_config('app.restoring', 'on', true);
  UPDATE public.sales SET voided_at = now() WHERE id = k || 'A6';
  PERFORM pg_temp.st('a6 restoring', 'INV-' || k || 'A6', 'ISSUED', NULL);
  PERFORM set_config('app.restoring', '', true);
  ok := ok || 'a6: app.restoring on -> invoice untouched'::text;

  -- b1. discount in the edit call; twin without it -> every other figure equal
  PERFORM pg_temp.sell(k || 'B1', c, 200, 'CASH', 'PAID', 200);
  PERFORM pg_temp.sell(k || 'B1T', c, 200, 'CASH', 'PAID', 200);
  PERFORM public.edit_sale(p_id => k || 'B1', p_items => '[]'::jsonb, p_total_amount => 175, p_payment_method => 'CASH',
    p_payment_status => 'PAID', p_paid_amount => 175, p_date => '2026-12-01', p_shop_id => c, p_user_id => u,
    p_tenant_id => t, p_gst_after_discount => true, p_discount => 25);
  PERFORM public.edit_sale(p_id => k || 'B1T', p_items => '[]'::jsonb, p_total_amount => 175, p_payment_method => 'CASH',
    p_payment_status => 'PAID', p_paid_amount => 175, p_date => '2026-12-01', p_shop_id => c, p_user_id => u,
    p_tenant_id => t, p_gst_after_discount => true);
  SELECT discount, "totalAmount" ta, "paidAmount" pa, "paymentStatus" ps, "totalCogs" tc, gst_after_discount g INTO s1
    FROM public.sales WHERE id = k || 'B1';
  SELECT discount, "totalAmount" ta, "paidAmount" pa, "paymentStatus" ps, "totalCogs" tc, gst_after_discount g INTO s2
    FROM public.sales WHERE id = k || 'B1T';
  IF s1.discount IS DISTINCT FROM 25 THEN RAISE EXCEPTION 'FAIL b1: discount %, want 25', s1.discount; END IF;
  IF (s1.ta, s1.pa, s1.ps, s1.tc, s1.g) IS DISTINCT FROM (s2.ta, s2.pa, s2.ps, s2.tc, s2.g) THEN
    RAISE EXCEPTION 'FAIL b1: figures differ from the twin: % vs %', s1, s2;
  END IF;
  ok := ok || 'b1: edit_sale(p_discount 25) stores 25; totals/paid/status/cogs/gst rule equal the twin'::text;

  -- b2. old call (no p_discount, as an old queued op replays) keeps the stored discount
  PERFORM pg_temp.sell(k || 'B2', c, 200, 'CASH', 'PAID', 190, 10);
  PERFORM public.edit_sale(p_id => k || 'B2', p_items => '[]'::jsonb, p_total_amount => 180, p_payment_method => 'CASH',
    p_payment_status => 'PAID', p_paid_amount => 180, p_date => '2026-12-01', p_shop_id => c, p_user_id => u, p_tenant_id => t);
  IF (SELECT discount FROM public.sales WHERE id = k || 'B2') IS DISTINCT FROM 10 THEN
    RAISE EXCEPTION 'FAIL b2: old call changed the discount to %', (SELECT discount FROM public.sales WHERE id = k || 'B2');
  END IF;
  ok := ok || 'b2: old call without p_discount keeps 10'::text;

  -- b3. 0 clears it
  PERFORM public.edit_sale(p_id => k || 'B2', p_items => '[]'::jsonb, p_total_amount => 180, p_payment_method => 'CASH',
    p_payment_status => 'PAID', p_paid_amount => 180, p_date => '2026-12-01', p_shop_id => c, p_user_id => u,
    p_tenant_id => t, p_discount => 0);
  IF (SELECT discount FROM public.sales WHERE id = k || 'B2') IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION 'FAIL b3: discount not cleared';
  END IF;
  ok := ok || 'b3: p_discount 0 clears it'::text;

  -- b4. one signature, grants
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'edit_sale' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'FAIL b4: edit_sale overloads: %',
      (SELECT string_agg(oid::regprocedure::text, ' ; ') FROM pg_proc WHERE proname = 'edit_sale');
  END IF;
  IF has_function_privilege('anon', 'public.edit_sale(text,jsonb,numeric,text,text,numeric,text,text,uuid,uuid,boolean,numeric)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.edit_sale(text,jsonb,numeric,text,text,numeric,text,text,uuid,uuid,boolean,numeric)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL b4: grants wrong';
  END IF;
  ok := ok || 'b4: one edit_sale; authenticated yes, anon no'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END
$t$;

-- --------------------------------------------------------------
-- Part 2 (run as its own statement): shop restore and the new column
-- --------------------------------------------------------------
--   r1 a backup taken now carries status_before_cancel and restores it exactly
--   r2 a backup file from before the column (no such key in invoices rows)
--      restores: the column comes back NULL, every other invoice field equal,
--      and un-voiding afterwards falls back to DRAFT
-- Throwaway shop, ends in a RAISE, nothing persists.

DO $r$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t   uuid := gen_random_uuid();
  u   uuid := gen_random_uuid();
  k   text;
  c   text;
  r   record;
  v_job  uuid;
  v_page jsonb;
  v_off  int;
  v_chunk int;
  v_before jsonb;
  v_after  jsonb;
  ok  text[] := ARRAY[]::text[];
BEGIN
  k := 'UVR' || tag || '-';
  c := k || 'C1';
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'Unvoid restore test ' || tag, 'uvr-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'uvr test owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default)
  VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.clients (id, tenant_id, name, credit_limit) VALUES (c, t, 'uvr client', 0);
  PERFORM public.process_sale(p_id => k || 'S', p_shop_id => c, p_items => '[]'::jsonb, p_total_amount => 100,
    p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => '2026-12-01', p_user_id => u, p_tenant_id => t,
    p_paid_amount => 100);
  UPDATE public.invoices SET status = 'ISSUED' WHERE id = 'INV-' || k || 'S';
  PERFORM public.void_sale(k || 'S', 'test', u);
  SELECT to_jsonb(i) INTO v_before FROM public.invoices i WHERE id = 'INV-' || k || 'S';
  IF v_before ->> 'status_before_cancel' IS DISTINCT FROM 'ISSUED' THEN
    RAISE EXCEPTION 'FAIL r0: setup, remembered %', v_before ->> 'status_before_cancel';
  END IF;

  -- r1. backup now -> restore -> identical, remembered status kept
  v_job := public.restore_begin(t, '{"source":"uvd_test"}');
  FOR r IN SELECT * FROM public.shop_backup_tables() LOOP
    v_off := 0; v_chunk := 0;
    LOOP
      v_page := public.export_shop_table(t, r.table_name, v_off, 1000);
      PERFORM public.restore_stage(v_job, r.table_name, v_chunk, v_page);
      EXIT WHEN jsonb_array_length(v_page) < 1000;
      v_off := v_off + 1000; v_chunk := v_chunk + 1;
    END LOOP;
  END LOOP;
  PERFORM public.restore_apply(v_job);
  SELECT to_jsonb(i) INTO v_after FROM public.invoices i WHERE id = 'INV-' || k || 'S';
  IF v_after IS DISTINCT FROM v_before THEN
    RAISE EXCEPTION 'FAIL r1: invoice after restore % differs from %', v_after, v_before;
  END IF;
  ok := ok || 'r1: backup with the column round-trips the invoice exactly'::text;

  -- r2. a file from before the column: invoices rows without the key
  v_job := public.restore_begin(t, '{"source":"uvd_test_old"}');
  FOR r IN SELECT * FROM public.shop_backup_tables() LOOP
    v_off := 0; v_chunk := 0;
    LOOP
      v_page := public.export_shop_table(t, r.table_name, v_off, 1000);
      IF r.table_name = 'invoices' THEN
        SELECT COALESCE(jsonb_agg(x - 'status_before_cancel'), '[]'::jsonb) INTO v_page FROM jsonb_array_elements(v_page) x;
      END IF;
      PERFORM public.restore_stage(v_job, r.table_name, v_chunk, v_page);
      EXIT WHEN jsonb_array_length(v_page) < 1000;
      v_off := v_off + 1000; v_chunk := v_chunk + 1;
    END LOOP;
  END LOOP;
  PERFORM public.restore_apply(v_job);
  SELECT to_jsonb(i) INTO v_after FROM public.invoices i WHERE id = 'INV-' || k || 'S';
  IF v_after ->> 'status_before_cancel' IS NOT NULL
     OR (v_after - 'status_before_cancel') IS DISTINCT FROM (v_before - 'status_before_cancel') THEN
    RAISE EXCEPTION 'FAIL r2: old-file restore gave % (want % without the remembered status)', v_after, v_before;
  END IF;
  -- restore_apply leaves app.restoring on for the rest of this transaction;
  -- in the app the restore and the un-void are separate requests.
  PERFORM set_config('app.restoring', '', true);
  PERFORM public.unvoid_sale(k || 'S', 100, u);
  IF (SELECT status FROM public.invoices WHERE id = 'INV-' || k || 'S') IS DISTINCT FROM 'DRAFT' THEN
    RAISE EXCEPTION 'FAIL r2: un-void after old-file restore gave %', (SELECT status FROM public.invoices WHERE id = 'INV-' || k || 'S');
  END IF;
  ok := ok || 'r2: backup from before the column restores (NULL), un-void then DRAFT'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END
$r$;
