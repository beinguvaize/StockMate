-- Undo 20270261: process_sale and dispatch_sale get their old line back and lose the guard, exactly.
DO $undo$
DECLARE
  c_old constant text := 'ON CONFLICT (location_id, product_id, tenant_id) DO NOTHING;';
  c_new constant text := 'ON CONFLICT DO NOTHING;';
  c_guard constant text := $guard$
      -- first_sales_at_once (20270261): no row of this shop was updated though the
      -- place has one for this product: refuse, never save a bill that takes no stock.
      IF NOT FOUND AND EXISTS (SELECT 1 FROM public.inventory_balances
           WHERE location_id = v_source_location AND product_id = item.id) THEN
        RAISE EXCEPTION 'The stock record of % at this place is filed under another shop, so the bill was not saved.', COALESCE(item.name, item.id)
          USING HINT = 'STOCK_ROW_OF_ANOTHER_SHOP';
      END IF;$guard$;
  r     record;
BEGIN
  FOR r IN SELECT oid, proname, prosrc FROM pg_proc
            WHERE pronamespace = 'public'::regnamespace AND proname IN ('process_sale', 'dispatch_sale') LOOP
    IF length(r.prosrc) - length(replace(r.prosrc, c_new, '')) <> length(c_new) OR position(c_old IN r.prosrc) > 0
       OR length(r.prosrc) - length(replace(r.prosrc, c_guard, '')) <> length(c_guard) THEN
      RAISE EXCEPTION '% does not have the 20270261 line and guard exactly once; nothing changed', r.proname;
    END IF;
    EXECUTE replace(replace(pg_get_functiondef(r.oid), c_guard, ''), c_new, c_old);
  END LOOP;
END
$undo$;
NOTIFY pgrst, 'reload schema';
