-- Take a PC out of the shop: till_unregister
-- ============================================================================
--
-- DRAFT. Not applied anywhere. It is applied only when the owner says so.
--
-- Why: an owner who links a new PC to the wrong shop cannot undo it today.
-- Nothing on the server ends a till's registration.
--
-- WHAT IT DOES
--   till_unregister(p_device_id): the shop's OWNER, signed in within the last
--   10 minutes (or with a second factor, the same rule as till_key_fetch),
--   takes a till out of the shop. Only one that never did anything: it is
--   refused if the server has seen any bill, shift, refused entry or payment
--   of it, resolved ones included. Its spare key is revoked.
--
-- BILL NUMBERS NEVER REPEAT AFTER A REMOVAL
--   The row in _shop_devices is never deleted, only marked. register_device
--   gives out "highest prefix of the shop + 1" over all rows, so a removed
--   C2 is never given to another PC, and the same PC linked again is a new
--   device with a new prefix.
--
-- HOW THE MARK WORKS
--   The till's kind becomes 'REMOVED' (removed_at, removed_by say when and by
--   whom). Every place that takes something from a till asks for
--   kind = 'DESKTOP' already, so a removed one is refused there without a
--   change to these functions:
--     till_process_sale, till_shift_open   TILL_DEVICE_UNKNOWN
--     till_key_deposit                     device_unknown
--     register_device, till_register       DEVICE_INVALID (never revived)
--     till_status                          device.kind = 'REMOVED'
--   So process_sale and the others stay byte for byte as they are.
--   till_key_fetch gives out only keys that are not revoked, and the removal
--   revokes them: not_found.
--
-- TWO FUNCTIONS ARE CHANGED, by one condition each: request_device_id and
--   tg_entry_device_id (20270121). They write on a bill or a payment from
--   which device it came. A removed one is no longer named: the entry is saved
--   as before, with that column empty. (So a bill made on it is not put on the
--   list of bills made on an expired pass, 20270124, either.)
--
-- WHAT IT DOES NOT END
--   The sign-in on that PC belongs to a person, not to the PC. It keeps that
--   person's own rights in this shop (reading the lists, adding a customer,
--   a void or a return, which are never asked from which till they come)
--   until the PC signs out. The till does that as part of its removal; if the
--   PC is not trusted, the person's password is changed as well.
--
-- ANSWERS
--   {ok: true, removed: true, duplicate, device_id, prefix, removed_at}
--     Asked again it gives the same answer with duplicate = true, to anybody
--     of the shop and without a fresh sign-in: a till that lost the first
--     answer has to be able to find out.
--   {ok: false, reason, registered}
--     registered = true is a definite "nothing was changed".
--     not_owner, reauth_required, has_entries, not_a_till, device_unknown
--     (the last with registered = false: not a device of this shop).
--
-- IN THE SAME MOMENT
--   A bill, a shift or a key of the same till that is being saved while it is
--   taken out: whichever comes first holds the till's row, the other one waits.
--   The removal then finds the entry (has_entries; a key it revokes), or the
--   entry finds no till and is refused with TILL_DEVICE_UNKNOWN. That is the
--   trigger trg_till_still_in_shop on till_sales, till_shift_sessions and
--   _till_key_escrow. (till_key_deposit then ends in an error instead of its
--   answer device_unknown.) A shop restore writes none of the three tables, so
--   the trigger needs no exception for it; checked below.
--
-- FOR WHOEVER OPERATES THIS
--   Once a till was removed, the undo refuses, and that is right. To switch the
--   feature off then: leave this migration in and
--     REVOKE EXECUTE ON FUNCTION public.till_unregister(uuid) FROM authenticated;
--   Never delete a row with kind = 'REMOVED': its prefix would be given out
--   again and two PCs would print the same bill numbers.
--
-- Undo: supabase/tests/till_unregister_undo.sql (refuses once a till was removed).

