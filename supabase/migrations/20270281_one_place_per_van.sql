-- ============================================================================
-- One stock place per van
-- ============================================================================
--
-- A van gets its stock place (inventory_locations, type VEHICLE) when the van is made. A van without
-- one gets it from the first load or trip: that one looks, sees none and makes it. Two at the same
-- moment (two tabs, a phone and a tab) both saw none and made two, and the van's stock was split.
--
-- From now on a van that has a live place cannot get a second one. Whoever makes a place holds the van
-- first, so the second waits for the first, looks again and is refused: SQLSTATE 23505, hint
-- VAN_PLACE_EXISTS, "This van already has its stock place. Try again." Nothing of the refused call is
-- written. Trying again reads the first one's place. A place brought back from deleted, or given to
-- another van, is held to the same rule.
--
-- A trigger and not a unique index: it stands aside while a backup is put back (public.is_restoring),
-- so a file that holds two places still restores exactly. Two places already there stay and can be
-- edited; nothing is merged or moved.
--
-- Who makes places: the trigger on vehicles (a new van, which has none yet), dispatch_vehicle_route,
-- Load Van on the web and the phone. process_sale makes only a WAREHOUSE place, which this rule leaves
-- alone. No existing function changes. Run twice, the second run changes nothing.
--
-- Undo: DROP TRIGGER trg_one_place_per_van ON public.inventory_locations;
--       DROP FUNCTION public._one_place_per_van();
-- Test: supabase/tests/one_place_per_van_local.sh
-- ============================================================================

SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public._one_place_per_van()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $f$
BEGIN
  IF public.is_restoring() THEN RETURN NEW; END IF;
  -- An edit of a place that already was this van's: nothing new.
  IF TG_OP = 'UPDATE' AND OLD.type = 'VEHICLE' AND OLD.deleted_at IS NULL
     AND (OLD.tenant_id, OLD.reference_id) IS NOT DISTINCT FROM (NEW.tenant_id, NEW.reference_id) THEN
    RETURN NEW;
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('van-place:' || NEW.tenant_id || ':' || NEW.reference_id, 0));
  IF EXISTS (SELECT 1 FROM public.inventory_locations l
              WHERE l.tenant_id = NEW.tenant_id AND l.type = 'VEHICLE' AND l.reference_id = NEW.reference_id
                AND l.deleted_at IS NULL AND l.id <> NEW.id) THEN
    RAISE EXCEPTION 'This van already has its stock place. Try again.'
      USING ERRCODE = 'unique_violation', HINT = 'VAN_PLACE_EXISTS';
  END IF;
  RETURN NEW;
END $f$;
REVOKE ALL ON FUNCTION public._one_place_per_van() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_one_place_per_van ON public.inventory_locations;
CREATE TRIGGER trg_one_place_per_van
  BEFORE INSERT OR UPDATE OF type, reference_id, tenant_id, deleted_at ON public.inventory_locations
  FOR EACH ROW WHEN (NEW.type = 'VEHICLE' AND NEW.reference_id IS NOT NULL AND NEW.deleted_at IS NULL)
  EXECUTE FUNCTION public._one_place_per_van();
