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
CREATE OR REPLACE FUNCTION pg_temp.ret(p_id text, p_sale text, p_lines jsonb, p_client_total numeric DEFAULT 0, p_client text DEFAULT NULL, p_pay numeric DEFAULT NULL) RETURNS text
LANGUAGE plpgsql AS $$ DECLARE k text := current_setting('rr.k'); t uuid := current_setting('rr.t')::uuid; h text; m text; BEGIN
  PERFORM public.process_sales_return(p_id => k || p_id, p_tenant_id => t, p_sale_id => k || p_sale, p_invoice_id => NULL,
    p_client_id => k || p_client, p_client_name => NULL, p_items => pg_temp.its(p_lines), p_total_amount => p_client_total,
    p_reason => 'rr', p_date => DATE '2026-12-05', p_refund_amount => p_pay, p_refund_method => CASE WHEN p_pay > 0 THEN 'CASH' END);
  RETURN (SELECT format('%s/%s/%s', r.total_amount,
            public.sales_return_gst_amount(r.id, t, current_setting('rr.m'), r.total_amount),
            (SELECT f.amount FROM public.client_refunds f WHERE f.id = 'RFD-' || r.id)) FROM public.sales_returns r WHERE r.id = k || p_id);
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS h = PG_EXCEPTION_HINT, m = MESSAGE_TEXT;
  RETURN COALESCE(NULLIF(h, ''), m);
END $$;
-- item 1 of p_sale back on the web under exactly this return id: 'booked', or the HINT of the refusal
CREATE OR REPLACE FUNCTION pg_temp.bare(p_id text, p_sale text) RETURNS text LANGUAGE plpgsql AS $$ DECLARE h text; m text; BEGIN
  PERFORM public.process_sales_return(p_id => p_id, p_tenant_id => current_setting('rr.t')::uuid, p_sale_id => current_setting('rr.k') || p_sale, p_invoice_id => NULL,
    p_client_id => NULL, p_client_name => NULL, p_items => pg_temp.its('[[1,1,17.51,0]]'), p_total_amount => 11.73, p_reason => 'rr', p_date => DATE '2026-12-05');
  RETURN 'booked';
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS h = PG_EXCEPTION_HINT, m = MESSAGE_TEXT;
  RETURN COALESCE(NULLIF(h, ''), m);
END $$;
-- the Rust till's call: [[product no, qty, line_no if it names one], ...] -> '<refund> ok' (or 'differs'), or 'refused <code>'
CREATE OR REPLACE FUNCTION pg_temp.till(p_id text, p_sale text, p_lines jsonb, p_client_total numeric) RETURNS text
LANGUAGE plpgsql AS $$ DECLARE k text := current_setting('rr.k'); o jsonb; BEGIN
  o := public.till_process_return(jsonb_build_object('return_id', k || p_id, 'sale_id', k || p_sale, 'returned_at', '2026-12-05T10:00:00+05:30',
    'client_total', p_client_total::text, 'lines', (SELECT jsonb_agg(jsonb_build_object('product_id', k || 'P' || (l->>0), 'qty', l->>1)
                                                                 || CASE WHEN l->2 IS NULL THEN '{}' ELSE jsonb_build_object('line_no', l->2) END ORDER BY n)
                                                      FROM jsonb_array_elements(p_lines) WITH ORDINALITY e(l, n))));
  IF NOT (o->>'ok')::boolean THEN RETURN 'refused ' || (o->>'code'); END IF;
  RETURN (o->>'total_amount') || CASE WHEN EXISTS (SELECT 1 FROM public.till_bill_exceptions x WHERE x.ref_id = k || p_id AND x.code = 'TOTAL_DIFFERS')
                                     THEN ' differs' ELSE ' ok' END;
END $$;
-- what the owner's list says of a till's return: 'code: message {figures}', or 'not on the list'
CREATE OR REPLACE FUNCTION pg_temp.listed(p_id text) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE((SELECT string_agg(x.code || ': ' || x.message || ' ' || COALESCE(x.detail->>'client_total', '-') || '/' || (x.detail->>'server_total') || '/' || COALESCE(x.detail->>'goods_value', '-') || COALESCE(' ' || (x.detail->>'limited_by'), ''), ' + ')
                     FROM public.till_bill_exceptions x WHERE x.ref_id = current_setting('rr.k') || p_id), 'not on the list') $$;
-- a walk-in bill of two of item 1 at 50, p_paid of its 100 paid
CREATE OR REPLACE FUNCTION pg_temp.owes(p_id text, p_paid numeric) RETURNS void LANGUAGE sql AS $$
  SELECT public.process_sale(p_id => current_setting('rr.k') || p_id, p_shop_id => NULL, p_items => pg_temp.its('[[1,2,50,0]]'),
    p_total_amount => 100, p_payment_method => 'CASH', p_payment_status => CASE WHEN p_paid = 0 THEN 'UNPAID' ELSE 'PARTIAL' END, p_date => '2026-12-01',
    p_user_id => current_setting('rr.u')::uuid, p_tenant_id => current_setting('rr.t')::uuid, p_paid_amount => p_paid, p_discount => 0, p_gst_after_discount => true) $$;