DO $chk$
BEGIN
  IF to_regclass('public._shop_devices') IS NULL OR to_regclass('public._till_key_escrow') IS NULL
     OR to_regclass('public.till_shift_sessions') IS NULL OR to_regprocedure('public._escrow_owner_tenant()') IS NULL THEN
    RAISE EXCEPTION '20270120, 20270123, 20270184 and 20270185 must be applied first';
  END IF;
  IF to_regprocedure('public.till_unregister(uuid)') IS NOT NULL THEN
    RAISE EXCEPTION 'till_unregister already exists: this migration has run';
  END IF;
  IF (SELECT count(*) FROM information_schema.columns WHERE table_schema = 'public' AND column_name = 'device_id'
         AND table_name IN ('sales', 'client_payments', 'client_refunds')) <> 3 THEN
    RAISE EXCEPTION '20270121 and 20270186 (device_id on sales, payments and refunds) must be applied first';
  END IF;
  -- the mark only works while each of these asks for the kind
  IF EXISTS (SELECT 1 FROM unnest(ARRAY['till_process_sale(jsonb)', 'till_shift_open(jsonb)',
                                        'till_key_deposit(uuid,text,integer,text)']) f
              WHERE to_regprocedure('public.' || f) IS NULL
                 OR pg_get_functiondef(to_regprocedure('public.' || f)) !~ 'kind = ''DESKTOP''')
     OR pg_get_functiondef('public.register_device(uuid,text,text)'::regprocedure) !~ 'v_row\.kind <> v_kind' THEN
    RAISE EXCEPTION 'a function no longer checks the kind of the device: a removed till would still be let in';
  END IF;
  -- the spare key of a removed till is only out of reach while this reads unrevoked keys
  IF to_regprocedure('public.till_key_fetch(uuid)') IS NULL
     OR pg_get_functiondef(to_regprocedure('public.till_key_fetch(uuid)')) !~ 'device_id = p_device_id AND revoked_at IS NULL' THEN
    RAISE EXCEPTION 'till_key_fetch no longer leaves out revoked keys: the key of a removed till would still be given out';
  END IF;
  -- the two functions replaced below, as they are on production (24 Dec 2026)
  IF (SELECT count(*) FROM (VALUES ('request_device_id(uuid)', '5ba817bdd24ea6a87aff1c611fc03912'),
                                   ('tg_entry_device_id()', '2d41293f16a6e7a0fb4800dc449b7eb8')) AS v(f, body)
       WHERE md5((SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure('public.' || v.f))) = v.body) <> 2 THEN
    RAISE EXCEPTION 'request_device_id or tg_entry_device_id is not the body this was written against: re-read it before applying';
  END IF;
  IF EXISTS (SELECT 1 FROM public.shop_backup_tables() WHERE table_name IN ('till_sales', 'till_shift_sessions', '_till_key_escrow')) THEN
    RAISE EXCEPTION 'a shop restore writes a table of the till: the trigger below would need an exception for it';
  END IF;
END
$chk$;

ALTER TABLE public._shop_devices
  ADD COLUMN removed_at timestamptz,
  ADD COLUMN removed_by text,
  DROP CONSTRAINT _shop_devices_kind_check,
  ADD CONSTRAINT _shop_devices_kind_check CHECK (kind IN ('DESKTOP', 'PHONE', 'REMOVED')),
  ADD CONSTRAINT _shop_devices_removed_check CHECK ((kind = 'REMOVED') = (removed_at IS NOT NULL));

CREATE FUNCTION public.till_unregister(p_device_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant uuid := public.current_tenant_id();
  v_claims jsonb := NULLIF(current_setting('request.jwt.claims', true), '')::jsonb;
  v_row    public._shop_devices;
  v_last   bigint;
  v_no     text;
BEGIN
  IF v_tenant IS NULL OR auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege';
  END IF;
  -- the lock of register_device: never both at once in one shop
  PERFORM pg_advisory_xact_lock(hashtextextended('shop_devices:' || v_tenant::text, 0));
  SELECT * INTO v_row FROM public._shop_devices WHERE tenant_id = v_tenant AND device_id = p_device_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'device_unknown', 'registered', false, 'server_time', now());
  END IF;
  IF v_row.kind = 'REMOVED' THEN
    RETURN jsonb_build_object('ok', true, 'removed', true, 'duplicate', true, 'device_id', v_row.device_id,
                              'prefix', v_row.prefix, 'removed_at', v_row.removed_at, 'server_time', now());
  END IF;

  SELECT max((e ->> 'timestamp')::bigint) INTO v_last
    FROM jsonb_array_elements(CASE WHEN jsonb_typeof(v_claims -> 'amr') = 'array' THEN v_claims -> 'amr' ELSE '[]'::jsonb END) e
   WHERE e ->> 'timestamp' ~ '^[0-9]{1,12}$';
  v_no := CASE
    WHEN public._escrow_owner_tenant() IS DISTINCT FROM v_tenant THEN 'not_owner'
    WHEN v_row.kind <> 'DESKTOP' THEN 'not_a_till'
    WHEN COALESCE(v_claims ->> 'aal', '') <> 'aal2'
         AND (v_last IS NULL OR v_last < extract(epoch FROM now()) - 600) THEN 'reauth_required'
    WHEN EXISTS (SELECT 1 FROM public.till_sales WHERE tenant_id = v_tenant AND device_id = p_device_id)
      OR EXISTS (SELECT 1 FROM public.till_shift_sessions WHERE tenant_id = v_tenant AND device_id = p_device_id)
      -- a refused shift is kept without the till's own column: it stands in what was sent
      OR EXISTS (SELECT 1 FROM public.till_bill_exceptions
                  WHERE tenant_id = v_tenant AND (device_id = p_device_id OR lower(payload ->> 'device_id') = p_device_id::text))
      -- any bill number of its series, however it came
      OR EXISTS (SELECT 1 FROM public.invoice_counters
                  WHERE tenant_id = v_tenant AND series = 'BILL:' || v_row.prefix AND last_number > 0)
      OR EXISTS (SELECT 1 FROM public.sales WHERE tenant_id = v_tenant AND device_id = p_device_id)
      OR EXISTS (SELECT 1 FROM public.client_payments WHERE tenant_id = v_tenant AND device_id = p_device_id)
      OR EXISTS (SELECT 1 FROM public.client_refunds WHERE tenant_id = v_tenant AND device_id = p_device_id)
      THEN 'has_entries'
  END;
  IF v_no IS NOT NULL THEN
    PERFORM public._till_key_log(v_tenant, p_device_id, 'unregister', NULL, v_no);
    RETURN jsonb_build_object('ok', false, 'reason', v_no, 'registered', true, 'server_time', now());
  END IF;

  UPDATE public._shop_devices SET kind = 'REMOVED', removed_at = now(), removed_by = (auth.uid())::text
   WHERE tenant_id = v_tenant AND device_id = p_device_id
   RETURNING * INTO v_row;
  UPDATE public._till_key_escrow SET revoked_at = now(), revoked_by = (auth.uid())::text
   WHERE tenant_id = v_tenant AND device_id = p_device_id AND revoked_at IS NULL;
  PERFORM public._till_key_log(v_tenant, p_device_id, 'unregister', NULL, 'ok');
  RETURN jsonb_build_object('ok', true, 'removed', true, 'duplicate', false, 'device_id', v_row.device_id,
                            'prefix', v_row.prefix, 'removed_at', v_row.removed_at, 'server_time', now());
