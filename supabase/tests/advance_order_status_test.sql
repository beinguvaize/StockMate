-- ==============================================================
-- advance_order_status -- every allowed and refused move, cross-tenant refusal
-- ==============================================================
-- Exercises 20261128_advance_order_status_no_picking.sql as a signed-in shop
-- user (role authenticated). Run on DEV only. Writes nothing: the block always
-- ends with RAISE EXCEPTION 'ROLLBACK REPORT: ...', which rolls everything
-- back and carries the results. Every entry must read PASS.
-- Set `me_user` / `me` to a dev user and their shop, `other` to another shop.
-- Last run on dev 28 Nov 2026: all PASS.
DO $t$
DECLARE
  me_user text := '11111111-1111-4111-8111-111111111111';
  me      uuid := '22222222-2222-4222-8222-222222222222';
  other   uuid := '2eaaf92d-364a-49c9-ab4c-16bd167b33ad';
  r text := '';
  o uuid; oo uuid;
  c record;
  st text;
BEGIN
  r := r || format('anon=%s authenticated=%s; ',
    has_function_privilege('anon', 'public.advance_order_status(uuid,text,uuid,text,text,text)', 'EXECUTE'),
    has_function_privilege('authenticated', 'public.advance_order_status(uuid,text,uuid,text,text,text)', 'EXECUTE'));
  PERFORM set_config('request.jwt.claims', json_build_object('sub', me_user, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', me_user, true);

  FOR c IN SELECT * FROM (VALUES
     ('DRAFT','CONFIRMED',true),('DRAFT','CANCELLED',true),('DRAFT','DISPATCHED',false),('DRAFT','INVOICED',false),
     ('CONFIRMED','DISPATCHED',true),('CONFIRMED','PICKING',true),('CONFIRMED','CANCELLED',true),
     ('CONFIRMED','DELIVERED',false),('CONFIRMED','INVOICED',false),('CONFIRMED','DRAFT',false),
     ('PICKING','DISPATCHED',true),('PICKING','CANCELLED',true),('PICKING','CONFIRMED',false),('PICKING','DELIVERED',false),
     ('DISPATCHED','DELIVERED',true),('DISPATCHED','CANCELLED',true),('DISPATCHED','INVOICED',false),('DISPATCHED','CONFIRMED',false),
     ('DELIVERED','INVOICED',true),('DELIVERED','CANCELLED',false),('DELIVERED','DISPATCHED',false),
     ('INVOICED','CANCELLED',false),('INVOICED','DRAFT',false),
     ('CANCELLED','DRAFT',true),('CANCELLED','CONFIRMED',false)) v(f, t, ok)
  LOOP
    o := gen_random_uuid();
    INSERT INTO public.orders(id, tenant_id, order_number, status) VALUES (o, me, 'T-' || left(o::text, 6), c.f);
    BEGIN
      SET LOCAL ROLE authenticated;
      PERFORM public.advance_order_status(o, c.t, me, NULL, 'sale-x', NULL);
      RESET ROLE;
      SELECT status INTO st FROM public.orders WHERE id = o;
      r := r || format('%s>%s:%s ', c.f, c.t, CASE WHEN c.ok AND st = c.t THEN 'PASS' ELSE 'FAIL(allowed,' || st || ')' END);
    EXCEPTION WHEN OTHERS THEN
      RESET ROLE;
      r := r || format('%s>%s:%s ', c.f, c.t, CASE WHEN NOT c.ok THEN 'PASS' ELSE 'FAIL(' || SQLERRM || ')' END);
    END;
  END LOOP;

  -- Another shop's order: refused whether the caller names that shop or their own.
  oo := gen_random_uuid();
  INSERT INTO public.orders(id, tenant_id, order_number, status) VALUES (oo, other, 'X-1', 'DRAFT');
  BEGIN SET LOCAL ROLE authenticated; PERFORM public.advance_order_status(oo, 'CONFIRMED', other); RESET ROLE; r := r || 'xtenant(other id):FAIL ';
  EXCEPTION WHEN OTHERS THEN RESET ROLE; r := r || 'xtenant(other id):PASS[' || SQLSTATE || '] '; END;
  BEGIN SET LOCAL ROLE authenticated; PERFORM public.advance_order_status(oo, 'CONFIRMED', me); RESET ROLE; r := r || 'xtenant(own id):FAIL ';
  EXCEPTION WHEN OTHERS THEN RESET ROLE; r := r || 'xtenant(own id):PASS[' || SQLSTATE || '] '; END;
  SELECT status INTO st FROM public.orders WHERE id = oo;
  r := r || 'other row still ' || st;

  RAISE EXCEPTION 'ROLLBACK REPORT: %', r;
END $t$;
