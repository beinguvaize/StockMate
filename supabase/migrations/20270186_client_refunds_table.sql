-- ============================================================================
-- Cash return and refund, part 1 of 4: the refund record
-- ============================================================================
--
-- Approved plan: "Cash return and refund" (13 Dec 2026), shape (a).
--
-- One row = money paid back to a customer, in Cash, UPI or Bank:
--   * source RETURN : paid back while making a return ("Pay back now"), or the
--                     automatic full refund of a walk-in return. id is
--                     'RFD-' || <return id>, so the return's own replay guard
--                     covers it.
--   * source CREDIT : "Pay back credit" later, from the customer's page.
-- client_id NULL = walk-in. return_id has no foreign key on purpose: a return
-- is hard-deleted when it is undone (reverse_sales_return), and the refund
-- must be deleted first anyway (20270189).
--
-- Written ONLY through functions (20270188, 20270189): no client may insert,
-- update or delete; shop members may read. A refund is never edited, only
-- soft-deleted by the owner (delete_client_refund) and recorded again.
--
-- Every column except id and tenant_id is nullable, so a shop restore of a
-- file from a later version never fails on a missing value.
--
-- RESTORE AND OLDER BACKUPS
-- shop_backup_tables() finds every table with a tenant_id, so this table is
-- in every backup from now on with no list to edit. Until now _restore_from
-- refused ANY file lacking a shop table, which would make every backup taken
-- before today unrestorable. Instead a small list of tables that older files
-- may lack (_restore_optional_tables) is allowed to be missing when THIS shop
-- holds no rows in it, so nothing is erased. A shop that has recorded a
-- refund since the backup is still refused (the refund would be wiped), with
-- the same RESTORE_REFUSED words. backup_status uses the same rule, so its
-- "restorable" verdict stays exactly restore's own.
--
-- Not published to realtime; not on the phone's delta-sync list (the phone
-- reads refunds online, the balance arrives on the synced clients row).
-- ============================================================================

CREATE TABLE public.client_refunds (
  id          text        PRIMARY KEY,
  tenant_id   uuid        NOT NULL REFERENCES public.tenants(id),
  client_id   text        NULL REFERENCES public.clients(id),
  return_id   text        NULL,
  amount      numeric     NULL CHECK (amount > 0),
  method      text        NULL CHECK (method IN ('CASH', 'UPI', 'BANK')),
  account_id  text        NULL,
  date        date        NULL,
  notes       text        NULL,
  recorded_by text        NULL,
  source      text        NULL CHECK (source IN ('RETURN', 'CREDIT')),
  device_id   uuid        NULL,
  created_at  timestamptz NULL DEFAULT now(),
  updated_at  timestamptz NULL DEFAULT now(),
  deleted_at  timestamptz NULL
);

COMMENT ON TABLE public.client_refunds IS
  'Money paid back to a customer (Cash/UPI/Bank). Written only by process_sales_return, '
  'refund_client_credit and delete_client_refund. client_id NULL = walk-in.';

CREATE INDEX client_refunds_tenant_client_idx  ON public.client_refunds (tenant_id, client_id);
CREATE INDEX client_refunds_tenant_return_idx  ON public.client_refunds (tenant_id, return_id);
CREATE INDEX client_refunds_tenant_updated_idx ON public.client_refunds (tenant_id, updated_at);

ALTER TABLE public.client_refunds ENABLE ROW LEVEL SECURITY;
CREATE POLICY tenant_select ON public.client_refunds FOR SELECT TO authenticated
  USING ((tenant_id = (SELECT public.current_tenant_id())) OR (SELECT public.is_global_admin()));

REVOKE ALL ON public.client_refunds FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.client_refunds TO authenticated;
GRANT ALL ON public.client_refunds TO service_role;

CREATE TRIGGER trg_set_updated_at BEFORE UPDATE ON public.client_refunds
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
-- which device recorded it (same as client_payments; guarded for restore)
CREATE TRIGGER trg_client_refunds_device_id BEFORE INSERT ON public.client_refunds
  FOR EACH ROW EXECUTE FUNCTION public.tg_entry_device_id();

-- ── restore: tables an older backup may lack ────────────────────────────────

CREATE FUNCTION public._restore_optional_tables()
 RETURNS text[]
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'public'
AS $function$
  -- Shop tables added after backups already existed. A file without one of
  -- these restores only if this shop holds no rows in it (nothing to erase).
  -- client_refunds: 20270186.
  SELECT ARRAY['client_refunds']::text[]
$function$;