END
$function$;
REVOKE ALL ON FUNCTION public.till_unregister(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.till_unregister(uuid) TO authenticated, service_role;

-- What a removal (FOR UPDATE) and an entry of the same till wait on: its row.
CREATE FUNCTION public.tg_till_still_in_shop()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  PERFORM 1 FROM public._shop_devices
   WHERE tenant_id = NEW.tenant_id AND device_id = NEW.device_id AND kind = 'DESKTOP' FOR KEY SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'TILL_DEVICE_UNKNOWN: this till is not registered to this shop' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.tg_till_still_in_shop() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER trg_till_still_in_shop BEFORE INSERT ON public.till_sales
  FOR EACH ROW EXECUTE FUNCTION public.tg_till_still_in_shop();
CREATE TRIGGER trg_till_still_in_shop BEFORE INSERT ON public.till_shift_sessions
  FOR EACH ROW EXECUTE FUNCTION public.tg_till_still_in_shop();
CREATE TRIGGER trg_till_still_in_shop BEFORE INSERT ON public._till_key_escrow
  FOR EACH ROW EXECUTE FUNCTION public.tg_till_still_in_shop();

-- The bodies of 20270121 with one condition more each. CREATE OR REPLACE keeps
-- the grants (nobody may call them) and the triggers.
CREATE OR REPLACE FUNCTION public.request_device_id(p_tenant_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_raw text := NULLIF(current_setting('request.headers', true), '');
  v_id  text;
BEGIN
  IF v_raw IS NULL OR p_tenant_id IS NULL THEN RETURN NULL; END IF;
  -- Never raises: request.headers that is not a JSON object means "no device".
  BEGIN
    v_id := lower(v_raw::jsonb ->> 'x-bookledger-device');
  EXCEPTION WHEN OTHERS THEN
    RETURN NULL;
  END;
  IF v_id IS NULL OR v_id !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    RETURN NULL;
  END IF;
  RETURN (SELECT d.device_id FROM public._shop_devices d
           WHERE d.tenant_id = p_tenant_id AND d.device_id = v_id::uuid AND d.kind <> 'REMOVED');
END
$function$;

CREATE OR REPLACE FUNCTION public.tg_entry_device_id()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF public.is_restoring() THEN RETURN NEW; END IF;
  -- SECURITY DEFINER and never raising: see the header.
  BEGIN
    IF NEW.device_id IS NULL THEN
      NEW.device_id := public.request_device_id(NEW.tenant_id);
    ELSIF NOT EXISTS (SELECT 1 FROM public._shop_devices
                       WHERE tenant_id = NEW.tenant_id AND device_id = NEW.device_id AND kind <> 'REMOVED') THEN
      -- a client that writes the column itself may only name its shop's devices
      NEW.device_id := NULL;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'tg_entry_device_id: % % saved without a device (% %)', TG_TABLE_NAME, NEW.id, SQLSTATE, SQLERRM;
    NEW.device_id := NULL;
  END;
  RETURN NEW;
END
$function$;

NOTIFY pgrst, 'reload schema';
