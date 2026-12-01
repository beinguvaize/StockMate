-- Phone delta sync: what the phone needs to fetch only what changed
-- ============================================================================
--
-- STATUS (30 Nov 2026): already applied on production and dev. Checked from
-- the catalog: the function bodies of phone_sync_probe (v1, replaced by 20261202) on both
-- equal this repo's 20261202 file byte for byte; the triggers, indexes and
-- _sync_tombstones exist. Committed here as the record; do not re-run.
--
-- Every open phone used to re-download its sales (500 rows), products, clients
-- and the dashboard figures every 60 seconds, about 5 s of database time per
-- round per phone. On the smallest instance that standing load is the
-- suspected cause of the 24 and 27 Nov stalls. The phone now asks ONE cheap
-- question per round ("did anything change since T?") and then fetches only
-- the rows whose updated_at moved.
--
-- That only works if updated_at moves on every write. On dev it did not:
-- sales, clients, expenses, purchases, day_book, employees and routes carried
-- an updated_at column (default now()) but NO trigger, so an UPDATE -- a
-- payment against a sale, outstanding_balance recomputed by
-- _trg_sales_recalc_outstanding, a soft delete by soft_delete_row, a route
-- closing -- left it at the insert time. Production's catalog was not read for
-- this file (production is read only to the owner); the 28 Nov stock-path
-- comparison listed set_updated_at on products, inventory_balances and
-- product_batches only, so assume production lacks the rest too.
--
-- 1. trg_set_updated_at (BEFORE UPDATE, the existing set_updated_at()) on the
--    seven tables. Idempotent: DROP IF EXISTS + CREATE, the same definition
--    production already uses on products. INSERTs keep the column default.
--    process_sale is not touched: its UPDATEs are stamped by the trigger.
--    Restore: restore_apply only DELETEs and INSERTs shop rows (every other
--    trigger stands aside under app.restoring), so an UPDATE trigger never
--    fires inside a restore and needs no is_restoring() guard; restored rows
--    keep the updated_at from the file, exactly as before. The phone learns of
--    a restore from restore_jobs.applied_at (below) and reloads in full.
-- 2. (tenant_id, updated_at) indexes so "changed since T" is a short range
--    scan. Plain CREATE INDEX (this runs in a transaction): each one locks
--    writes to its table for the build, well under a second at today's sizes.
-- 3. phone_sync_probe(p_tenant_id, p_since): one call answering, per table,
--    how many rows changed since the phone's watermark and the newest
--    updated_at, plus the server clock and the shop's last restore. The phone
--    uses the server clock for every watermark, never its own.

-- ── 1. updated_at follows every UPDATE ─────────────────────────────────────

DO $trg$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['sales','clients','expenses','purchases','day_book','employees','routes'] LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS trg_set_updated_at ON public.%I', t);
    EXECUTE format('CREATE TRIGGER trg_set_updated_at BEFORE UPDATE ON public.%I '
                   'FOR EACH ROW EXECUTE FUNCTION public.set_updated_at()', t);
  END LOOP;
END $trg$;

-- ── 2. indexes ──────────────────────────────────────────────────────────────

CREATE INDEX IF NOT EXISTS idx_sales_tenant_updated      ON public.sales      (tenant_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_clients_tenant_updated    ON public.clients    (tenant_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_products_tenant_updated   ON public.products   (tenant_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_expenses_tenant_updated   ON public.expenses   (tenant_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_purchases_tenant_updated  ON public.purchases  (tenant_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_day_book_tenant_updated   ON public.day_book   (tenant_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_employees_tenant_updated  ON public.employees  (tenant_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_routes_tenant_updated     ON public.routes     (tenant_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_restore_jobs_tenant       ON public.restore_jobs (tenant_id, applied_at);

-- ── 3. the probe ────────────────────────────────────────────────────────────
--
-- p_since: {"sales": "<iso timestamptz>", ...} -- only the tables the phone
-- holds rows for. Answer:
--   {"now": ..., "restored_at": ...,
--    "t": {"sales": {"c": <rows with updated_at > since, capped at 1000>,
--                    "m": <max updated_at>},
--          "purchases": {"m": <max updated_at>, "n": <row count>}, ...}}
-- A row table (sales, clients, products, expenses) is answered only when it is
-- in p_since. The signal tables (purchases, day_book, employees, routes) are
-- answered only when p_since has the key "_signals"; they feed the dashboard
-- figures, which the phone refetches when (m, n) moves. n catches a hard
-- delete (day_book and routes have no soft-delete trigger).
--
-- SECURITY DEFINER because restore_jobs has no select policy. The tenant
-- argument is not a permission: it must be the caller's own shop, or the
-- caller a global admin -- the same rule as every tenant_select policy.

CREATE OR REPLACE FUNCTION public.phone_sync_probe(p_tenant_id uuid, p_since jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $fn$
DECLARE
  v_out   jsonb := '{}'::jsonb;
  v_t     text;
  v_since timestamptz;
  v_c     bigint;
  v_m     timestamptz;
  v_n     bigint;
BEGIN
  IF p_tenant_id IS NULL
     OR NOT (p_tenant_id = public.current_tenant_id() OR public.is_global_admin()) THEN
    RAISE EXCEPTION 'SYNC_FORBIDDEN: that is not your shop' USING ERRCODE = '42501';
  END IF;
  p_since := COALESCE(p_since, '{}'::jsonb);

  FOREACH v_t IN ARRAY ARRAY['sales','clients','products','expenses'] LOOP
    CONTINUE WHEN NOT (p_since ? v_t);
    v_since := (p_since->>v_t)::timestamptz;
    EXECUTE format(
      'SELECT (SELECT count(*) FROM (SELECT 1 FROM public.%I
                 WHERE tenant_id = $1 AND updated_at > $2 LIMIT 1000) x),
              (SELECT max(updated_at) FROM public.%I WHERE tenant_id = $1)', v_t, v_t)
      INTO v_c, v_m USING p_tenant_id, v_since;
    v_out := v_out || jsonb_build_object(v_t, jsonb_build_object('c', v_c, 'm', v_m));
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
    'now', now(),
    'restored_at', (SELECT max(applied_at) FROM public.restore_jobs WHERE tenant_id = p_tenant_id),
    't', v_out);
END
$fn$;

COMMENT ON FUNCTION public.phone_sync_probe(uuid, jsonb) IS
  'Phone delta sync: per table, rows changed since the phone''s watermark and the newest updated_at; server clock; last restore. Read only.';

REVOKE ALL ON FUNCTION public.phone_sync_probe(uuid, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.phone_sync_probe(uuid, jsonb) TO authenticated;
