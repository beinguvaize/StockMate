-- NOT a test: the undo of 20270312.
--
-- What it does to the shops:
--   * WHOLESALE becomes RETAIL. The older check does not allow WHOLESALE. The menu stays the
--     same, and shows Manufacturing again unless the owner switched it off. Only a count is printed: to put them back
--     later, first keep the answer of SELECT id FROM tenants WHERE business_type = 'WHOLESALE'.
--   * What a shop sells stays in tenants.sells, unread. An app that does not read it shows a
--     grocery the full Retail menu again.
--   * The owner's own switches stay in tenants.modules.
-- Put the older create-tenant back first: the new one sends WHOLESALE.
SET LOCAL lock_timeout = '2s';
DO $undo$
DECLARE n int;
BEGIN
  UPDATE public.tenants SET business_type = 'RETAIL' WHERE business_type = 'WHOLESALE';
  GET DIAGNOSTICS n = ROW_COUNT;
  RAISE NOTICE '20270312 undone: % shops went from WHOLESALE to RETAIL', n;
END $undo$;
ALTER TABLE public.tenants
  DROP CONSTRAINT IF EXISTS tenants_business_type_chk,
  ADD CONSTRAINT tenants_business_type_chk CHECK (business_type IN ('RETAIL','RESTAURANT','SERVICES'));
DROP FUNCTION IF EXISTS public.change_business_type(text, text, boolean), public.set_shop_switch(text, boolean), public.shop_of_owner(),
  public.vehicles_hide_block(uuid, boolean, boolean),
  public.switches_beyond_plan(text[]), public.shop_switches_by_hand(jsonb), public.shop_switch_defaults(text, text);
