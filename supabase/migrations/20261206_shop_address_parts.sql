-- The shop's address, kept as parts beside the one printed line
-- ============================================================================
--
-- First-time setup asks for five parts (building and street, area, landmark,
-- city, PIN) and, until now, joined them into business_profile.address and
-- threw the parts away. Settings could then only offer one free-text box, and
-- the e-way bill form had no PIN or city to fill "From pincode" with.
--
-- WHAT THIS ADDS
--
--   address_line1     Building / shop no. and street
--   address_area      Area / locality
--   address_landmark  Landmark (optional)
--   address_city      City
--   address_pin       PIN code, six digits
--
-- All nullable. No backfill: nothing is split out of, or guessed from, an
-- existing line. A shop made before this keeps its line and has no parts
-- until the owner adds them.
--
-- State is NOT a part. The shop's state already lives in business_profile
-- .state / .state_code (setup asks it on its own step; it decides CGST+SGST
-- versus IGST), and stays there. set_shop_address writes those same columns.
--
-- ONE PRINTED LINE, ALWAYS IN STEP
--
-- `address` stays the single line every invoice, receipt, statement, payslip
-- and the e-way bill print. It is kept in step with the parts here, on the
-- server, so no template and no older app version has to change.
--
-- The rule, in the trigger below:
--
--   1. Parts written (any part differs from what was there, or an INSERT that
--      carries parts): the parts are checked (street, area, city and a 6-digit
--      PIN required; landmark optional) and `address` is DERIVED from them, in
--      the order the web's joinAddress uses:
--        "14, 2nd Cross, Jayanagar, Near the bus stop, Bengaluru - 560041"
--      Whatever `address` the same write sent is overwritten.
--
--   2. Only `address` written (an older app: today's web Business page, the
--      phone's Edit business profile sheet, any version before this): the
--      line is kept EXACTLY as sent and the parts are CLEARED.
--      Kept parts would be stale: they would say one thing while every bill
--      printed another, the e-way bill would carry a PIN from an address the
--      owner has replaced, and the next edit would show the old parts back.
--      Clearing makes the shop an "older shop" again: its line prints, and the
--      new screens ask for City and PIN once more. Nothing typed is lost; the
--      line is what the owner asked to print.
--
--   3. Neither changed (an older app re-saving the whole row with the line it
--      read, or any unrelated update): nothing happens.
--
-- During a restore (app.restoring) the trigger stands aside: a restore puts
-- back exactly what was saved. A backup file written before this migration
-- has no part keys; restore_apply's jsonb_populate_recordset gives them NULL,
-- so such a shop comes back as an older shop with its line, as it was.
--
-- WHO MAY CHANGE IT
--
-- The business_profile UPDATE policy already allows only the owner (or a
-- global admin). Through PostgREST a refused UPDATE is silent -- zero rows,
-- no error -- so a screen cannot tell "refused" from "saved". set_shop_address
-- is SECURITY INVOKER (the same policy applies) and says so in words when it
-- refuses, which is what the Settings screens show.

-- ── 1. the columns ──────────────────────────────────────────────────────────

ALTER TABLE public.business_profile
  ADD COLUMN IF NOT EXISTS address_line1    text,
  ADD COLUMN IF NOT EXISTS address_area     text,
  ADD COLUMN IF NOT EXISTS address_landmark text,
  ADD COLUMN IF NOT EXISTS address_city     text,
  ADD COLUMN IF NOT EXISTS address_pin      text;

COMMENT ON COLUMN public.business_profile.address IS
  'The one printed address line. When the address_* parts are set it is derived '
  'from them by business_profile_address_parts(); an update that changes only '
  'this column clears the parts.';
COMMENT ON COLUMN public.business_profile.address_line1 IS 'Building / shop no. and street. NULL for a shop with only the old one-line address.';
COMMENT ON COLUMN public.business_profile.address_area IS 'Area / locality.';
COMMENT ON COLUMN public.business_profile.address_landmark IS 'Landmark, optional. Printed in the one-line address after the area.';
COMMENT ON COLUMN public.business_profile.address_city IS 'City.';
COMMENT ON COLUMN public.business_profile.address_pin IS 'PIN code, six digits.';

-- ── 2. the one line, from the parts ─────────────────────────────────────────
--
-- Same output as joinAddress in src/lib/setupFlow.js (and its Dart copy):
-- newlines and runs of spaces become one space, commas or spaces at either
-- end of a part are dropped, empty parts are left out, city and PIN joined
-- by " - ".

CREATE OR REPLACE FUNCTION public.shop_address_tidy(p text)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path TO 'public'
AS $$
  SELECT regexp_replace(btrim(regexp_replace(COALESCE(p, ''), '\s+', ' ', 'g')), '^[,\s]+|[,\s]+$', '', 'g')
$$;

CREATE OR REPLACE FUNCTION public.shop_address_line(
  p_line1 text, p_area text, p_landmark text, p_city text, p_pin text)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path TO 'public'
AS $$
  SELECT array_to_string(ARRAY(
    SELECT x FROM unnest(ARRAY[
      public.shop_address_tidy(p_line1),
      public.shop_address_tidy(p_area),
      public.shop_address_tidy(p_landmark),
      array_to_string(ARRAY(
        SELECT y FROM unnest(ARRAY[public.shop_address_tidy(p_city),
                                   regexp_replace(COALESCE(p_pin, ''), '^\s+|\s+$', '', 'g')]) WITH ORDINALITY AS u(y, i)
         WHERE y <> '' ORDER BY i), ' - ')
    ]) WITH ORDINALITY AS t(x, n)
    WHERE x <> '' ORDER BY n), ', ')
$$;

COMMENT ON FUNCTION public.shop_address_line(text, text, text, text, text) IS
  'The printed one-line shop address from its parts. Must match joinAddress in src/lib/setupFlow.js.';

-- ── 3. the trigger that keeps them in step ──────────────────────────────────

CREATE OR REPLACE FUNCTION public.business_profile_address_parts()
RETURNS trigger
LANGUAGE plpgsql
VOLATILE
SECURITY INVOKER
SET search_path TO 'public'
AS $$
DECLARE
  v_parts_changed boolean;
  v_line          text;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    RETURN NEW;
  END IF;

  -- Stored tidy, and an empty part is no part.
  NEW.address_line1    := NULLIF(public.shop_address_tidy(NEW.address_line1), '');
  NEW.address_area     := NULLIF(public.shop_address_tidy(NEW.address_area), '');
  NEW.address_landmark := NULLIF(public.shop_address_tidy(NEW.address_landmark), '');
  NEW.address_city     := NULLIF(public.shop_address_tidy(NEW.address_city), '');
  NEW.address_pin      := NULLIF(regexp_replace(COALESCE(NEW.address_pin, ''), '\s', '', 'g'), '');

  IF TG_OP = 'INSERT' THEN
    v_parts_changed := num_nonnulls(NEW.address_line1, NEW.address_area, NEW.address_landmark,
                                    NEW.address_city, NEW.address_pin) > 0;
  ELSE
    v_parts_changed :=
         NEW.address_line1    IS DISTINCT FROM OLD.address_line1
      OR NEW.address_area     IS DISTINCT FROM OLD.address_area
      OR NEW.address_landmark IS DISTINCT FROM OLD.address_landmark
      OR NEW.address_city     IS DISTINCT FROM OLD.address_city
      OR NEW.address_pin      IS DISTINCT FROM OLD.address_pin;

    -- Rule 2: an older app changed only the line. Keep it, drop the parts.
    IF NOT v_parts_changed AND NEW.address IS DISTINCT FROM OLD.address THEN
      NEW.address_line1    := NULL;
      NEW.address_area     := NULL;
      NEW.address_landmark := NULL;
      NEW.address_city     := NULL;
      NEW.address_pin      := NULL;
      RETURN NEW;
    END IF;
  END IF;

  -- Rule 3: nothing about the address changed.
  IF NOT v_parts_changed THEN
    RETURN NEW;
  END IF;

  -- Every part cleared: the write took the parts away and the line is what
  -- it sent (or what was there).
  IF num_nonnulls(NEW.address_line1, NEW.address_area, NEW.address_landmark,
                  NEW.address_city, NEW.address_pin) = 0 THEN
    RETURN NEW;
  END IF;

  -- Rule 1: the parts decide the line. Checked here as well as on screen, so
  -- no client can print half an address. Words a person can act on.
  IF NEW.address_line1 IS NULL THEN
    RAISE EXCEPTION 'Enter the building or shop number and street.' USING ERRCODE = '23514';
  END IF;
  IF NEW.address_area IS NULL THEN
    RAISE EXCEPTION 'Enter the area or locality.' USING ERRCODE = '23514';
  END IF;
  IF NEW.address_city IS NULL THEN
    RAISE EXCEPTION 'Add the city. It prints on every bill.' USING ERRCODE = '23514';
  END IF;
  IF NEW.address_pin IS NULL THEN
    RAISE EXCEPTION 'Enter the 6-digit PIN code.' USING ERRCODE = '23514';
  END IF;
  IF NEW.address_pin !~ '^[0-9]+$' THEN
    RAISE EXCEPTION 'PIN code can have numbers only.' USING ERRCODE = '23514';
  END IF;
  IF length(NEW.address_pin) <> 6 THEN
    RAISE EXCEPTION 'PIN code must be 6 digits. This has %.', length(NEW.address_pin) USING ERRCODE = '23514';
  END IF;

  v_line := public.shop_address_line(NEW.address_line1, NEW.address_area, NEW.address_landmark,
                                     NEW.address_city, NEW.address_pin);
  IF length(v_line) > 500 THEN
    RAISE EXCEPTION 'The address is too long to print. Keep it under 500 characters in all.' USING ERRCODE = '23514';
  END IF;
  NEW.address := v_line;
  RETURN NEW;
END
$$;

COMMENT ON FUNCTION public.business_profile_address_parts() IS
  'Keeps business_profile.address equal to the joined address_* parts. Parts written: '
  'checked and the line derived. Only the line written (an older app): line kept, parts '
  'cleared. Stands aside during a restore.';

DROP TRIGGER IF EXISTS trg_business_profile_address_parts ON public.business_profile;
CREATE TRIGGER trg_business_profile_address_parts
  BEFORE INSERT OR UPDATE ON public.business_profile
  FOR EACH ROW EXECUTE FUNCTION public.business_profile_address_parts();

-- ── 4. the save the Settings screens call ───────────────────────────────────
--
-- One call for the address card: the five parts and the state. Returns the
-- saved row. SECURITY INVOKER, so the table's own policy is what allows it;
-- the check up front only turns that policy's silent "zero rows" into words.

CREATE OR REPLACE FUNCTION public.set_shop_address(
  p_line1      text,
  p_area       text,
  p_landmark   text,
  p_city       text,
  p_pin        text,
  p_state      text,
  p_state_code text)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY INVOKER
SET search_path TO 'public'
AS $$
DECLARE
  v_tenant uuid;
  v_code   text := NULLIF(btrim(COALESCE(p_state_code, '')), '');
  v_state  text := NULLIF(btrim(COALESCE(p_state, '')), '');
  v_row    public.business_profile;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Sign in to change the shop address.' USING ERRCODE = '42501';
  END IF;
  v_tenant := public.current_tenant_id();
  IF v_tenant IS NULL THEN
    RAISE EXCEPTION 'This login is not linked to a shop.' USING ERRCODE = '42501';
  END IF;
  IF NOT public.is_tenant_admin() THEN
    RAISE EXCEPTION 'Only the shop owner can change business details.' USING ERRCODE = '42501';
  END IF;
  IF v_state IS NULL THEN
    RAISE EXCEPTION 'Choose the state. It decides CGST and SGST, or IGST.' USING ERRCODE = '23514';
  END IF;
  IF v_code IS NOT NULL AND v_code !~ '^[0-9]{2}$' THEN
    RAISE EXCEPTION 'The state code must be two digits.' USING ERRCODE = '23514';
  END IF;
  IF length(v_state) > 60 THEN
    RAISE EXCEPTION 'The state name is too long.' USING ERRCODE = '23514';
  END IF;

  -- The parts may not be blanked through here: the trigger's checks run
  -- because at least the street is required.
  IF NULLIF(public.shop_address_tidy(p_line1), '') IS NULL THEN
    RAISE EXCEPTION 'Enter the building or shop number and street.' USING ERRCODE = '23514';
  END IF;

  UPDATE public.business_profile
     SET address_line1    = p_line1,
         address_area     = p_area,
         address_landmark = p_landmark,
         address_city     = p_city,
         address_pin      = p_pin,
         state            = v_state,
         state_code       = v_code
   WHERE tenant_id = v_tenant
  RETURNING * INTO v_row;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'This shop has no business details yet. Finish first-time setup, then try again.' USING ERRCODE = 'P0002';
  END IF;

  RETURN to_jsonb(v_row);
END
$$;

COMMENT ON FUNCTION public.set_shop_address(text, text, text, text, text, text, text) IS
  'Saves the shop address parts and state for the caller''s shop (owner only, as the '
  'table policy). The printed line is derived by the trigger. Refusals are in words.';

REVOKE ALL ON FUNCTION public.set_shop_address(text, text, text, text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_shop_address(text, text, text, text, text, text, text) TO authenticated, service_role;

-- Pure helpers, no data: callable, but not by anon.
REVOKE ALL ON FUNCTION public.shop_address_tidy(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.shop_address_line(text, text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.shop_address_tidy(text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.shop_address_line(text, text, text, text, text) TO authenticated, service_role;
