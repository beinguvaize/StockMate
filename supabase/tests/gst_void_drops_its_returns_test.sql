-- ==============================================================
-- GST returns: a voided bill takes its sales returns with it (20270256)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back. Throwaway shop,
-- GST on top, 18%. Before 20270256 it fails at b1 (3.1 shows -500 / -90).
--   a  a live bill of 1,000 + 180, half returned: 3.1 = 500 + 90; GSTR-1 bills
--      1,000 with returns 500 + 90 apart
--   b  the bill voided: 3.1 = 0 + 0, no return counted; GSTR-1 bills 0, returns 0
--   c  un-voided: as a
--   d  a return with no bill behind it still counts, before and after a void
--   e  another live bill with a return is not touched by the void
--   f  one gst_outward_rows; still closed to signed-in callers
CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want;
  END IF;
END $$;

-- 3.1(a) taxable + tax, returns counted | GSTR-1 bills taxable, returns taxable + tax
CREATE OR REPLACE FUNCTION pg_temp.gst(t uuid) RETURNS text LANGUAGE plpgsql AS $$
DECLARE a jsonb := public.get_gstr3b_outward(t, '2026-11-01', '2026-11-30');
        g jsonb := public.get_gstr1_outward(t, '2026-11-01', '2026-11-30');
BEGIN
  RETURN format('%s + %s (%s) | %s, %s + %s',
    (a #>> '{section3_1,a,taxable}')::numeric(12,2),
    ((a #>> '{section3_1,a,igst}')::numeric + (a #>> '{section3_1,a,cgst}')::numeric + (a #>> '{section3_1,a,sgst}')::numeric)::numeric(12,2),
    a #>> '{counts,returns}',
    (g #>> '{totals,taxable}')::numeric(12,2), (g #>> '{returns,taxable}')::numeric(12,2), (g #>> '{returns,tax}')::numeric(12,2));
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); k text; v_live text; ok text[] := '{}';
BEGIN
  k := 'GV' || tag || '-';
  IF to_regclass('public.tenants') IS NOT NULL THEN
    EXECUTE 'INSERT INTO public.tenants (id, name, slug) VALUES ($1, $2, $3)' USING t, 'gst void test ' || tag, 'gv-test-' || tag;
  END IF;
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'test owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  -- The rows as saved, no posting triggers: only the GST readers are tested.
  PERFORM set_config('app.restoring', 'on', true);
  DELETE FROM public.business_profile WHERE tenant_id = t;
  INSERT INTO public.business_profile (id, tenant_id, name, state, tax_mode) VALUES (k || 'BP', t, 'Shop', 'Kerala', 'EXCLUSIVE');
  INSERT INTO public.sales (id, tenant_id, items, "totalAmount", "paidAmount", "paymentMethod", "paymentStatus", date) VALUES
    (k || 'S1', t, '[]', 1180, 1180, 'CASH', 'PAID', '2026-11-05'),
    (k || 'S2', t, '[]', 236, 236, 'CASH', 'PAID', '2026-11-06');
  INSERT INTO public.sale_items (tenant_id, sale_id, line_no, product_name, quantity, rate, tax_rate) VALUES
    (t, k || 'S1', 1, 'Rice', 10, 100, 18), (t, k || 'S2', 1, 'Rice', 2, 100, 18);
  INSERT INTO public.sales_returns (id, tenant_id, sale_id, items, total_amount, date) VALUES
    (k || 'R1', t, k || 'S1', '[]', 590, '2026-11-07');
  INSERT INTO public.sales_return_items (tenant_id, return_id, line_no, product_name, quantity, rate, tax_rate) VALUES
    (t, k || 'R1', 1, 'Rice', 5, 100, 18);

  -- a (S2 stands beside it: 200 + 36)
  v_live := pg_temp.gst(t);
  PERFORM pg_temp.eqt('a1 live', v_live, '700.00 + 126.00 (1) | 1200.00, 500.00 + 90.00');
  ok := ok || 'a: a live bill nets its return'::text;

  -- b
  UPDATE public.sales SET voided_at = now(), status = 'VOIDED', "paymentStatus" = 'VOIDED' WHERE id = k || 'S1';
  PERFORM pg_temp.eqt('b1 voided', pg_temp.gst(t), '200.00 + 36.00 (0) | 200.00, 0.00 + 0.00');
  ok := ok || 'b: a voided bill takes its return out of 3.1 and GSTR-1'::text;

  -- c
  UPDATE public.sales SET voided_at = NULL, status = NULL, "paymentStatus" = 'PAID' WHERE id = k || 'S1';
  PERFORM pg_temp.eqt('c1 un-voided', pg_temp.gst(t), v_live);
  ok := ok || 'c: an un-void brings both back'::text;

  -- d, e
  INSERT INTO public.sales_returns (id, tenant_id, sale_id, items, total_amount, date) VALUES
    (k || 'R0', t, NULL, '[]', 118, '2026-11-08'), (k || 'R2', t, k || 'S2', '[]', 118, '2026-11-08');
  INSERT INTO public.sales_return_items (tenant_id, return_id, line_no, product_name, quantity, rate, tax_rate) VALUES
    (t, k || 'R0', 1, 'Rice', 1, 100, 18), (t, k || 'R2', 1, 'Rice', 1, 100, 18);
  PERFORM pg_temp.eqt('d1 live', pg_temp.gst(t), '500.00 + 90.00 (3) | 1200.00, 700.00 + 126.00');
  UPDATE public.sales SET voided_at = now(), status = 'VOIDED', "paymentStatus" = 'VOIDED' WHERE id = k || 'S1';
  PERFORM pg_temp.eqt('d2 voided', pg_temp.gst(t), '0.00 + 0.00 (2) | 200.00, 200.00 + 36.00');
  ok := ok || 'd, e: a return with no bill, and another bill''s return, still count'::text;

  -- f
  PERFORM pg_temp.eqt('f1 one function', (SELECT count(*)::text FROM pg_proc
    WHERE pronamespace = 'public'::regnamespace AND proname = 'gst_outward_rows'), '1');
  PERFORM pg_temp.eqt('f2 closed', has_function_privilege('authenticated', 'public.gst_outward_rows(uuid,date,date)', 'EXECUTE')::text, 'false');
  ok := ok || 'f: no overload, still closed'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END
$t$;
