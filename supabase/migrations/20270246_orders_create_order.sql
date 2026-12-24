-- ==============================================================
-- 20270246: orders can be created; one price per product, tier and quantity
-- ==============================================================
-- Production has the orders and price_lists tables and advance_order_status,
-- but not create_order, and price_lists has no unique rule. So on the web
-- "New order" and saving a tier price both fail there. No order or price
-- exists on production.
--
-- 1. create_order(): the 12 arguments src/hooks/useOrders.js sends, one
--    signature. p_tenant_id must be the caller's own shop (or a platform
--    admin), fixed search_path, EXECUTE for authenticated and service_role
--    only. Order numbers run per shop (ORD-0001, ORD-0002, ...): the highest
--    one the shop has, removed orders included, plus one, taken under a lock
--    per shop, so two tills cannot get the same number. There is no
--    sequence: one shared by all shops shows each shop the others' volume,
--    and a restored shop would not go on from its own last number.
-- 2. price_lists UNIQUE (tenant_id, tier, product_id, min_qty): the columns
--    the web's price save names in onConflict. Refuses if duplicates exist.
--
-- Not made here: resolve_price (nothing calls it; the web works the price out
-- in src/lib/priceResolver.js) and an updated_at trigger on orders (the web
-- and advance_order_status set updated_at themselves).
--
-- Backup and restore: orders and price_lists are ordinary shop tables
-- (shop_backup_tables, mode RESTORE). No trigger is added, so none needs the
-- restoring guard, and there is no counter to carry over.
--
-- Undo: supabase/tests/orders_create_order_undo.sql
-- Test: supabase/tests/orders_create_order_test.sql

SET lock_timeout = '10s';

DO $g$
DECLARE v_other text; v_n bigint;
BEGIN
  IF to_regclass('public.orders') IS NULL OR to_regclass('public.price_lists') IS NULL THEN
    RAISE EXCEPTION '20270246: orders or price_lists is missing; nothing changed';
  END IF;
  SELECT string_agg(p.oid::regprocedure::text, ', ') INTO v_other FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'create_order'
     AND p.oid IS DISTINCT FROM to_regprocedure('public.create_order(uuid,text,text,text,text,jsonb,numeric,numeric,numeric,text,date,text)');
  IF v_other IS NOT NULL THEN
    RAISE EXCEPTION '20270246: another create_order exists (%); nothing changed', v_other;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint c
     WHERE c.conrelid = 'public.price_lists'::regclass AND c.contype = 'u'
       AND pg_get_constraintdef(c.oid) = 'UNIQUE (tenant_id, tier, product_id, min_qty)'
  ) THEN
    LOCK TABLE public.price_lists IN SHARE ROW EXCLUSIVE MODE;
    SELECT count(*) INTO v_n FROM (
      SELECT 1 FROM public.price_lists GROUP BY tenant_id, tier, product_id, min_qty HAVING count(*) > 1) d;
    IF v_n > 0 THEN
      RAISE EXCEPTION '20270246: % product, tier and quantity groups in price_lists have more than one price; nothing changed', v_n;
    END IF;
    ALTER TABLE public.price_lists
      ADD CONSTRAINT price_lists_tenant_id_tier_product_id_min_qty_key UNIQUE (tenant_id, tier, product_id, min_qty);
  END IF;
END $g$;

CREATE OR REPLACE FUNCTION public.create_order(
  p_tenant_id uuid, p_client_id text, p_client_name text, p_order_type text,
  p_price_tier text, p_items jsonb, p_subtotal numeric, p_discount numeric,
  p_grand_total numeric, p_notes text, p_requested_date date, p_created_by text
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $f$
DECLARE
  v_id  uuid := gen_random_uuid();
  v_seq bigint;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Not allowed to create orders for this shop.' USING ERRCODE = '42501';
  END IF;

  -- One at a time per shop until this order is committed.
  PERFORM pg_advisory_xact_lock(hashtextextended('create_order:' || p_tenant_id::text, 0));
  SELECT COALESCE(max(substring(order_number FROM '^ORD-([0-9]{1,15})$')::bigint), 0) + 1 INTO v_seq
    FROM public.orders WHERE tenant_id = p_tenant_id;

  INSERT INTO public.orders (
    id, tenant_id, order_number, client_id, client_name,
    order_type, price_tier, status, items,
    subtotal, discount, grand_total, notes, requested_date, created_by
  ) VALUES (
    v_id, p_tenant_id,
    'ORD-' || lpad(v_seq::text, greatest(4, length(v_seq::text)), '0'),
    p_client_id, COALESCE(p_client_name, ''),
    upper(COALESCE(p_order_type, 'B2B')), upper(COALESCE(p_price_tier, 'RETAIL')),
    'DRAFT', COALESCE(p_items, '[]'::jsonb),
    COALESCE(p_subtotal, 0), COALESCE(p_discount, 0), COALESCE(p_grand_total, 0),
    p_notes, p_requested_date, p_created_by
  );
  RETURN v_id;
END;
$f$;

REVOKE ALL ON FUNCTION public.create_order(uuid,text,text,text,text,jsonb,numeric,numeric,numeric,text,date,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_order(uuid,text,text,text,text,jsonb,numeric,numeric,numeric,text,date,text) TO authenticated, service_role;