-- goods booked back by a return: rows of its own and units
CREATE OR REPLACE FUNCTION pg_temp.goods(p_id text) RETURNS text LANGUAGE sql AS $$
  SELECT count(*) || ' of ' || COALESCE(trim_scale(sum(ri.quantity))::text, '0') FROM public.sales_return_items ri WHERE ri.return_id = current_setting('rr.k') || p_id $$;
-- item 2 (one at 50) comes back on the web, and its return stands at p_total: what an older return may have given back
CREATE OR REPLACE FUNCTION pg_temp.stands(p_id text, p_sale text, p_total numeric, p_client text DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM pg_temp.eqt(p_id || ' web', split_part(pg_temp.ret(p_id, p_sale, '[[2,1,50,0]]', 50, p_client), '/', 1)::numeric(9,2)::text, '50.00');
  PERFORM set_config('app.restoring', 'on', true);  -- as it would come back from a backup
  UPDATE public.sales_returns SET total_amount = p_total WHERE id = current_setting('rr.k') || p_id;
  PERFORM set_config('app.restoring', '', true);
END $$;
-- a bill of item 1 (one of it at p_one) and item 2 (one at 50), with p_total of it given back for item 2
CREATE OR REPLACE FUNCTION pg_temp.over(p_sale text, p_one numeric, p_total numeric, p_mark boolean) RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM pg_temp.sell(p_sale, jsonb_build_array(jsonb_build_array(1, 1, p_one, 0), jsonb_build_array(2, 1, 50, 0)), p_one + 50, 0, p_mark);
  PERFORM pg_temp.stands('W' || p_sale, p_sale, p_total);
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

    INSERT INTO public.clients (id, tenant_id, name) VALUES (current_setting('rr.k') || 'C1', t, 'rr customer');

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
      --    and with the 18% line first that is more than the bill: cut, not refused
      PERFORM pg_temp.sell('S8', '[[1,1,100,5],[1,1,100,18]]', 223);
      PERFORM pg_temp.eqt('8a', pg_temp.ret('R8', 'S8', '[[1,2,100,5]]'), '210.00/10.00/210.00');
      PERFORM pg_temp.sell('S9', '[[1,1,100,18],[1,1,100,5]]', 223);
      PERFORM pg_temp.eqt('9', split_part(pg_temp.ret('R9', 'S9', '[[1,2,100,18]]'), '/', 1), '223.00');
      -- 9b. one product at two prices, 1,000 and 10, discount 500: each line has its own
      --     part of it by value (495.05 and 4.95), so the parts come to the bill in either
      --     order. Shared per unit the 10 gave back 0.00 and the 1,000 more than its due.
      PERFORM pg_temp.sell('S9b', '[[1,1,1000,0],[1,1,10,0]]', 510, 500);
      PERFORM pg_temp.eqt('9b1', pg_temp.ret('R9b1', 'S9b', '[[1,1,10,0]]'), '5.05/0.00/5.05');
      PERFORM pg_temp.eqt('9b2', pg_temp.ret('R9b2', 'S9b', '[[1,1,1000,0]]'), '504.95/0.00/504.95');
      -- 9c. five at 100, five free, another item at 1,000, less 300: the priced five give back
      --     500 less their 100, plus GST; then the other item goes back in full, not refused
      PERFORM pg_temp.sell('S9c', '[[1,5,100,5],[1,5,0,5],[2,1,1000,5]]', 1260, 300);
      PERFORM pg_temp.eqt('9c1 priced', pg_temp.ret('R9c1', 'S9c', '[[1,5,100,5]]'), '420.00/20.00/420.00');
      PERFORM pg_temp.eqt('9c2 free', pg_temp.ret('R9c2', 'S9c', '[[1,5,0,5]]'), '0.00/0.00/');
      PERFORM pg_temp.eqt('9c3 other', pg_temp.ret('R9c3', 'S9c', '[[2,1,1000,5]]'), '840.00/40.00/840.00');
      -- 9d. the same as 9c by the till, which names no price
      PERFORM pg_temp.sell('S9d', '[[1,5,100,5],[1,5,0,5],[2,1,1000,5]]', 1260, 300);
      PERFORM pg_temp.eqt('9d1', pg_temp.till('Q9d1', 'S9d', '[[1,5]]', 420), '420.00 ok');
      PERFORM pg_temp.eqt('9d2', pg_temp.till('Q9d2', 'S9d', '[[1,5],[2,1]]', 840), '840.00 ok');
      -- 9e. a price of three places, rounded to the paisa by a form
      PERFORM pg_temp.sell('S9e', '[[1,1,10.005,5],[1,1,0,5],[2,1,1000,5]]', 1060.51);
      PERFORM pg_temp.eqt('9e', pg_temp.ret('R9e', 'S9e', '[[1,1,10.01,5]]'), '10.51/0.50/10.51');
      -- 9f. the same price by the web (10.01) and then the till (10.005): the web's three count
      PERFORM pg_temp.sell('S9f', '[[1,5,20,0],[1,5,10.005,0]]', 150.03);
      PERFORM pg_temp.eqt('9f web', pg_temp.ret('R9f1', 'S9f', '[[1,3,10.01,0]]'), '30.03/0.00/30.03');
      PERFORM pg_temp.eqt('9f till', pg_temp.till('Q9f2', 'S9f', '[[1,7]]', 120), '120.00 ok');
      -- 9g. three back at 10.01 and one at 10.005 are four of the four at 10.005: none is left of them
      PERFORM pg_temp.sell('S9g', '[[1,4,10.005,0],[1,4,20,0]]', 108.02, 12);
      PERFORM pg_temp.ret('R9g1', 'S9g', '[[1,3,10.01,0]]'), pg_temp.till('Q9g2', 'S9g', '[[1,1]]', 9);
      PERFORM pg_temp.eqt('9g', (SELECT trim_scale(x.qty) || ' ' || trim_scale(x.share) FROM public.sales_return_line_terms('zz', t, current_setting('rr.k') || 'S9g', pg_temp.its('[[1,1,10.005,0]]')) x), '4 8');
      -- 9h. two prices half a paisa apart. The web gives back the four at 10.01, then one at 10.005 which it
      --     writes as 10.01: it is the 10.005 line's, not the first line's, so the till's last six are 2 at 40 and 4 at 10.005
      PERFORM pg_temp.sell('S9h', '[[1,3,40,0],[1,5,10.005,0],[1,4,10.01,0]]', 210.07);
      PERFORM pg_temp.eqt('9h web 1', pg_temp.ret('R9h1', 'S9h', '[[1,4,10.01,0]]'), '40.04/0.00/40.04');
      PERFORM pg_temp.eqt('9h web 2', pg_temp.ret('R9h2', 'S9h', '[[1,1,10.01,0]]'), '10.01/0.00/10.01');
      PERFORM pg_temp.eqt('9h units back', (SELECT string_agg(trim_scale(x.price) || ':' || trim_scale(x.units), ' ' ORDER BY x.price) FROM public.sale_units_back(t, current_setting('rr.k') || 'S9h', current_setting('rr.k') || 'P1', NULL, '[]') x), '10.005:1 10.01:4');
      PERFORM pg_temp.eqt('9h one at 40', pg_temp.till('Q9h3', 'S9h', '[[1,1,1]]', 40), '40.00 ok');
      PERFORM pg_temp.eqt('9h the last six', pg_temp.till('Q9h4', 'S9h', '[[1,6]]', 120.02), '120.02 ok');
      PERFORM pg_temp.eqt('9h which lines', (SELECT string_agg(trim_scale(ri.quantity) || 'x' || trim_scale(ri.rate), ' ' ORDER BY ri.rate DESC) FROM public.sales_return_items ri WHERE ri.return_id = current_setting('rr.k') || 'Q9h4'), '2x40 4x10.005');
      PERFORM pg_temp.eqt('9h nothing left', pg_temp.till('Q9h5', 'S9h', '[[1,1]]', 10), 'refused TILL_RETURN_TOO_MANY');
      -- 10. rounding: the bill says 5.38, the lines 5.39: the refund is the bill
      PERFORM pg_temp.sell('S10', '[[1,0.125,41,5]]', 5.38);
      PERFORM pg_temp.eqt('10', pg_temp.ret('R10', 'S10', '[[1,0.125,41,5]]'), '5.38/0.26/5.38');
      -- 11. a wrong price from the client, over two returns: the second is refused
      PERFORM pg_temp.sell('S11', '[[1,2,100,18]]', 236);
      PERFORM pg_temp.eqt('11a', pg_temp.ret('R11a', 'S11', '[[1,1,100,18]]'), '118.00/18.00/118.00');
      PERFORM pg_temp.eqt('11b', pg_temp.ret('R11b', 'S11', '[[1,1,150,18]]'), 'REFUND_ABOVE_BILL');
      PERFORM pg_temp.eq('11 nothing written', (SELECT count(*) FROM public.sales_returns WHERE id = current_setting('rr.k') || 'R11b')
        + (SELECT count(*) FROM public.sales_return_items WHERE return_id = current_setting('rr.k') || 'R11b')
        + (SELECT count(*) FROM public.client_refunds WHERE id = 'RFD-' || current_setting('rr.k') || 'R11b'), 0);
      -- 12. an undone return gives its room back
      PERFORM public.delete_client_refund(p_tenant_id => t, p_refund_id => 'RFD-' || current_setting('rr.k') || 'R11a');
      PERFORM public.reverse_sales_return(current_setting('rr.k') || 'R11a', t);
      PERFORM pg_temp.eqt('12', pg_temp.ret('R12', 'S11', '[[1,2,100,18]]'), '236.00/36.00/236.00');
      -- 13. an unmarked bill keeps the client's figure, up to the bill
      PERFORM pg_temp.sell('S13', '[[1,1,100,18]]', 118, 0, false);
      PERFORM pg_temp.eq('13', split_part(pg_temp.ret('R13', 'S13', '[[1,1,100,18]]', 100), '/', 1)::numeric, 100);
      -- 14. the till: product and quantity only
      PERFORM pg_temp.sell('T1', '[[1,1,200,18],[1,1,100,5]]', 341);
      PERFORM pg_temp.eqt('14 both lines', pg_temp.till('Q1', 'T1', '[[1,1],[1,1]]', 341), '341.00 ok');
      PERFORM pg_temp.sell('T2', '[[1,1,200,18],[1,1,100,5]]', 341);
      PERFORM pg_temp.eqt('14 one line of 2', pg_temp.till('Q2', 'T2', '[[1,2]]', 341), '341.00 ok');
      PERFORM pg_temp.sell('T3', '[[1,1,200,18],[1,1,100,5]]', 341);
      PERFORM pg_temp.eqt('14 first', pg_temp.till('Q3a', 'T3', '[[1,1]]', 236), '236.00 ok');
      PERFORM pg_temp.eqt('14 then the other', pg_temp.till('Q3b', 'T3', '[[1,1]]', 105), '105.00 ok');
      PERFORM pg_temp.eqt('14 nothing left', pg_temp.till('Q3c', 'T3', '[[1,1]]', 105), 'refused TILL_RETURN_TOO_MANY');
      -- the web took the 5% line back first: the till gets the 18% one
      PERFORM pg_temp.sell('T4', '[[1,1,100,5],[1,1,200,18]]', 341);
      PERFORM pg_temp.eqt('14 web', pg_temp.ret('Q4a', 'T4', '[[1,1,100,5]]'), '105.00/5.00/105.00');
      PERFORM pg_temp.eqt('14 web then till', pg_temp.till('Q4b', 'T4', '[[1,1]]', 236), '236.00 ok');
      -- 15. the till names the bill's line it paid for (line_no, from 1): free first, then paid, and turned round
      PERFORM pg_temp.sell('T6', '[[1,5,0,0],[1,5,100,0],[2,1,30,0]]', 530);
      PERFORM pg_temp.eqt('15 without it', pg_temp.till('Q6a', 'T6', '[[1,2]]', 0), '0.00 ok');
      PERFORM pg_temp.eqt('15 the paid line', pg_temp.till('Q6b', 'T6', '[[1,2,2]]', 200), '200.00 ok');
      PERFORM pg_temp.eqt('15 and the free one', pg_temp.till('Q6c', 'T6', '[[1,1,1]]', 0), '0.00 ok');
      PERFORM pg_temp.sell('T7', '[[1,5,100,0],[1,5,0,0],[2,1,30,0]]', 530);
      PERFORM pg_temp.eqt('15 turned round: free', pg_temp.till('Q7a', 'T7', '[[1,2,2]]', 0), '0.00 ok');
      PERFORM pg_temp.eqt('15 turned round: paid', pg_temp.till('Q7b', 'T7', '[[1,2,1]]', 200), '200.00 ok');
      -- a line that is not there, not of this product, or no number: as without it
      PERFORM pg_temp.eqt('15 no such line', pg_temp.till('Q7c', 'T7', '[[1,1,9]]', 100), '100.00 ok');
      PERFORM pg_temp.eqt('15 another product''s', pg_temp.till('Q7d', 'T7', '[[1,1,3]]', 100), '100.00 ok');
      PERFORM pg_temp.eqt('15 no number', pg_temp.till('Q7e', 'T7', '[[1,1,"x"],[2,1,"99999999999"]]', 130), '130.00 ok');
      -- naming the dear line again and again gives no more than its five: the rest is the free line's
      PERFORM pg_temp.eqt('15 the dear line is used up', pg_temp.till('Q7f', 'T7', '[[1,1,1],[1,2,1]]', 0), '0.00 ok');
      PERFORM pg_temp.eqt('15 nothing left', pg_temp.till('Q7g', 'T7', '[[1,1,1]]', 100), 'refused TILL_RETURN_TOO_MANY');
      PERFORM pg_temp.sell('T8', '[[1,5,0,0],[1,5,100,0]]', 500);
      PERFORM pg_temp.eqt('15 twice in one return', pg_temp.till('Q8', 'T8', '[[1,3,2],[1,3,2]]', 300), '300.00 ok');
      -- one line, part of it: as before
      PERFORM pg_temp.sell('T5', '[[1,4,100,18],[2,1,50,5]]', 524.50);
      PERFORM pg_temp.eqt('14 plain', pg_temp.till('Q5', 'T5', '[[1,1.5]]', 177), '177.00 ok');
      -- 16. more is back on the bill than is left for the till's return: cut and on the owner's list, never refused
      PERFORM pg_temp.over('O1', 17.51, 55.78, true), pg_temp.over('O2', 17.51, 55.78, true), pg_temp.over('O3', 17.51, 51.00, true), pg_temp.over('O4', 17.51, 51.01, true),
              pg_temp.over('O5', 17.51, 67.51, true), pg_temp.over('O6', 0.90, 50.90, true), pg_temp.over('O7', 17.51, 55.78, true), pg_temp.over('O8', 17.51, 50.50, true);
      PERFORM pg_temp.eqt('16 paid what is left', pg_temp.till('V1', 'O1', '[[1,1]]', 11.73) || ', ' || pg_temp.goods('V1') || ', ' || pg_temp.listed('V1'),
        '11.73 ok, 1 of 1, REFUND_CUT: Goods worth Rs 17.51 came back, but the bill had only Rs 11.73 left to give back. Rs 11.73 was booked. 11.73/11.73/17.51');
      PERFORM pg_temp.eqt('16 paid more', pg_temp.till('V2', 'O2', '[[1,1]]', 17.51) || ', ' || pg_temp.goods('V2') || ', ' || pg_temp.listed('V2'),
        '11.73 ok, 1 of 1, REFUND_CUT: Till paid Rs 5.78 more than the bill had left: enter it by hand. Rs 11.73 was booked. 17.51/11.73/17.51');
      PERFORM pg_temp.eqt('16 paid less', pg_temp.till('V7', 'O7', '[[1,1]]', 5) || ', ' || pg_temp.listed('V7'),
        '11.73 ok, REFUND_CUT: Goods worth Rs 17.51 came back, but the bill had only Rs 11.73 left to give back. Rs 11.73 was booked. The till paid Rs 5.00. 5/11.73/17.51');
      PERFORM pg_temp.eqt('16 a rupee over', pg_temp.till('V3', 'O3', '[[1,1]]', 16.51) || ', ' || pg_temp.listed('V3'), '16.51 ok, not on the list');
      PERFORM pg_temp.eqt('16 1.01 over', pg_temp.till('V4', 'O4', '[[1,1]]', 16.50) || ', ' || pg_temp.listed('V4'),
        '16.50 ok, REFUND_CUT: Goods worth Rs 17.51 came back, but the bill had only Rs 16.50 left to give back. Rs 16.50 was booked. 16.50/16.50/17.51');
      PERFORM pg_temp.eqt('16 under a rupee, paid more', pg_temp.till('V8', 'O8', '[[1,1]]', 17.51) || ', ' || regexp_replace(pg_temp.listed('V8'), '/[^/]*$', ''),
        '17.01 differs, TOTAL_DIFFERS: Till paid Rs 0.50 more than the bill had left: enter it by hand. Rs 17.01 was booked. 17.51/17.01');
      PERFORM pg_temp.eqt('16 nothing left', pg_temp.till('V5', 'O5', '[[1,1]]', 0) || ', ' || pg_temp.goods('V5') || ', ' || pg_temp.listed('V5'),
        '0.00 ok, 1 of 1, REFUND_CUT: Goods worth Rs 17.51 came back, but the bill had only Rs 0.00 left to give back. Rs 0.00 was booked. 0/0.00/17.51');
      PERFORM pg_temp.eqt('16 nothing left, goods of 0.90', pg_temp.till('V6', 'O6', '[[1,1]]', 0) || ', ' || pg_temp.goods('V6') || ', ' || pg_temp.listed('V6'), '0.00 ok, 1 of 1, not on the list');
      PERFORM pg_temp.eqt('16 sent again', pg_temp.till('V2', 'O2', '[[1,1]]', 17.51) || ', ' || pg_temp.goods('V2'), '11.73 ok, 1 of 1');
      PERFORM pg_temp.eqt('16 cash out is what is booked', (SELECT string_agg(f.amount::text, ' ' ORDER BY f.id) FROM public.client_refunds f WHERE f.id ~ ('^RFD-' || current_setting('rr.k') || 'V[1-8]$')), '11.73 11.73 16.51 16.50 11.73 17.01');
      -- one product on two lines at one price
      PERFORM pg_temp.sell('O9', '[[1,1,17.51,0],[1,1,17.51,0],[2,1,50,0]]', 85.02, 0, true);
      PERFORM pg_temp.stands('WO9', 'O9', 73.29);
      PERFORM pg_temp.eqt('16 two lines', pg_temp.till('V9', 'O9', '[[1,1]]', 11.73) || ', ' || pg_temp.listed('V9'),
        '11.73 ok, REFUND_CUT: Goods worth Rs 17.51 came back, but the bill had only Rs 11.73 left to give back. Rs 11.73 was booked. 11.73/11.73/17.51');
      -- a customer's bill: the till gave credit, not cash
      PERFORM public.process_sale(p_id => current_setting('rr.k') || 'O10', p_shop_id => current_setting('rr.k') || 'C1', p_items => pg_temp.its('[[1,1,17.51,0],[2,1,50,0]]'),
        p_total_amount => 67.51, p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => '2026-12-01', p_user_id => u, p_tenant_id => t, p_paid_amount => 67.51, p_discount => 0, p_gst_after_discount => true);
      PERFORM pg_temp.stands('WO10', 'O10', 55.78, 'C1');
      PERFORM pg_temp.eqt('16 a customer', pg_temp.till('V10', 'O10', '[[1,1]]', 17.51) || ', ' || pg_temp.listed('V10'),
        '11.73 ok, REFUND_CUT: Till gave the customer Rs 5.78 more credit than the bill had left. Rs 11.73 was booked on the account; tell the customer. 17.51/11.73/17.51');
      PERFORM pg_temp.eqt('16 how the till gave it', (SELECT string_agg(x.detail->>'refund_method', ' ' ORDER BY x.ref_id) FROM public.till_bill_exceptions x WHERE x.code = 'REFUND_CUT' AND x.ref_id ~ ('^' || current_setting('rr.k') || 'V(1|10)$')), 'CASH CREDIT');
      -- a walk-in bill of 100 not paid in full: the money paid is the limit, and the list says so
      PERFORM pg_temp.owes('U1', 0), pg_temp.owes('U2', 60), pg_temp.owes('U3', 60), pg_temp.owes('U4', 60), pg_temp.owes('U5', 60);
      PERFORM pg_temp.eqt('16 unpaid', pg_temp.till('Y1', 'U1', '[[1,1]]', 50) || ', ' || pg_temp.goods('Y1') || ', ' || pg_temp.listed('Y1'),
        '0.00 ok, 1 of 1, REFUND_CUT: Till paid Rs 50.00 more than was left of the money paid on this bill: enter it by hand. Rs 0.00 was booked. 50/0.00/50.00 PAID');
      PERFORM pg_temp.eqt('16 part paid', pg_temp.till('Y2', 'U2', '[[1,2]]', 100) || ', ' || pg_temp.listed('Y2'),
        '60.00 ok, REFUND_CUT: Till paid Rs 40.00 more than was left of the money paid on this bill: enter it by hand. Rs 60.00 was booked. 100/60.00/100.00 PAID');
      PERFORM pg_temp.eqt('16 part paid, within it', pg_temp.till('Y3a', 'U3', '[[1,1]]', 50) || ', ' || pg_temp.listed('Y3a'), '50.00 ok, not on the list');
      PERFORM pg_temp.eqt('16 part paid, the rest', pg_temp.till('Y3b', 'U3', '[[1,1]]', 10) || ', ' || pg_temp.listed('Y3b'),
        '10.00 ok, REFUND_CUT: Goods worth Rs 50.00 came back, but only Rs 10.00 was left of the money paid on this bill. Rs 10.00 was booked. 10/10.00/50.00 PAID');
      PERFORM pg_temp.eqt('16 part paid, paid less', pg_temp.till('Y4', 'U4', '[[1,2]]', 20) || ', ' || pg_temp.listed('Y4'),
        '60.00 ok, REFUND_CUT: Goods worth Rs 100.00 came back, but only Rs 60.00 was left of the money paid on this bill. Rs 60.00 was booked. The till paid Rs 20.00. 20/60.00/100.00 PAID');
      -- not fully paid, but what the bill has left is the smaller: the bill is the limit
      PERFORM pg_temp.eqt('16 part paid web', split_part(pg_temp.ret('WU5', 'U5', '[[1,1,50,0]]'), '/', 1), '50.00');
      PERFORM set_config('app.restoring', 'on', true);
      UPDATE public.sales_returns SET total_amount = 95 WHERE id = current_setting('rr.k') || 'WU5';
      PERFORM set_config('app.restoring', '', true);
      PERFORM pg_temp.eqt('16 part paid, the bill is the limit', pg_temp.till('Y5', 'U5', '[[1,1]]', 50) || ', ' || pg_temp.listed('Y5'),
        '5.00 ok, REFUND_CUT: Till paid Rs 45.00 more than the bill had left: enter it by hand. Rs 5.00 was booked. 50/5.00/50.00');
      -- 17. only the till's own return. All of this runs in one transaction, after the till's returns above
      PERFORM pg_temp.eqt('17 nothing stays behind', COALESCE(current_setting('app.till_return', true), ''), '');
      PERFORM pg_temp.over('N1', 17.51, 55.78, true);
      PERFORM pg_temp.eqt('17 the web on such a bill', pg_temp.ret('X1', 'N1', '[[1,1,17.51,0]]', 11.73), 'REFUND_ABOVE_BILL');
      -- a till's return first, a web return on the same bill after it
      PERFORM pg_temp.sell('N2', '[[1,1,17.51,0],[2,1,50,0],[3,1,20,0]]', 87.51);
      PERFORM pg_temp.stands('WN2', 'N2', 75.78);
      PERFORM pg_temp.eqt('17 till', pg_temp.till('X2', 'N2', '[[1,1]]', 11.73), '11.73 ok');
      PERFORM pg_temp.eqt('17 then the web', pg_temp.ret('X3', 'N2', '[[3,1,20,0]]'), 'REFUND_ABOVE_BILL');
      -- the setting left on with another return's id does nothing
      PERFORM set_config('app.till_return', current_setting('rr.k') || 'X2', true);
      PERFORM pg_temp.eqt('17 another id', pg_temp.ret('X3', 'N2', '[[3,1,20,0]]'), 'REFUND_ABOVE_BILL');
      PERFORM set_config('app.till_return', '', true);
      -- a return without a real id is never the till's, whatever the setting holds: '' (as it reads after a till's return), a blank, none
      PERFORM pg_temp.eqt('17 no id', pg_temp.bare('', 'N1') || ' ' || pg_temp.bare(' ', 'N1'), 'REFUND_ABOVE_BILL REFUND_ABOVE_BILL');
      PERFORM pg_temp.eqt('17 null id', left(pg_temp.bare(NULL, 'N1'), 25), 'null value in column "id"');
      -- a till's return that fails inside takes the setting back with it
      CREATE FUNCTION pg_temp.fail() RETURNS trigger LANGUAGE plpgsql AS $f$ BEGIN RAISE EXCEPTION 'seen %', current_setting('app.till_return', true); END $f$;
      CREATE TRIGGER zz_rr_fail BEFORE INSERT ON public.sales_returns FOR EACH ROW WHEN (NEW.id LIKE 'RR%X4') EXECUTE FUNCTION pg_temp.fail();
      PERFORM pg_temp.eqt('17 fails inside', pg_temp.till('X4', 'N1', '[[1,1]]', 11.73), 'refused SERVER_REFUSED');
      PERFORM pg_temp.eqt('17 with its own id in the setting', (SELECT x.message FROM public.till_bill_exceptions x WHERE x.ref_id = current_setting('rr.k') || 'X4'), 'seen ' || current_setting('rr.k') || 'X4');
      PERFORM pg_temp.eqt('17 and nothing stays behind', COALESCE(current_setting('app.till_return', true), ''), '');
      PERFORM pg_temp.eqt('17 the web after it', pg_temp.ret('X1', 'N1', '[[1,1,17.51,0]]', 11.73), 'REFUND_ABOVE_BILL');
      ok := ok || 'EXCLUSIVE 1-17; ';
    ELSIF m = 'INCLUSIVE' THEN
      -- the refund was right; the GST taken back is now the bill's too
      PERFORM pg_temp.sell('S1', '[[1,1,100,5],[1,1,100,18]]', 200);
      PERFORM pg_temp.eqt('i1', pg_temp.ret('R1', 'S1', '[[1,1,100,5],[1,1,100,18]]'), '200.00/20.02/200.00');
      PERFORM pg_temp.eq('i1 same as the bill', public.sale_gst_amount(current_setting('rr.k') || 'S1', m, 200), 20.02);
      PERFORM pg_temp.sell('S2', '[[1,5,100,5],[1,5,0,5],[2,1,1000,5]]', 1200, 300);
      PERFORM pg_temp.eqt('i2 priced', pg_temp.ret('R2', 'S2', '[[1,5,100,5]]'), '400.00/19.05/400.00');
      PERFORM pg_temp.eqt('i2 other', pg_temp.ret('R2b', 'S2', '[[2,1,1000,5]]'), '800.00/38.10/800.00');
      ok := ok || 'INCLUSIVE i1-i2; ';
    ELSE
      -- no GST, not marked, discount 10 on 100: was 100 back on 90 paid
      PERFORM pg_temp.sell('S1', '[[1,1,100,0]]', 90, 10, false);
      PERFORM pg_temp.eqt('n1', pg_temp.ret('R1', 'S1', '[[1,1,100,0]]', 100), '90.00/0.00/90.00');
      -- in parts, the client's figure too high each time: never above the 90 paid
      PERFORM pg_temp.sell('S2', '[[1,4,25,0]]', 90, 10, false);
      PERFORM pg_temp.eq('n2a', split_part(pg_temp.ret('R2a', 'S2', '[[1,3,25,0]]', 75), '/', 1)::numeric, 67.5);   -- as after 20270294; before it the two are 75.00 and 15.00
      PERFORM pg_temp.eq('n2b', split_part(pg_temp.ret('R2b', 'S2', '[[1,1,25,0]]', 25), '/', 1)::numeric, 22.5);
      -- a customer's bill of 90, 50 paid: the return is worth 90, money back at most 50
      PERFORM public.process_sale(p_id => current_setting('rr.k') || 'S3', p_shop_id => current_setting('rr.k') || 'C1', p_items => pg_temp.its('[[1,1,100,0]]'),
        p_total_amount => 90, p_payment_method => 'CREDIT', p_payment_status => 'PARTIAL', p_date => '2026-12-01', p_user_id => u, p_tenant_id => t, p_paid_amount => 50, p_discount => 10);
      PERFORM pg_temp.eqt('n3 above paid', pg_temp.ret('R3', 'S3', '[[1,1,100,0]]', 100, 'C1', 50.01), 'REFUND_OVER_CREDIT');
      PERFORM pg_temp.eqt('n3 paid', pg_temp.ret('R3', 'S3', '[[1,1,100,0]]', 100, 'C1', 50), '90.00/0.00/50.00');
      -- a walk-in bill of 90, 50 paid
      PERFORM public.process_sale(p_id => current_setting('rr.k') || 'S4', p_shop_id => NULL, p_items => pg_temp.its('[[1,1,100,0]]'),
        p_total_amount => 90, p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-01', p_user_id => u, p_tenant_id => t, p_paid_amount => 50, p_discount => 10);
      PERFORM pg_temp.eqt('n4 walk-in part paid', pg_temp.ret('R4', 'S4', '[[1,1,100,0]]', 100), '50.00/0.00/50.00');
      -- the same in two parts: 45 back, then the 5 left of the 50
      PERFORM public.process_sale(p_id => current_setting('rr.k') || 'S5', p_shop_id => NULL, p_items => pg_temp.its('[[1,2,50,0]]'),
        p_total_amount => 90, p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-01', p_user_id => u, p_tenant_id => t, p_paid_amount => 50, p_discount => 10);
      PERFORM pg_temp.eqt('n5a', pg_temp.ret('R5a', 'S5', '[[1,1,50,0]]', 45), '45.00/0.00/45.00');
      PERFORM pg_temp.eqt('n5b', pg_temp.ret('R5b', 'S5', '[[1,1,50,0]]', 45), '5.00/0.00/5.00');
      -- every walk-in bill here: money back never above money in
      PERFORM pg_temp.eq('n6 above paid', (SELECT count(*) FROM (
        SELECT s.id FROM public.sales s JOIN public.sales_returns r ON r.sale_id = s.id JOIN public.client_refunds f ON f.return_id = r.id
         WHERE s.tenant_id = t GROUP BY s.id, s."paidAmount" HAVING sum(f.amount) > s."paidAmount") z), 0);
      -- n7. an unmarked bill: cut as before, and now on the owner's list too
      PERFORM pg_temp.over('O1', 17.51, 55.78, false), pg_temp.over('O2', 17.51, 55.78, false), pg_temp.over('O3', 17.51, 51.00, false), pg_temp.over('O4', 17.51, 51.01, false),
              pg_temp.over('O5', 17.51, 67.51, false), pg_temp.over('O6', 0.90, 50.90, false), pg_temp.over('O7', 17.51, 55.78, false), pg_temp.over('O8', 17.51, 50.50, false);
      PERFORM pg_temp.eqt('16 paid what is left', pg_temp.till('V1', 'O1', '[[1,1]]', 11.73) || ', ' || pg_temp.goods('V1') || ', ' || pg_temp.listed('V1'),
        '11.73 ok, 1 of 1, REFUND_CUT: Goods worth Rs 17.51 came back, but the bill had only Rs 11.73 left to give back. Rs 11.73 was booked. 11.73/11.73/17.51');
      PERFORM pg_temp.eqt('16 paid more', pg_temp.till('V2', 'O2', '[[1,1]]', 17.51) || ', ' || pg_temp.goods('V2') || ', ' || pg_temp.listed('V2'),
        '11.73 ok, 1 of 1, REFUND_CUT: Till paid Rs 5.78 more than the bill had left: enter it by hand. Rs 11.73 was booked. 17.51/11.73/17.51');
      PERFORM pg_temp.eqt('16 paid less', pg_temp.till('V7', 'O7', '[[1,1]]', 5) || ', ' || pg_temp.listed('V7'),
        '11.73 ok, REFUND_CUT: Goods worth Rs 17.51 came back, but the bill had only Rs 11.73 left to give back. Rs 11.73 was booked. The till paid Rs 5.00. 5/11.73/17.51');
      PERFORM pg_temp.eqt('16 a rupee over', pg_temp.till('V3', 'O3', '[[1,1]]', 16.51) || ', ' || pg_temp.listed('V3'), '16.51 ok, not on the list');
      PERFORM pg_temp.eqt('16 1.01 over', pg_temp.till('V4', 'O4', '[[1,1]]', 16.50) || ', ' || pg_temp.listed('V4'),
        '16.50 ok, REFUND_CUT: Goods worth Rs 17.51 came back, but the bill had only Rs 16.50 left to give back. Rs 16.50 was booked. 16.50/16.50/17.51');
      PERFORM pg_temp.eqt('16 under a rupee, paid more', pg_temp.till('V8', 'O8', '[[1,1]]', 17.51) || ', ' || regexp_replace(pg_temp.listed('V8'), '/[^/]*$', ''),
        '17.01 differs, TOTAL_DIFFERS: Till paid Rs 0.50 more than the bill had left: enter it by hand. Rs 17.01 was booked. 17.51/17.01');
      PERFORM pg_temp.eqt('16 nothing left', pg_temp.till('V5', 'O5', '[[1,1]]', 0) || ', ' || pg_temp.goods('V5') || ', ' || pg_temp.listed('V5'),
        '0.00 ok, 1 of 1, REFUND_CUT: Goods worth Rs 17.51 came back, but the bill had only Rs 0.00 left to give back. Rs 0.00 was booked. 0/0.00/17.51');
      PERFORM pg_temp.eqt('16 nothing left, goods of 0.90', pg_temp.till('V6', 'O6', '[[1,1]]', 0) || ', ' || pg_temp.goods('V6') || ', ' || pg_temp.listed('V6'), '0.00 ok, 1 of 1, not on the list');
      PERFORM pg_temp.eqt('16 sent again', pg_temp.till('V2', 'O2', '[[1,1]]', 17.51) || ', ' || pg_temp.goods('V2'), '11.73 ok, 1 of 1');
      PERFORM pg_temp.eqt('16 cash out is what is booked', (SELECT string_agg(f.amount::text, ' ' ORDER BY f.id) FROM public.client_refunds f WHERE f.id ~ ('^RFD-' || current_setting('rr.k') || 'V[1-8]$')), '11.73 11.73 16.51 16.50 11.73 17.01');
      -- one product on two lines at one price
      PERFORM pg_temp.sell('O9', '[[1,1,17.51,0],[1,1,17.51,0],[2,1,50,0]]', 85.02, 0, false);
      PERFORM pg_temp.stands('WO9', 'O9', 73.29);
      PERFORM pg_temp.eqt('16 two lines', pg_temp.till('V9', 'O9', '[[1,1]]', 11.73) || ', ' || pg_temp.listed('V9'),
        '11.73 ok, REFUND_CUT: Goods worth Rs 17.51 came back, but the bill had only Rs 11.73 left to give back. Rs 11.73 was booked. 11.73/11.73/17.51');
      ok := ok || 'NONE; ';
    END IF;
  END LOOP;

  -- not callable by a signed-in user
  PERFORM pg_temp.eqt('grants', (has_function_privilege('authenticated', 'public.sale_units_back(uuid,text,text,text,jsonb)', 'EXECUTE')
    OR has_function_privilege('authenticated', 'public.sales_return_line_terms(text,uuid,text,jsonb)', 'EXECUTE')
    OR has_function_privilege('authenticated', 'public.till_return_split(uuid,text,text,numeric,jsonb,integer)', 'EXECUTE')
    OR has_function_privilege('anon', 'public.sales_return_refund_capped(text,uuid,text,text,numeric)', 'EXECUTE'))::text, 'false');
  RAISE EXCEPTION 'ALL OK (rolled back): %grants', ok;
END
$t$;
