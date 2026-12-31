-- What kind of business a shop is, chosen and changed on the server.
--
-- Before: tenants.business_type knew three kinds. The owner's screen wrote it
-- (and the switches in tenants.modules) straight to the table, where an owner
-- may only read: the write touched no row, and the screen said "Saved".
--
--   * business_type also takes WHOLESALE (Van / wholesale).
--   * sells: what a Shop (RETAIL) sells. NULL = not chosen = today's settings.
--     Read only while the type is RETAIL.
--   * modules: from now on, the switches the owner set by hand and nothing
--     else, also when one is the same as the default. What is in it today is
--     what differs from the default, so it reads the same.
--   * change_business_type(type, sells, apply): the owner sees what would show,
--     hide and stay; with apply it is done. The owner's switches stay and no
--     data is touched.
--   * set_shop_switch(key, on): one switch, by hand. NULL = the default again.
--   * Vehicles are not hidden while a van route is open (ROUTE_OPEN): the driver
--     would lose the stops. The preview says it as `blocked`.
--   * Restaurant and Services cannot be chosen yet; a shop that is one stays one.
--
-- What a shop sees = shop_switch_defaults(type, sells), then its own switches,
-- then its plan. src/lib/verticals.js has the same defaults; its test reads
-- them from this file.
--
-- Existing shops: no row changes. No policy is added on tenants: the two
-- functions are the only way in for an owner. Plan limits are not touched.
-- An app that does not know WHOLESALE shows it as Retail: the same, and
-- Manufacturing. Apply before the create-tenant function that sends `sells`.
-- Run twice, the second run changes nothing.
-- Undo: supabase/tests/business_kinds_undo.sql (says what happens to WHOLESALE).

SET LOCAL lock_timeout = '2s';

ALTER TABLE public.tenants ADD COLUMN IF NOT EXISTS sells text;
ALTER TABLE public.tenants
  DROP CONSTRAINT IF EXISTS tenants_business_type_chk,
  DROP CONSTRAINT IF EXISTS tenants_sells_chk,
  ADD CONSTRAINT tenants_business_type_chk CHECK (business_type IN ('RETAIL','WHOLESALE','RESTAURANT','SERVICES')),
  ADD CONSTRAINT tenants_sells_chk CHECK (sells IN ('grocery','hardware','stationery','bakery','vegetables_fish','mobile','parts','other'));
COMMENT ON COLUMN public.tenants.sells IS 'What a RETAIL shop sells; NULL = not chosen. Written by change_business_type and create-tenant.';
COMMENT ON COLUMN public.tenants.modules IS 'Only the switches the owner set by hand. Written by set_shop_switch.';

-- The switches that do something. pos, orders, tables, modifiers and channels do nothing and are left out.
CREATE OR REPLACE FUNCTION public.shop_switch_defaults(p_type text, p_sells text)
RETURNS jsonb
LANGUAGE sql
IMMUTABLE
SET search_path TO 'public'
AS $function$
  SELECT CASE p_type
      WHEN 'RESTAURANT' THEN '{"inventory":true,"manufacturing":true,"vehicles":false,"payroll":true,"kot":true,"recipe_deduct":true,"appointments":false,"automotive":false,"supermarket":false}'::jsonb
      WHEN 'SERVICES'   THEN '{"inventory":true,"manufacturing":false,"vehicles":false,"payroll":true,"kot":false,"recipe_deduct":false,"appointments":true,"automotive":false,"supermarket":false}'::jsonb
      WHEN 'WHOLESALE'  THEN '{"inventory":true,"manufacturing":false,"vehicles":true,"payroll":true,"kot":false,"recipe_deduct":false,"appointments":false,"automotive":false,"supermarket":false}'::jsonb
      ELSE                   '{"inventory":true,"manufacturing":true,"vehicles":true,"payroll":true,"kot":false,"recipe_deduct":false,"appointments":false,"automotive":false,"supermarket":false}'::jsonb
    END
    || CASE WHEN p_type IS DISTINCT FROM 'RETAIL' THEN '{}'::jsonb
      ELSE CASE p_sells
        WHEN 'grocery'         THEN '{"vehicles":false,"manufacturing":false,"supermarket":true}'::jsonb
        WHEN 'vegetables_fish' THEN '{"vehicles":false,"manufacturing":false,"supermarket":true}'::jsonb
        WHEN 'hardware'        THEN '{"manufacturing":false}'::jsonb
        WHEN 'stationery'      THEN '{"vehicles":false,"manufacturing":false}'::jsonb
        WHEN 'bakery'          THEN '{"vehicles":false}'::jsonb
        WHEN 'mobile'          THEN '{"vehicles":false,"manufacturing":false}'::jsonb
        WHEN 'parts'           THEN '{"automotive":true}'::jsonb
        ELSE '{}'::jsonb
      END
    END;
