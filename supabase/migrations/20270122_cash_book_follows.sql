-- A cash book the computer can follow (item 2c)
-- ============================================================================
--
-- APPLIED to production on 6 Dec 2026. Prepared on branch tauri-spike. Independent of 20270120/21.
--
-- The desktop re-downloads the whole cash book once a day because
-- account_transactions has no updated_at and its deletions leave no trace;
-- a hard-deleted sales return (reverse_sales_return) and its lines vanish the
-- same way. This uses the mechanism the other tables already use:
--
-- 1. account_transactions.updated_at timestamptz NOT NULL DEFAULT now().
--    Existing rows get the time of this migration (a stored default: no
--    table rewrite and NO UPDATE, so trg_gl_sale_receipts does not fire and
--    nothing is reposted). A client that pulls by updated_at re-reads the
--    cash book once after this. No data repair.
-- 2. trg_set_updated_at (the existing set_updated_at()) BEFORE UPDATE on
--    account_transactions; an (tenant_id, updated_at) index.
-- 2a. trg_account_transactions_updated_at_filled: BEFORE INSERT, a NULL
--    updated_at becomes now(). Why: the shop restore (_restore_from) inserts
--    every current column from jsonb_populate_recordset over the file's rows.
--    Every backup taken before this migration has no updated_at key, so the
--    restore would insert an explicit NULL, fail the NOT NULL, and every
--    existing backup of every shop would become unrestorable (the same for
--    Undo from a restore snapshot taken before this migration). With the
--    trigger, those rows come back with the time of the restore, so a client
--    that pulls by updated_at re-reads them. A newer backup carries its
--    updated_at and is put back exactly as saved, like every other table.
--    This trigger deliberately does NOT stand aside under app.restoring: the
--    restore is exactly when it is needed. It only fills a value that is
--    missing, never changes a row's money or re-derives anything, so it is
--    safe there; supabase/tests/restore_test.sql lists it as deliberately
--    kept. The other columns this batch adds (sales.bill_no, device_id on
--    four tables) are nullable without a default: an older file restores
--    them as NULL, which is what those rows had.
-- 3. trg_sync_record_delete (the existing sync_record_delete(), which stands
--    aside under app.restoring) AFTER DELETE on account_transactions,
--    sales_returns and sales_return_items. The cascade from sales_returns
--    fires it for each line.
-- 4. sync_deletions(p_since, p_tables): the tombstones of the caller's shop
--    since a time, for tables that record them (allow-list), oldest first,
--    at most 2000, with the server clock. Read only. phone_sync_probe is not
--    touched (the phone keeps its own lists).
--
-- A tombstone only says "this id was deleted at T". write_sales_return_lines
-- deletes and re-inserts a return's lines and posting functions may delete
-- and re-insert cash-book rows, so a client drops its copy only when its
-- copy is not newer than the tombstone (the desktop does exactly that).
--
-- Old builds: an extra column they do not ask for; tombstones they never read.

DO $chk$
BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.columns
              WHERE table_schema = 'public' AND table_name = 'account_transactions' AND column_name = 'updated_at') THEN
    RAISE EXCEPTION 'account_transactions.updated_at already exists: this migration has run';
  END IF;
  IF to_regclass('public._sync_tombstones') IS NULL
     OR to_regprocedure('public.sync_record_delete()') IS NULL
     OR to_regprocedure('public.set_updated_at()') IS NULL THEN
    RAISE EXCEPTION '_sync_tombstones, sync_record_delete() or set_updated_at() is missing';
  END IF;
  IF (SELECT md5(pg_get_functiondef('public.sync_record_delete()'::regprocedure))) <> '7fceca6b461e8234e7d913de594b8b1d' THEN
    RAISE EXCEPTION 'sync_record_delete is not the captured definition: re-check its restore guard first';
  END IF;
END
$chk$;

ALTER TABLE public.account_transactions ADD COLUMN updated_at timestamptz NOT NULL DEFAULT now();
CREATE TRIGGER trg_set_updated_at BEFORE UPDATE ON public.account_transactions
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- 2a: see the header. Runs under app.restoring on purpose.
CREATE FUNCTION public.tg_account_transactions_updated_at_filled()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  -- Deliberately NOT guarded by app.restoring: an older backup (or Undo
  -- snapshot) has no updated_at, and a restore is when this must run.
  IF NEW.updated_at IS NULL THEN
    NEW.updated_at := now();
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.tg_account_transactions_updated_at_filled() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER trg_account_transactions_updated_at_filled BEFORE INSERT ON public.account_transactions
  FOR EACH ROW EXECUTE FUNCTION public.tg_account_transactions_updated_at_filled();
CREATE INDEX idx_account_transactions_tenant_updated ON public.account_transactions (tenant_id, updated_at);

CREATE TRIGGER trg_sync_record_delete AFTER DELETE ON public.account_transactions
  FOR EACH ROW EXECUTE FUNCTION public.sync_record_delete();
CREATE TRIGGER trg_sync_record_delete AFTER DELETE ON public.sales_returns
  FOR EACH ROW EXECUTE FUNCTION public.sync_record_delete();
CREATE TRIGGER trg_sync_record_delete AFTER DELETE ON public.sales_return_items
  FOR EACH ROW EXECUTE FUNCTION public.sync_record_delete();

CREATE FUNCTION public.sync_deletions(p_since timestamptz, p_tables text[])
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant uuid := public.current_tenant_id();
  -- every table whose deletions are recorded (20261202 + this migration)
  v_allowed constant text[] := ARRAY[
    'business_profile', 'client_payments', 'day_book', 'inventory_balances', 'product_batches',
    'purchase_returns', 'route_stops', 'users', 'account_transactions', 'sales_returns', 'sales_return_items'];
  v_rows jsonb;
  v_more boolean;
BEGIN
  IF v_tenant IS NULL OR auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege';
  END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_array(tbl, row_id, deleted_at) ORDER BY deleted_at, tbl, row_id)
                    FILTER (WHERE rn <= 2000), '[]'::jsonb),
         count(*) > 2000
    INTO v_rows, v_more
    FROM (SELECT tbl, row_id, deleted_at, row_number() OVER (ORDER BY deleted_at, tbl, row_id) AS rn
            FROM public._sync_tombstones
           WHERE tenant_id = v_tenant
             AND tbl = ANY (v_allowed) AND tbl = ANY (COALESCE(p_tables, v_allowed))
             AND deleted_at > COALESCE(p_since, '-infinity'::timestamptz)
           ORDER BY deleted_at, tbl, row_id LIMIT 2001) x;
  RETURN jsonb_build_object('now', now(), 'rows', v_rows, 'more', v_more);
END
$function$;
REVOKE ALL ON FUNCTION public.sync_deletions(timestamptz, text[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sync_deletions(timestamptz, text[]) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
