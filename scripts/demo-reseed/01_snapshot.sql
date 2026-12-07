-- Demo Kirana Store re-seed, step 1 of 4: snapshot.            PREPARED, NOT RUN.
--
-- Only ever for the demo shop 3d666d92-f5b4-44c3-a811-270557ad2fc6. Never for
-- a real shop. Run on PROD through the Supabase MCP execute_sql, one file per
-- call, in order: 01 -> 02 -> 03 (in chunks) -> 04.
--
-- THE UNDO PATH IS THE APP BACKUP, NOT THIS FILE. Before step 1, sign in to
-- the demo shop on the web, Settings -> Backup, and download a backup file.
-- Restoring that file puts every shop table back exactly as it was (restore
-- triggers stand aside; the demo shop is ~15k rows, far under the 8 s cap).
--
-- This file keeps a second, server-side copy of the rows the re-seed touches,
-- in the snap schema (not reachable from the app), pinned so the weekly sweep
-- keeps it. It is for checking figures afterwards and for a hand repair if
-- the backup file is lost. It changes nothing in the shop.

DO $snap$
DECLARE
  t    constant uuid := '3d666d92-f5b4-44c3-a811-270557ad2fc6';
  tbl  text;
  v_name text;
  n    bigint;
BEGIN
  IF (SELECT tn.name FROM public.tenants tn WHERE tn.id = t) IS DISTINCT FROM 'Demo Kirana Store' THEN
    RAISE EXCEPTION 'Tenant % is not Demo Kirana Store; stopping', t;
  END IF;

  FOREACH tbl IN ARRAY ARRAY[
    'sales', 'sale_items', 'sale_batch_consumption', 'invoices',
    'account_transactions', 'gl_journals', 'gl_lines', 'clients', 'suppliers', 'products',
    'inventory_balances', 'product_batches', 'movement_log', 'purchases',
    'sales_returns', 'sales_return_items', 'client_payments', 'supplier_payments'
  ] LOOP
    v_name := 'demo_reseed_' || tbl || '_' || to_char(now(), 'YYYYMMDD');
    EXECUTE format('CREATE TABLE snap.%I AS SELECT * FROM public.%I WHERE tenant_id = %L',
                   v_name, tbl, t);
    EXECUTE format('SELECT count(*) FROM snap.%I', v_name) INTO n;
    INSERT INTO snap.registry (table_name, reason, row_count, expires_at)
    VALUES (v_name, 'Demo Kirana Store before re-seed (scripts/demo-reseed)', n, NULL);
  END LOOP;
END
$snap$;

SELECT table_name, row_count FROM snap.registry
 WHERE table_name LIKE 'demo_reseed_%' ORDER BY table_name;
