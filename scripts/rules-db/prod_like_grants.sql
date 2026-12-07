-- Before the applied and pending migrations (loaded in both modes): give the
-- captured functions the grants the repo's migrations gave them, so the migrations' grant copying is tested on
-- something other than the default. The roles are empty NOLOGIN stand-ins for
-- Supabase's. Production's real grants were not captured: read them before
-- applying (see the report / migration headers).
--   settle_sale_payment: 20261128_a_record_client_payment_settlement_functions,
--                        20270101_credit_part_payment_is_a_payment
--   adjust_inventory_atomic: 20260722_adjust_inventory_atomic_batch_cost
DO $r$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN CREATE ROLE service_role NOLOGIN; END IF;
END
$r$;

REVOKE ALL ON FUNCTION public.settle_sale_payment(text,numeric,uuid,text,date,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.settle_sale_payment(text,numeric,uuid,text,date,text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.adjust_inventory_atomic(text, uuid, numeric, text, text, uuid, text, text, text, boolean, numeric, text) TO authenticated;

-- void_sale / unvoid_sale as production had them before 20270113 (catalog
-- read 2026-12-06): PUBLIC, anon, authenticated and service_role may execute.
-- 20270113 (applied-migrations.txt) revokes PUBLIC and anon on purpose;
-- migration_checks.sql checks that.
GRANT EXECUTE ON FUNCTION public.void_sale(text,text,uuid) TO PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.unvoid_sale(text,numeric,uuid) TO PUBLIC, anon, authenticated, service_role;

-- process_sales_return / reverse_sales_return as production has them (catalog
-- read 2026-12-06): postgres, authenticated and service_role only.
REVOKE ALL ON FUNCTION public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.reverse_sales_return(text,uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.reverse_sales_return(text,uuid) TO authenticated, service_role;

-- get_pl_ranged on production (read 2026-12-07): postgres, authenticated and
-- service_role only; no PUBLIC, no anon. 20270167's closing check asks.
REVOKE ALL ON FUNCTION public.get_pl_ranged(uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_pl_ranged(uuid, date, date) TO authenticated, service_role;
-- gl_post_sales and gl_post_sales_returns (trigger functions) on production
-- (read 2026-12-07): postgres and service_role only.
REVOKE ALL ON FUNCTION public.gl_post_sales() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.gl_post_sales_returns() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.gl_post_sales() TO service_role;
GRANT EXECUTE ON FUNCTION public.gl_post_sales_returns() TO service_role;
