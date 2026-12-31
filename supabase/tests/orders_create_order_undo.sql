-- Undo of 20270246, for production: create_order and the price rule go.
-- Orders and prices already saved stay. NOT for DEV: create_order and the
-- rule were there before 20270246 (20260425), so this refuses where
-- public.order_seq, which only that older version used, exists.
SET lock_timeout = '10s';

DO $u$
BEGIN
  IF to_regclass('public.order_seq') IS NOT NULL THEN
    RAISE EXCEPTION 'undo 20270246: this database had create_order before 20270246 (order_seq exists); nothing changed';
  END IF;
  DROP FUNCTION IF EXISTS public.create_order(uuid,text,text,text,text,jsonb,numeric,numeric,numeric,text,date,text);
  ALTER TABLE public.price_lists DROP CONSTRAINT IF EXISTS price_lists_tenant_id_tier_product_id_min_qty_key;
END $u$;
