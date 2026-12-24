-- Undo of 20270268_till_unregister.sql. Refuses once a till was removed: its
-- mark is what keeps its bill numbers from being given out again.
BEGIN;
DO $chk$
BEGIN
  IF EXISTS (SELECT 1 FROM public._shop_devices WHERE kind = 'REMOVED') THEN
    RAISE EXCEPTION 'a till was removed already: the mark has to stay';
  END IF;
END
$chk$;
DROP FUNCTION public.till_unregister(uuid);
ALTER TABLE public._shop_devices
  DROP CONSTRAINT _shop_devices_removed_check,
  DROP CONSTRAINT _shop_devices_kind_check,
  ADD CONSTRAINT _shop_devices_kind_check CHECK (kind IN ('DESKTOP', 'PHONE')),
  DROP COLUMN removed_at,
  DROP COLUMN removed_by;
COMMIT;
NOTIFY pgrst, 'reload schema';
