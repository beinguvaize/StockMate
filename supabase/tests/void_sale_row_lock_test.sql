-- ==============================================================
-- void_sale / till_void_sale lock the bill they read (20270232)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: nothing persists. DEV only.
-- Prints a fingerprint of everything a void writes, with the shop's
-- random tag taken out. Run it BEFORE and AFTER 20270232: the fingerprint
-- md5 must be the same (same results for single calls). After, it also
-- checks the FOR UPDATE reads are in place.
--   bill A  walk-in CASH, part paid + a later collection: void_sale
--   bill B  CREDIT for a named client: void_sale, then void_sale again (no-op)
--   bill C  walk-in UPI: till_void_sale, then again (duplicate answer)
--   bill X  unknown id: till_void_sale refused answer; void_sale error text

CREATE OR REPLACE FUNCTION pg_temp.err(p_sql text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_state text; v_msg text;
BEGIN
  EXECUTE p_sql;
  RETURN 'ok';
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT;
  RETURN v_state || '|' || v_msg;
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); k text;
  fp text := ''; j jsonb; applied boolean;
BEGIN
  k := 'VL' || tag || '-';
  applied := EXISTS (SELECT 1 FROM pg_proc WHERE oid = 'public.void_sale'::regproc AND prosrc LIKE '%20270232%');
  IF applied THEN
    IF position('WHERE id = p_id FOR UPDATE' IN (SELECT prosrc FROM pg_proc WHERE oid = 'public.void_sale'::regproc)) = 0
       OR position(E'tenant_id = v_tenant\n   FOR UPDATE' IN (SELECT prosrc FROM pg_proc WHERE oid = 'public.till_void_sale'::regproc)) = 0 THEN
      RAISE EXCEPTION 'FAIL: FOR UPDATE missing';
    END IF;
    IF (SELECT count(*) FROM pg_proc WHERE proname IN ('void_sale', 'till_void_sale') AND pronamespace = 'public'::regnamespace) <> 2 THEN
      RAISE EXCEPTION 'FAIL: overloads';
    END IF;
  END IF;

  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'void lock test ' || tag, 'vl-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'test owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES
    (k || 'CASH', t, 'Cash', 'CASH', 0, true), (k || 'UPI', t, 'UPI', 'UPI', 0, true), (k || 'BANK', t, 'Bank', 'BANK', 0, true);
  INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'CL', t, 'test client');

  PERFORM public.process_sale(p_id => k || 'A', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 60);
  PERFORM public.settle_sale_payment(p_sale_id => k || 'A', p_amount => 50, p_tenant_id => t, p_method => 'BANK', p_date => '2026-12-12');
  PERFORM public.process_sale(p_id => k || 'B', p_shop_id => k || 'CL', p_items => '[]'::jsonb, p_total_amount => 300,
    p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM public.process_sale(p_id => k || 'C', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 90,
    p_payment_method => 'UPI', p_payment_status => 'PAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 90);

  fp := fp || 'A:' || pg_temp.err(format('SELECT public.void_sale(%L, %L, %L::uuid)', k || 'A', 'test', u));
  fp := fp || ' B:' || pg_temp.err(format('SELECT public.void_sale(%L, %L, %L::uuid)', k || 'B', 'test', u));
  fp := fp || ' B2:' || pg_temp.err(format('SELECT public.void_sale(%L, %L, %L::uuid)', k || 'B', 'again', u));
  j := public.till_void_sale(k || 'C', 'till test');
  fp := fp || ' C:' || (j - 'server_time' - 'voided_at')::text;
  j := public.till_void_sale(k || 'C', 'till again');
  fp := fp || ' C2:' || (j - 'server_time' - 'voided_at')::text;
  j := public.till_void_sale(k || 'X', 'nope');
  fp := fp || ' X:' || (j - 'server_time' - 'exception_id')::text;
  fp := fp || ' Xv:' || pg_temp.err(format('SELECT public.void_sale(%L, %L, %L::uuid)', k || 'X', 'test', u));

  fp := fp || ' sales:' || (SELECT string_agg(format('%s %s %s %s %s %s', id, "paymentStatus", status, void_reason,
          voided_at IS NOT NULL, "paidAmount"::numeric(12,2)), ';' ORDER BY id) FROM public.sales WHERE tenant_id = t);
  fp := fp || ' ledger:' || COALESCE((SELECT string_agg(format('%s %s %s %s %s', ref_id, direction, mode, amount::numeric(12,2), note), ';'
          ORDER BY ref_id, note, amount) FROM public.account_transactions WHERE tenant_id = t), '-');
  fp := fp || ' client:' || (SELECT COALESCE(outstanding_balance, 0)::numeric(12,2)::text FROM public.clients WHERE id = k || 'CL');
  fp := fp || ' inv:' || COALESCE((SELECT string_agg(format('%s %s %s', id, status, payment_status), ';' ORDER BY id)
          FROM public.invoices WHERE tenant_id = t AND deleted_at IS NULL), '-');
  fp := fp || ' gl:' || COALESCE((SELECT string_agg(format('%s %s %s', j2.reference_type, CASE WHEN j2.reference_type = 'SALE_RECEIPT' THEN 'ATX' ELSE j2.reference_id END, l.total), ';'
          ORDER BY j2.reference_type, CASE WHEN j2.reference_type = 'SALE_RECEIPT' THEN 'ATX' ELSE j2.reference_id END, l.total)
          FROM public.gl_journals j2 CROSS JOIN LATERAL (SELECT SUM(debit)::numeric(12,2) total FROM public.gl_lines WHERE journal_id = j2.id) l
         WHERE j2.tenant_id = t), '-');
  fp := fp || ' exc:' || COALESCE((SELECT string_agg(format('%s %s %s %s', op, ref_id, kind, code), ';' ORDER BY ref_id)
          FROM public.till_bill_exceptions WHERE tenant_id = t), '-');
  fp := fp || ' moves:' || (SELECT count(*)::text FROM public.movement_log WHERE tenant_id = t);
  fp := replace(fp, tag, '<tag>');

  RAISE EXCEPTION 'ALL OK (rolled back) applied=% fingerprint md5=% :: %', applied, md5(fp), fp;
END
$t$;
