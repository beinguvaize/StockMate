-- ==============================================================
-- Undo 20270203_record_recompute_client_outstanding
-- ==============================================================
-- The recorded function (uuid, text) was written back byte for byte as it
-- already ran, so there is nothing to undo for it on any database.
-- The only real change was on DEV: the stray trigger-form overload
-- recompute_client_outstanding() was dropped. This puts it back exactly as
-- DEV had it (body md5 459aa772eb4a3ea8065ffbcfb33e9890, plpgsql, VOLATILE,
-- invoker, no settings, owner postgres, EXECUTE for postgres + service_role).
-- Production never had it: do NOT run this on production.
-- Writes no data. Run only with the owner's yes.

DO $undo$
BEGIN
  IF to_regprocedure('public.recompute_client_outstanding()') IS NOT NULL THEN
    RAISE EXCEPTION 'recompute_client_outstanding() already exists; nothing changed';
  END IF;
END $undo$;

CREATE FUNCTION public.recompute_client_outstanding()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
DECLARE
  v_client_id TEXT;
  v_balance NUMERIC;
BEGIN
  v_client_id := COALESCE(NEW.client_id, OLD.client_id);
  IF v_client_id IS NULL THEN RETURN NEW; END IF;

  SELECT COALESCE(SUM(GREATEST(0, grand_total - COALESCE(paid_amount, 0))), 0)
  INTO v_balance
  FROM invoices
  WHERE client_id = v_client_id;

  UPDATE clients SET outstanding_balance = v_balance WHERE id = v_client_id;
  RETURN NEW;
END;
$function$;

ALTER FUNCTION public.recompute_client_outstanding() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.recompute_client_outstanding() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.recompute_client_outstanding() TO service_role;

DO $check$
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.recompute_client_outstanding()'))
     <> '459aa772eb4a3ea8065ffbcfb33e9890' THEN
    RAISE EXCEPTION 'undo: body differs from the one dropped';
  END IF;
END $check$;

NOTIFY pgrst, 'reload schema';