CREATE FUNCTION public._restore_table_has_rows(p_table text, p_tenant_id uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v boolean;
BEGIN
  -- Only the listed tables (a fixed list, so the name is safe to format in).
  IF NOT (p_table = ANY (public._restore_optional_tables())) THEN
    RAISE EXCEPTION '_restore_table_has_rows: % is not an optional restore table', p_table;
  END IF;
  EXECUTE format('SELECT EXISTS (SELECT 1 FROM public.%I WHERE tenant_id::text = $1)', p_table)
     INTO v USING p_tenant_id::text;
  RETURN v;
END
$function$;

REVOKE ALL ON FUNCTION public._restore_optional_tables() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._restore_table_has_rows(text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._restore_optional_tables() TO service_role;
GRANT EXECUTE ON FUNCTION public._restore_table_has_rows(text, uuid) TO service_role;

-- _restore_from: a listed table may be missing from the file when this shop
-- has no rows in it. Patched by anchor; aborts unless the body is one known.
DO $patch$
DECLARE
  v_sig text := 'public._restore_from(uuid,uuid,text)';
  v_def text;
  v_old text := E'     AND NOT EXISTS (SELECT 1 FROM _chunks c WHERE c.table_name = t.table_name);';
  v_new text := E'     AND NOT EXISTS (SELECT 1 FROM _chunks c WHERE c.table_name = t.table_name)\n'
             || E'     -- client_refunds (20270186): a table older files may lack is only\n'
             || E'     -- missing if this shop holds rows in it that the restore would erase.\n'
             || E'     AND NOT CASE WHEN t.table_name = ANY (public._restore_optional_tables())\n'
             || E'                  THEN NOT public._restore_table_has_rows(t.table_name, p_tenant_id)\n'
             || E'                  ELSE false END;';
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure)
     NOT IN ('d320e532575b9158b4161062ad688031',   -- repo text (20261022)
             '6f478ea68328c2efa4361fe0d1a591c5')   -- same logic, comments stripped (dev)
  THEN
    RAISE EXCEPTION '_restore_from is not a body this was written against; re-anchor 20270186';
  END IF;
  v_def := pg_get_functiondef(v_sig::regprocedure);
  IF (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION '_restore_from anchor not found exactly once';
  END IF;
  EXECUTE replace(v_def, v_old, v_new);
END $patch$;

-- backup_status: the same rule, so "restorable" stays restore's own verdict.
DO $patch$
DECLARE
  v_sig text := 'public.backup_status(uuid,text[],integer)';
  v_def text;
  v_old text := E'  v_need := public._restore_needs_tables();';
  v_new text := E'  v_need := public._restore_needs_tables();\n'
             || E'  -- client_refunds (20270186): as _restore_from, a table older files may\n'
             || E'  -- lack is needed only when this shop holds rows in it.\n'
             || E'  v_need := ARRAY(SELECT x FROM unnest(v_need) x\n'
             || E'                   WHERE CASE WHEN x = ANY (public._restore_optional_tables())\n'
             || E'                              THEN public._restore_table_has_rows(x, p_tenant_id)\n'
             || E'                              ELSE true END\n'
             || E'                   ORDER BY x);';
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) <> '255d5f11531d1fbd288afc7aaa9be95f' THEN
    RAISE EXCEPTION 'backup_status is not the 20261203 body; re-anchor 20270186';
  END IF;
  v_def := pg_get_functiondef(v_sig::regprocedure);
  IF (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION 'backup_status anchor not found exactly once';
  END IF;
  EXECUTE replace(v_def, v_old, v_new);
END $patch$;

DO $chk$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.shop_backup_tables() WHERE table_name = 'client_refunds' AND mode = 'RESTORE') THEN
    RAISE EXCEPTION 'client_refunds is not in the shop backup';
  END IF;
  IF has_table_privilege('anon', 'public.client_refunds', 'SELECT')
     OR has_table_privilege('authenticated', 'public.client_refunds', 'INSERT')
     OR has_table_privilege('authenticated', 'public.client_refunds', 'UPDATE')
     OR has_table_privilege('authenticated', 'public.client_refunds', 'DELETE') THEN
    RAISE EXCEPTION 'client_refunds: a client may write it, or anon may read it';
  END IF;
  IF (SELECT position('_restore_optional_tables' in prosrc) FROM pg_proc
       WHERE oid = 'public._restore_from(uuid,uuid,text)'::regprocedure) = 0 THEN
    RAISE EXCEPTION '_restore_from was not patched';
  END IF;
END $chk$;