$function$;

-- The owner's own switches: known ones, true or false.
CREATE OR REPLACE FUNCTION public.shop_switches_by_hand(p_modules jsonb)
RETURNS jsonb
LANGUAGE sql
IMMUTABLE
SET search_path TO 'public'
AS $function$
  SELECT COALESCE(jsonb_object_agg(e.key, e.value), '{}'::jsonb)
    FROM jsonb_each(CASE WHEN jsonb_typeof(p_modules) = 'object' THEN p_modules ELSE '{}'::jsonb END) e
   WHERE jsonb_typeof(e.value) = 'boolean' AND public.shop_switch_defaults('RETAIL', NULL) ? e.key;
$function$;

-- Those of p_keys the caller's plan does not include.
CREATE OR REPLACE FUNCTION public.switches_beyond_plan(p_keys text[])
RETURNS jsonb
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  SELECT COALESCE(jsonb_agg(k ORDER BY k), '[]'::jsonb)
    FROM unnest(p_keys) k
   WHERE NOT public.has_module_access(CASE k
           WHEN 'kot' THEN 'kds' WHEN 'recipe_deduct' THEN 'manufacturing'
           WHEN 'automotive' THEN 'inventory' WHEN 'supermarket' THEN 'sales' ELSE k END);
$function$;

-- The caller's own shop, when the caller is its owner. Refuses anybody else.
CREATE OR REPLACE FUNCTION public.shop_of_owner()
RETURNS uuid
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_shop uuid := public.current_tenant_id();
BEGIN
  IF v_shop IS NULL OR NOT EXISTS (
       SELECT 1 FROM public.users
        WHERE id = auth.uid()::text AND tenant_id = v_shop AND deleted_at IS NULL AND 'OWNER' = ANY(roles)) THEN
    RAISE EXCEPTION 'Only the owner of the shop can change this.' USING ERRCODE = '42501', HINT = 'NOT_OWNER';
  END IF;
  RETURN v_shop;
END;
$function$;

-- Why vehicles cannot be hidden now, or NULL: a van route is still open. Only when they are
-- shown today; where the plan already hides them, nothing is taken away and nobody could finish it.
CREATE OR REPLACE FUNCTION public.vehicles_hide_block(p_shop uuid, p_shown boolean, p_will boolean)
RETURNS jsonb
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  SELECT jsonb_build_object('code', 'ROUTE_OPEN', 'message', 'A van route is still open. Finish it first, then change.')
   WHERE p_shown AND NOT p_will
     AND EXISTS (SELECT 1 FROM public.routes
                  WHERE tenant_id = p_shop AND deleted_at IS NULL
                    AND upper(btrim(status)) IN ('PLANNED','ACTIVE','IN_TRANSIT'))
     AND public.switches_beyond_plan('{vehicles}') = '[]'::jsonb;
$function$;

CREATE OR REPLACE FUNCTION public.change_business_type(p_type text, p_sells text DEFAULT NULL, p_apply boolean DEFAULT false)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_shop  uuid := public.shop_of_owner();
  v_type  text := upper(trim(p_type));
  v_sells text := NULLIF(lower(trim(p_sells)), '');
  v_now   public.tenants;
  v_hand  jsonb;
  v_old   jsonb;
  v_new   jsonb;
  v_on    text[];
  v_block jsonb;
