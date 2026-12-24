-- ==============================================================
-- A returned line gives back its own GST rate, never more than the bill (20270253)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'), so
-- nothing persists. Builds throwaway shops with fresh ids. Run on DEV with the
-- migration in front of it in the SAME file (one transaction), before it is
-- applied:  cat 20270253_*.sql this.sql > /tmp/x.sql ; supabase db query --linked -f /tmp/x.sql
-- Without the migration it fails at "1".

CREATE OR REPLACE FUNCTION pg_temp.eq(p_label text, p_got numeric, p_want numeric) RETURNS void LANGUAGE plpgsql AS
$$ BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want; END IF; END $$;
CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS
$$ BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: got [%] want [%]', p_label, p_got, p_want; END IF; END $$;
-- [[product no, qty, rate, gst], ...] -> p_items
CREATE OR REPLACE FUNCTION pg_temp.its(p jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_agg(jsonb_build_object('id', current_setting('rr.k') || 'P' || (l->>0), 'name', 'rr item ' || (l->>0),
    'quantity', (l->>1)::numeric, 'rate', (l->>2)::numeric, 'taxRate', (l->>3)::numeric, 'cess', 0) ORDER BY o)
  FROM jsonb_array_elements(p) WITH ORDINALITY e(l, o) $$;
CREATE OR REPLACE FUNCTION pg_temp.sell(p_id text, p_lines jsonb, p_total numeric, p_disc numeric DEFAULT 0, p_mark boolean DEFAULT true) RETURNS void
LANGUAGE plpgsql AS $$ BEGIN
  PERFORM public.process_sale(p_id => current_setting('rr.k') || p_id, p_shop_id => NULL, p_items => pg_temp.its(p_lines),
    p_total_amount => p_total, p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => '2026-12-01',
    p_user_id => current_setting('rr.u')::uuid, p_tenant_id => current_setting('rr.t')::uuid,
    p_paid_amount => p_total, p_discount => p_disc, p_gst_after_discount => p_mark);
END $$;
-- 'refund / gst taken back / cash paid', or the HINT of a refusal
CREATE OR REPLACE FUNCTION pg_temp.ret(p_id text, p_sale text, p_lines jsonb, p_client_total numeric DEFAULT 0) RETURNS text
LANGUAGE plpgsql AS $$ DECLARE k text := current_setting('rr.k'); t uuid := current_setting('rr.t')::uuid; h text; m text; BEGIN
  PERFORM public.process_sales_return(p_id => k || p_id, p_tenant_id => t, p_sale_id => k || p_sale, p_invoice_id => NULL,
    p_client_id => NULL, p_client_name => NULL, p_items => pg_temp.its(p_lines), p_total_amount => p_client_total,
    p_reason => 'rr', p_date => DATE '2026-12-05');
  RETURN (SELECT format('%s/%s/%s', r.total_amount,
            public.sales_return_gst_amount(r.id, t, current_setting('rr.m'), r.total_amount),
            (SELECT f.amount FROM public.client_refunds f WHERE f.id = 'RFD-' || r.id)) FROM public.sales_returns r WHERE r.id = k || p_id);
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS h = PG_EXCEPTION_HINT, m = MESSAGE_TEXT;
  RETURN COALESCE(NULLIF(h, ''), m);
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t uuid; u uuid; m text; ok text := '';
BEGIN
  FOREACH m IN ARRAY ARRAY['EXCLUSIVE', 'INCLUSIVE', 'NONE'] LOOP
    t := gen_random_uuid(); u := gen_random_uuid();
    PERFORM set_config('rr.k', 'RR' || tag || left(m, 1) || '-', true), set_config('rr.t', t::text, true),
            set_config('rr.u', u::text, true), set_config('rr.m', m, true),
            set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true),
            set_config('request.jwt.claim.sub', u::text, true);
    INSERT INTO public.tenants (id, name, slug) VALUES (t, 'Return rate test ' || tag || m, 'rr-' || tag || lower(m));
    INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'rr owner', t, ARRAY['OWNER']);
    INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default)
    VALUES (current_setting('rr.k') || 'CASH', t, 'Cash', 'CASH', 0, true);
    INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (gen_random_uuid(), t, 'Main', 'WAREHOUSE');
    UPDATE public.business_profile SET tax_mode = m WHERE tenant_id = t;
    IF NOT FOUND THEN INSERT INTO public.business_profile (id, tenant_id, tax_mode) VALUES (current_setting('rr.k') || 'BP', t, m); END IF;
    INSERT INTO public.products (id, tenant_id, name, "sellingPrice", "costPrice", stock)
    SELECT current_setting('rr.k') || 'P' || n, t, 'rr item ' || n, 10, 0, 0 FROM generate_series(1, 3) n;

    IF m = 'EXCLUSIVE' THEN
      -- 1. one product at two rates, all back, either order of the lines
      PERFORM pg_temp.sell('S1', '[[1,1,100,5],[1,1,100,18]]', 223);
      PERFORM pg_temp.eqt('1', pg_temp.ret('R1', 'S1', '[[1,1,100,5],[1,1,100,18]]'), '223.00/23.00/223.00');
      PERFORM pg_temp.sell('S2', '[[1,1,100,18],[1,1,100,5]]', 223);
      PERFORM pg_temp.eqt('2', pg_temp.ret('R2', 'S2', '[[1,1,100,18],[1,1,100,5]]'), '223.00/23.00/223.00');
      -- 3. only the 18% line, then the other one
      PERFORM pg_temp.sell('S3', '[[1,1,100,5],[1,1,100,18]]', 223);
      PERFORM pg_temp.eqt('3a', pg_temp.ret('R3a', 'S3', '[[1,1,100,18]]'), '118.00/18.00/118.00');
      PERFORM pg_temp.eqt('3b', pg_temp.ret('R3b', 'S3', '[[1,1,100,5]]'), '105.00/5.00/105.00');
      -- 4. a client that names no rate, or the same rate twice: the units left decide
      PERFORM pg_temp.sell('S4', '[[1,1,100,5],[1,1,100,18]]', 223);
      PERFORM pg_temp.eqt('4a', pg_temp.ret('R4a', 'S4', '[[1,1,100,0]]'), '105.00/5.00/105.00');
      PERFORM pg_temp.eqt('4b', pg_temp.ret('R4b', 'S4', '[[1,1,100,5]]'), '118.00/18.00/118.00');
      PERFORM pg_temp.sell('S5', '[[1,1,100,5],[1,1,100,18]]', 223);
      PERFORM pg_temp.eqt('5', pg_temp.ret('R5', 'S5', '[[1,1,100,18],[1,1,100,18]]'), '223.00/23.00/223.00');
      -- 6. with a bill discount: 200 - 20, GST 5% on 90 and 18% on 90
      PERFORM pg_temp.sell('S6', '[[1,1,100,5],[1,1,100,18]]', 200.70, 20);
      PERFORM pg_temp.eqt('6', pg_temp.ret('R6', 'S6', '[[1,1,100,5],[1,1,100,18]]'), '200.70/20.70/200.70');
      -- 7. one rate: as before (2 of 4 back, discount 40 on 400)
      PERFORM pg_temp.sell('S7', '[[1,4,100,18],[2,1,50,5]]', 477.30, 0);
      PERFORM pg_temp.eqt('7', pg_temp.ret('R7', 'S7', '[[1,2,100,18]]'), '236.00/36.00/236.00');
      -- 8. one return line covering units of two rates: the old terms (5% on both),
      --    and with the 18% line first that is more than the bill: refused, nothing written
      PERFORM pg_temp.sell('S8', '[[1,1,100,5],[1,1,100,18]]', 223);
      PERFORM pg_temp.eqt('8a', pg_temp.ret('R8', 'S8', '[[1,2,100,5]]'), '210.00/10.00/210.00');
      PERFORM pg_temp.sell('S9', '[[1,1,100,18],[1,1,100,5]]', 223);
      PERFORM pg_temp.eqt('9', pg_temp.ret('R9', 'S9', '[[1,2,100,18]]'), 'REFUND_ABOVE_BILL');
      PERFORM pg_temp.eq('9 nothing written', (SELECT count(*) FROM public.sales_returns WHERE id = current_setting('rr.k') || 'R9')
        + (SELECT count(*) FROM public.sales_return_items WHERE return_id = current_setting('rr.k') || 'R9')
        + (SELECT count(*) FROM public.client_refunds WHERE id = 'RFD-' || current_setting('rr.k') || 'R9'), 0);
      -- 10. rounding: the bill says 5.38, the lines 5.39: the refund is the bill
      PERFORM pg_temp.sell('S10', '[[1,0.125,41,5]]', 5.38);
      PERFORM pg_temp.eqt('10', pg_temp.ret('R10', 'S10', '[[1,0.125,41,5]]'), '5.38/0.26/5.38');
      -- 11. a wrong price from the client, over two returns: the second is refused
      PERFORM pg_temp.sell('S11', '[[1,2,100,18]]', 236);
      PERFORM pg_temp.eqt('11a', pg_temp.ret('R11a', 'S11', '[[1,1,100,18]]'), '118.00/18.00/118.00');
      PERFORM pg_temp.eqt('11b', pg_temp.ret('R11b', 'S11', '[[1,1,150,18]]'), 'REFUND_ABOVE_BILL');
      -- 12. an undone return gives its room back
      PERFORM public.delete_client_refund(p_tenant_id => t, p_refund_id => 'RFD-' || current_setting('rr.k') || 'R11a');
      PERFORM public.reverse_sales_return(current_setting('rr.k') || 'R11a', t);
      PERFORM pg_temp.eqt('12', pg_temp.ret('R12', 'S11', '[[1,2,100,18]]'), '236.00/36.00/236.00');
      -- 13. an unmarked bill keeps the client's figure, up to the bill
      PERFORM pg_temp.sell('S13', '[[1,1,100,18]]', 118, 0, false);
      PERFORM pg_temp.eqt('13', split_part(pg_temp.ret('R13', 'S13', '[[1,1,100,18]]', 100), '/', 1), '100.00');
      ok := ok || 'EXCLUSIVE 1-13; ';
    ELSIF m = 'INCLUSIVE' THEN
      -- the refund was right; the GST taken back is now the bill's too
      PERFORM pg_temp.sell('S1', '[[1,1,100,5],[1,1,100,18]]', 200);
      PERFORM pg_temp.eqt('i1', pg_temp.ret('R1', 'S1', '[[1,1,100,5],[1,1,100,18]]'), '200.00/20.02/200.00');
      PERFORM pg_temp.eq('i1 same as the bill', public.sale_gst_amount(current_setting('rr.k') || 'S1', m, 200), 20.02);
      ok := ok || 'INCLUSIVE; ';
    ELSE
      -- no GST, not marked, discount 10 on 100: was 100 back on 90 paid
      PERFORM pg_temp.sell('S1', '[[1,1,100,0]]', 90, 10, false);
      PERFORM pg_temp.eqt('n1', pg_temp.ret('R1', 'S1', '[[1,1,100,0]]', 100), '90.00/0.00/90.00');
      ok := ok || 'NONE; ';
    END IF;
  END LOOP;

  -- not callable by a signed-in user
  PERFORM pg_temp.eqt('grants', (has_function_privilege('authenticated', 'public.sales_return_line_terms(text,uuid,text,jsonb)', 'EXECUTE')
    OR has_function_privilege('anon', 'public.sales_return_refund_capped(text,uuid,text,numeric)', 'EXECUTE'))::text, 'false');
  RAISE EXCEPTION 'ALL OK (rolled back): %grants', ok;
END
$t$;
