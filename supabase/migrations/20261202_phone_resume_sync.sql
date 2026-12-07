-- Phone resume sync: the 18-table offline cache fetches only what changed
-- ============================================================================
--
-- STATUS (30 Nov 2026): already applied on production and dev. Checked from
-- the catalog: the function bodies of phone_sync_probe and sync_record_delete on both
-- equal this repo's 20261202 file byte for byte; the triggers, indexes and
-- _sync_tombstones exist. Committed here as the record; do not re-run.
--
-- Coming back to the app ran pullSync: 18 full downloads (products, clients,
-- suppliers, invoices, business_profile, sales, expenses, purchases, day_book,
-- client_payments, employees, inventory_locations, inventory_balances,
-- product_batches, vehicles, route_stops, purchase_returns, users) on every
-- resume of every phone. It now asks phone_sync_probe once for all of them and
-- fetches only the tables that moved, only their changed rows.
--
-- Needs, on top of 20261201_phone_delta_sync.sql:
--
-- 1. updated_at follows every UPDATE on the nine of the 18 that had the column
--    but no trigger on dev: business_profile, client_payments,
--    inventory_locations, invoices, purchase_returns, route_stops, suppliers,
--    users, vehicles. UPDATE-only (the existing set_updated_at()); restore
--    never UPDATEs shop rows, so no app.restoring guard is needed there.
--    Checked on dev: no trigger on these tables compares whole rows or reads
--    updated_at, so stamping it changes no other trigger's behaviour.
-- 2. A hard DELETE leaves no row to carry an updated_at. Eight of the 18 have
--    no soft-delete trigger and are hard-deleted by some path (pay-run delete,
--    stop removal, balance clean-up, login removal): business_profile,
--    client_payments, day_book, inventory_balances, product_batches,
--    purchase_returns, route_stops, users. An AFTER DELETE trigger records the
--    id in _sync_tombstones; the probe hands the ids back so the phone drops
--    them. The trigger stands aside under app.restoring (a restore is seen
--    through restore_jobs and reloads everything), as the restore guard
--    check requires of every INSERT/DELETE trigger on a shop table. The
--    leading underscore keeps the tombstones out of shop backups. They are
--    kept 14 days; a phone away longer reloads in full (the daily reconcile
--    is forced after 36 h).
-- 3. (tenant_id, updated_at) indexes for the new tables.
-- 4. phone_sync_probe keeps its signature (uuid, jsonb), so no overload is
--    created and older phones keep working. It now accepts any of the 18
--    tables, and a key may name its table explicitly so one table can be
--    asked twice with two watermarks (the phone's list and its offline cache):
--      {"sales": "<ts>"}                          as before
--      {"m.sales": {"t": "sales", "s": "<ts>"}}   new
--    Hard-delete tables also answer "d": [[id, deleted_at], ...] since the
--    watermark (at most 500; "dx": true means more, reload in full). The
--    phone drops a row only if what it holds is older than the delete, so a
--    row deleted and written again under the same id survives.

-- ── 1. updated_at ───────────────────────────────────────────────────────────

DO $trg$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['business_profile','client_payments','inventory_locations','invoices',
                           'purchase_returns','route_stops','suppliers','users','vehicles'] LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS trg_set_updated_at ON public.%I', t);
    EXECUTE format('CREATE TRIGGER trg_set_updated_at BEFORE UPDATE ON public.%I '
                   'FOR EACH ROW EXECUTE FUNCTION public.set_updated_at()', t);
  END LOOP;
END $trg$;

-- ── 2. tombstones ───────────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS public._sync_tombstones (
  tenant_id  uuid        NOT NULL,
  tbl        text        NOT NULL,
  row_id     text        NOT NULL,
  deleted_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_sync_tombstones_lookup
  ON public._sync_tombstones (tenant_id, tbl, deleted_at);
CREATE INDEX IF NOT EXISTS idx_sync_tombstones_age
  ON public._sync_tombstones (deleted_at);
ALTER TABLE public._sync_tombstones ENABLE ROW LEVEL SECURITY;
-- No policies: only the SECURITY DEFINER trigger and probe touch it.
REVOKE ALL ON public._sync_tombstones FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.sync_record_delete()
RETURNS trigger
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path TO 'public'
AS $fn$
BEGIN
  -- A restore puts back exactly what was saved; the phone learns of it from
  -- restore_jobs and reloads in full, so its wipe records nothing.
  IF public.is_restoring() THEN RETURN OLD; END IF;
  IF OLD.tenant_id IS NOT NULL THEN
    INSERT INTO public._sync_tombstones (tenant_id, tbl, row_id)
    VALUES (OLD.tenant_id, TG_TABLE_NAME, OLD.id::text);
  END IF;
  -- Occasional sweep, so the table never needs a job of its own.
  IF random() < 0.01 THEN
    DELETE FROM public._sync_tombstones WHERE deleted_at < now() - interval '14 days';
  END IF;
  RETURN OLD;
END
$fn$;

DO $tomb$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['business_profile','client_payments','day_book','inventory_balances',
                           'product_batches','purchase_returns','route_stops','users'] LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS trg_sync_record_delete ON public.%I', t);
    EXECUTE format('CREATE TRIGGER trg_sync_record_delete AFTER DELETE ON public.%I '
                   'FOR EACH ROW EXECUTE FUNCTION public.sync_record_delete()', t);
  END LOOP;
END $tomb$;

-- ── 3. indexes ──────────────────────────────────────────────────────────────

CREATE INDEX IF NOT EXISTS idx_business_profile_tenant_updated    ON public.business_profile    (tenant_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_client_payments_tenant_updated     ON public.client_payments     (tenant_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_inventory_locations_tenant_updated ON public.inventory_locations (tenant_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_inventory_balances_tenant_updated  ON public.inventory_balances  (tenant_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_invoices_tenant_updated            ON public.invoices            (tenant_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_product_batches_tenant_updated     ON public.product_batches     (tenant_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_purchase_returns_tenant_updated    ON public.purchase_returns    (tenant_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_route_stops_tenant_updated         ON public.route_stops         (tenant_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_suppliers_tenant_updated           ON public.suppliers           (tenant_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_users_tenant_updated               ON public.users               (tenant_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_vehicles_tenant_updated            ON public.vehicles            (tenant_id, updated_at);

-- ── 4. the probe ────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.phone_sync_probe(p_tenant_id uuid, p_since jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $fn$
DECLARE
  -- Table names are only ever taken from these lists, never from the caller.
  v_allowed constant text[] := ARRAY[
    'sales','clients','products','expenses','suppliers','invoices','business_profile',
    'purchases','day_book','client_payments','employees','inventory_locations',
    'inventory_balances','product_batches','vehicles','route_stops','purchase_returns','users'];
  v_hard constant text[] := ARRAY[
    'business_profile','client_payments','day_book','inventory_balances',
    'product_batches','purchase_returns','route_stops','users'];
  v_out   jsonb := '{}'::jsonb;
  v_k     text;
  v_v     jsonb;
  v_t     text;
  v_since timestamptz;
  v_c     bigint;
  v_m     timestamptz;
  v_n     bigint;
  v_d     jsonb;
  v_dx    boolean;
  v_ans   jsonb;
BEGIN
  IF p_tenant_id IS NULL
     OR NOT (p_tenant_id = public.current_tenant_id() OR public.is_global_admin()) THEN
    RAISE EXCEPTION 'SYNC_FORBIDDEN: that is not your shop' USING ERRCODE = '42501';
  END IF;
  p_since := COALESCE(p_since, '{}'::jsonb);

  FOR v_k, v_v IN SELECT key, value FROM jsonb_each(p_since) LOOP
    CONTINUE WHEN v_k = '_signals';
    IF jsonb_typeof(v_v) = 'object' THEN
      v_t := v_v->>'t';
      v_since := (v_v->>'s')::timestamptz;
    ELSE
      v_t := v_k;
      v_since := (v_v #>> '{}')::timestamptz;
    END IF;
    CONTINUE WHEN v_t IS NULL OR v_since IS NULL OR NOT (v_t = ANY (v_allowed));

    EXECUTE format(
      'SELECT (SELECT count(*) FROM (SELECT 1 FROM public.%I
                 WHERE tenant_id = $1 AND updated_at > $2 LIMIT 1000) x),
              (SELECT max(updated_at) FROM public.%I WHERE tenant_id = $1)', v_t, v_t)
      INTO v_c, v_m USING p_tenant_id, v_since;
    v_ans := jsonb_build_object('c', v_c, 'm', v_m);

    IF v_t = ANY (v_hard) THEN
      SELECT COALESCE(jsonb_agg(jsonb_build_array(row_id, deleted_at) ORDER BY deleted_at)
                        FILTER (WHERE rn <= 500), '[]'::jsonb),
             count(*) > 500
        INTO v_d, v_dx
        FROM (SELECT row_id, deleted_at, row_number() OVER (ORDER BY deleted_at) AS rn
                FROM public._sync_tombstones
               WHERE tenant_id = p_tenant_id AND tbl = v_t AND deleted_at > v_since
               ORDER BY deleted_at LIMIT 501) x;
      v_ans := v_ans || jsonb_build_object('d', v_d, 'dx', v_dx);
    END IF;
    v_out := v_out || jsonb_build_object(v_k, v_ans);
  END LOOP;

  IF p_since ? '_signals' THEN
    FOREACH v_t IN ARRAY ARRAY['purchases','day_book','employees','routes'] LOOP
      EXECUTE format(
        'SELECT max(updated_at), count(*) FROM public.%I WHERE tenant_id = $1', v_t)
        INTO v_m, v_n USING p_tenant_id;
      v_out := v_out || jsonb_build_object(v_t, jsonb_build_object('m', v_m, 'n', v_n));
    END LOOP;
  END IF;

  RETURN jsonb_build_object(
    'v', 2,
    'now', now(),
    'restored_at', (SELECT max(applied_at) FROM public.restore_jobs WHERE tenant_id = p_tenant_id),
    't', v_out);
END
$fn$;

COMMENT ON FUNCTION public.phone_sync_probe(uuid, jsonb) IS
  'Phone delta sync v2: per key, rows changed since the watermark, newest updated_at, hard-deleted ids; server clock; last restore. Read only.';

REVOKE ALL ON FUNCTION public.phone_sync_probe(uuid, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.phone_sync_probe(uuid, jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.sync_record_delete() FROM PUBLIC, anon, authenticated;