BEGIN
  IF COALESCE(v_type NOT IN ('RETAIL','WHOLESALE','RESTAURANT','SERVICES'), true)
     OR v_sells NOT IN ('grocery','hardware','stationery','bakery','vegetables_fish','mobile','parts','other') THEN
    RAISE EXCEPTION 'This kind of business is not known. Update the app and choose again.' USING ERRCODE = '22023', HINT = 'KIND_UNKNOWN';
  END IF;

  SELECT * INTO v_now FROM public.tenants WHERE id = v_shop FOR NO KEY UPDATE;
  IF v_type IN ('RESTAURANT','SERVICES') AND v_now.business_type IS DISTINCT FROM v_type THEN
    RAISE EXCEPTION '% is coming soon. Choose Shop or Van / wholesale for now.', initcap(v_type) USING ERRCODE = '22023', HINT = 'KIND_NOT_READY';
  END IF;
  IF v_type <> 'RETAIL' THEN v_sells := NULL; END IF;

  v_hand := public.shop_switches_by_hand(v_now.modules);
  v_old  := public.shop_switch_defaults(v_now.business_type, v_now.sells) || v_hand;
  v_new  := public.shop_switch_defaults(v_type, v_sells) || v_hand;
  SELECT COALESCE(array_agg(key), '{}') INTO v_on FROM jsonb_each(v_new) WHERE value = 'true'::jsonb;

  v_block := public.vehicles_hide_block(v_shop, (v_old ->> 'vehicles')::boolean, (v_new ->> 'vehicles')::boolean);

  IF COALESCE(p_apply, false) THEN
    IF v_block IS NOT NULL THEN
      RAISE EXCEPTION '%', v_block ->> 'message' USING ERRCODE = '22023', HINT = v_block ->> 'code';
    END IF;
    UPDATE public.tenants SET business_type = v_type, sells = v_sells, updated_at = now() WHERE id = v_shop;
  END IF;

  RETURN jsonb_build_object(
    'applied', COALESCE(p_apply, false), 'type', v_type, 'sells', v_sells,
    'show', (SELECT COALESCE(jsonb_agg(key ORDER BY key), '[]') FROM jsonb_each(v_new) WHERE value = 'true'  AND v_old -> key = 'false'),
    'hide', (SELECT COALESCE(jsonb_agg(key ORDER BY key), '[]') FROM jsonb_each(v_new) WHERE value = 'false' AND v_old -> key = 'true'),
    'stay', (SELECT COALESCE(jsonb_agg(key ORDER BY key), '[]') FROM jsonb_each(v_new) WHERE value = 'true'  AND v_old -> key = 'true'),
    'set_by_owner', (SELECT COALESCE(jsonb_agg(k ORDER BY k), '[]') FROM jsonb_object_keys(v_hand) k),
    'needs_plan', public.switches_beyond_plan(v_on),
    'modules', v_hand, 'blocked', v_block);
END;
$function$;

CREATE OR REPLACE FUNCTION public.set_shop_switch(p_key text, p_on boolean)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_shop uuid := public.shop_of_owner();
  v_now  public.tenants;
  v_was  boolean;
  v_on   boolean;
  v_block jsonb;
BEGIN
  IF NOT COALESCE(public.shop_switch_defaults('RETAIL', NULL) ? p_key, false) THEN
    RAISE EXCEPTION 'This switch is not known. Update the app and try again.' USING ERRCODE = '22023', HINT = 'SWITCH_UNKNOWN';
  END IF;

  SELECT * INTO v_now FROM public.tenants WHERE id = v_shop FOR NO KEY UPDATE;
  v_on  := (public.shop_switch_defaults(v_now.business_type, v_now.sells) ->> p_key)::boolean;
  v_was := COALESCE((public.shop_switches_by_hand(v_now.modules) ->> p_key)::boolean, v_on);
  v_on  := COALESCE(p_on, v_on);
  IF p_key = 'vehicles' THEN v_block := public.vehicles_hide_block(v_shop, v_was, v_on); END IF;
  IF v_block IS NOT NULL THEN
    RAISE EXCEPTION '%', v_block ->> 'message' USING ERRCODE = '22023', HINT = v_block ->> 'code';
  END IF;

  UPDATE public.tenants
     SET modules = ((CASE WHEN jsonb_typeof(modules) = 'object' THEN modules ELSE '{}'::jsonb END) - p_key)
                   || (CASE WHEN p_on IS NULL THEN '{}'::jsonb ELSE jsonb_build_object(p_key, p_on) END),
         updated_at = now()
   WHERE id = v_shop
  RETURNING * INTO v_now;

  RETURN jsonb_build_object(
    'key', p_key, 'on', v_on, 'set_by_owner', p_on IS NOT NULL,
    'needs_plan', CASE WHEN v_on THEN public.switches_beyond_plan(ARRAY[p_key]) ELSE '[]'::jsonb END,
    'modules', public.shop_switches_by_hand(v_now.modules));
END;
$function$;

REVOKE ALL ON FUNCTION public.shop_switch_defaults(text, text), public.shop_switches_by_hand(jsonb), public.switches_beyond_plan(text[]),
  public.shop_of_owner(), public.vehicles_hide_block(uuid, boolean, boolean), public.change_business_type(text, text, boolean), public.set_shop_switch(text, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.change_business_type(text, text, boolean), public.set_shop_switch(text, boolean) TO authenticated;
