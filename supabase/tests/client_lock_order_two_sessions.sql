-- ==============================================================
-- client_lock_order (20270237): two-session lock-order check (DEV only)
-- ==============================================================
-- Run by hand in two psql sessions (A and B) on the DEV database. It makes a
-- throwaway tenant that is COMMITTED (the two sessions must both see it),
-- then removes it in step 4.
--
-- B (void_sale on K1) holds K1's row; A (edit_sale on K2, same client)
-- holds the client lock and its replay needs K1's row. Expected below.
--
-- ---- step 1 (either session, once): the throwaway shop ----------------
-- One client, two bills: K1 credit 500 (older), K2 cash 1000 with a 300
-- receipt named on it (a replay spreads it).
BEGIN;
SET LOCAL lock_timeout = '10s';
-- A test-only pause: the first sales UPDATE of a session that sets
-- app.lo237_sleep = 'on' sleeps 8 s while it holds the bill row, which
-- opens the window between void_sale's row lock and the replay's client
-- lock. Only this tenant; stands aside under app.restoring; dropped in step 4.
CREATE OR REPLACE FUNCTION public._lo237_sleep() RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $f$
BEGIN
  IF COALESCE(current_setting('app.restoring', true), '') = 'on' THEN RETURN NEW; END IF;
  IF NEW.tenant_id = '00000000-0000-4000-8000-00000000d237'
     AND COALESCE(current_setting('app.lo237_sleep', true), '') = 'on' THEN
    PERFORM set_config('app.lo237_sleep', '', true);
    PERFORM pg_sleep(8);
  END IF;
  RETURN NEW;
END $f$;
CREATE TRIGGER zz_lo237_sleep BEFORE UPDATE ON public.sales FOR EACH ROW EXECUTE FUNCTION public._lo237_sleep();
INSERT INTO public.tenants (id, name, slug)
VALUES ('00000000-0000-4000-8000-00000000d237', 'lock order test', 'lock-order-test-237');
INSERT INTO public.users (id, name, tenant_id, roles)
VALUES ('00000000-0000-4000-8000-00000000e237', 'lock order owner', '00000000-0000-4000-8000-00000000d237', ARRAY['OWNER']);
INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES
  ('LO237-CASH', '00000000-0000-4000-8000-00000000d237', 'Cash', 'CASH', 0, true);
INSERT INTO public.clients (id, tenant_id, name)
VALUES ('LO237-C', '00000000-0000-4000-8000-00000000d237', 'lock order client');
SELECT set_config('request.jwt.claims', '{"sub":"00000000-0000-4000-8000-00000000e237","role":"authenticated"}', true); SELECT set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-00000000e237', true);
SELECT public.process_sale(p_id => 'LO237-K1', p_shop_id => 'LO237-C', p_items => '[]'::jsonb, p_total_amount => 500,
  p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_date => '2026-12-09',
  p_user_id => '00000000-0000-4000-8000-00000000e237', p_tenant_id => '00000000-0000-4000-8000-00000000d237', p_paid_amount => 0);
SELECT public.process_sale(p_id => 'LO237-K2', p_shop_id => 'LO237-C', p_items => '[]'::jsonb, p_total_amount => 1000,
  p_payment_method => 'CASH', p_payment_status => 'UNPAID', p_date => '2026-12-10',
  p_user_id => '00000000-0000-4000-8000-00000000e237', p_tenant_id => '00000000-0000-4000-8000-00000000d237', p_paid_amount => 0);
SELECT public.settle_client_payment(p_id => 'LO237-P', p_tenant_id => '00000000-0000-4000-8000-00000000d237',
  p_client_id => 'LO237-C', p_amount => 300, p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL,
  p_recorded_by => '00000000-0000-4000-8000-00000000e237', p_bills => ARRAY['LO237-K2']);
COMMIT;

-- ---- step 2: session B first ----------------------------------------
-- BEGIN;
-- SET lock_timeout = '20s'; SET deadlock_timeout = '200ms';
-- SELECT set_config('request.jwt.claims', '{"sub":"00000000-0000-4000-8000-00000000e237","role":"authenticated"}', true); SELECT set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-00000000e237', true);
-- SELECT set_config('app.lo237_sleep', 'on', true);
-- SELECT public.void_sale('LO237-K1', 'lock order test', '00000000-0000-4000-8000-00000000d237');
-- COMMIT;
--
-- ---- step 3, one second after B started: session A ------------------------
-- BEGIN;
-- SET lock_timeout = '20s'; SET deadlock_timeout = '200ms';
-- SELECT set_config('request.jwt.claims', '{"sub":"00000000-0000-4000-8000-00000000e237","role":"authenticated"}', true); SELECT set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-00000000e237', true);
-- SELECT public.edit_sale(p_id => 'LO237-K2', p_items => '[]'::jsonb, p_total_amount => 900,
--   p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_paid_amount => 300, p_date => '2026-12-10',
--   p_shop_id => 'LO237-C', p_user_id => '00000000-0000-4000-8000-00000000e237',
--   p_tenant_id => '00000000-0000-4000-8000-00000000d237');
-- COMMIT;
--
-- Without 20270237: B holds K1's row (paused in the UPDATE), A takes the
-- client lock and its replay waits for K1's row, B's replay waits for the
-- client lock: one of them fails with 40P01 deadlock_detected.
-- With 20270237: B takes the client lock before K1's row; A waits for it at
-- its start and runs after B commits. Both commit.
-- Other functions: swap B's call (settle_sale_payment, delete_sale,
-- unvoid_sale after a void, reverse_sale_collection, confirm_upi_sale,
-- process_sales_return on LO237-K1).
--
-- ---- step 4 (either session): cleanup ------------------------------------
-- Every public table with a tenant_id loses the test tenant's rows; tables
-- other rows point at are retried on the next pass (foreign keys).
BEGIN;
SELECT set_config('app.restoring', 'on', true);
DO $c$
DECLARE r record; v_left int; v_pass int := 0;
BEGIN
  LOOP
    v_pass := v_pass + 1; v_left := 0;
    FOR r IN SELECT c.table_name FROM information_schema.columns c
               JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name
              WHERE c.table_schema = 'public' AND c.column_name = 'tenant_id' AND t.table_type = 'BASE TABLE'
                AND c.table_name NOT LIKE '\_%' LOOP
      BEGIN
        EXECUTE format('DELETE FROM public.%I WHERE tenant_id::text = %L', r.table_name, '00000000-0000-4000-8000-00000000d237');
      EXCEPTION WHEN foreign_key_violation THEN v_left := v_left + 1;
      END;
    END LOOP;
    EXIT WHEN v_left = 0;
    IF v_pass >= 8 THEN RAISE EXCEPTION 'cleanup: % tables still blocked', v_left; END IF;
  END LOOP;
  DELETE FROM public.tenants WHERE id = '00000000-0000-4000-8000-00000000d237';
END $c$;
SET LOCAL lock_timeout = '10s';
DROP TRIGGER zz_lo237_sleep ON public.sales;
DROP FUNCTION public._lo237_sleep();
COMMIT;
