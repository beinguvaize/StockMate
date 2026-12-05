-- Production scheduled tasks (pg_cron), as read from production on 1 Dec 2026
-- ============================================================================
--
-- A RECORD, not a migration: nothing runs this file. It exists so the seven
-- jobs can be rebuilt if the project is ever lost or moved. Three of them
-- (cleanup-cron-history, snapshot-sweep, irn-worker-tick) were defined nowhere
-- in this repository before this file.
--
-- Times are UTC (the database's TimeZone). IST = UTC + 5:30.
--
-- Secrets are NOT in this file:
--   * drive-backup-nightly reads its URL and header from two vault secrets,
--     `drive_backup_url` and `drive_cron_secret`. The vault's key is not part
--     of a database dump, so both must be re-created by hand on a new server.
--   * irn-worker-tick has the project's function URL and a bearer key written
--     into the job itself. The key is replaced with a placeholder below; the
--     owner holds the real value.
--
-- To rebuild one job, run its block against the target database.

-- 1. cleanup-cron-history        daily 03:00 UTC (08:30 IST)
select cron.schedule('cleanup-cron-history', '0 3 * * *', $job$
    DELETE FROM cron.job_run_details
     WHERE end_time < now() - interval '2 days' AND status = 'succeeded';
    DELETE FROM net._http_response
     WHERE created  < now() - interval '2 days';
  $job$);

-- 2. drive-backup-nightly        daily 21:00 UTC (02:30 IST)
--    Defined in supabase/migrations/20261120_drive_backup.sql.
select cron.schedule('drive-backup-nightly', '0 21 * * *', $job$
      select net.http_post(
        url := (select decrypted_secret from vault.decrypted_secrets where name = 'drive_backup_url'),
        headers := jsonb_build_object(
          'Content-Type', 'application/json',
          'x-cron-secret', coalesce((select decrypted_secret from vault.decrypted_secrets where name = 'drive_cron_secret'), '')),
        body := '{"action":"cron"}'::jsonb,
        timeout_milliseconds := 5000);
      $job$);

-- 3. irn-worker-tick             every 15 minutes
--    <PROJECT_FUNCTIONS_URL> is https://<project-ref>.supabase.co/functions/v1
--    on the hosted platform. <SERVICE_KEY> is held by the owner.
select cron.schedule('irn-worker-tick', '*/15 * * * *', $job$
    SELECT net.http_post(
      url     := '<PROJECT_FUNCTIONS_URL>/irn-worker',
      headers := '{"Content-Type":"application/json","Authorization":"Bearer <SERVICE_KEY>"}'::jsonb,
      body    := '{"source":"pg_cron"}'::jsonb,
      timeout_milliseconds := 30000
    ) AS request_id;
  $job$);

-- 4. recurring-expenses-nightly  daily 19:30 UTC (01:00 IST)
--    Defined in supabase/migrations/20261028_recurring_expenses_daily.sql.
select cron.schedule('recurring-expenses-nightly', '30 19 * * *',
  $job$SELECT public.generate_due_recurring_expenses((now() AT TIME ZONE 'Asia/Kolkata')::date)$job$);

-- 5. recurring-invoices-nightly  daily 00:30 UTC (06:00 IST)
--    Defined in supabase/migrations/20261028c_recurring_resume_isolation_fields.sql.
select cron.schedule('recurring-invoices-nightly', '30 0 * * *',
  $job$SELECT public.generate_due_recurring_invoices()$job$);

-- 6. sale-items-reconciliation   daily 02:00 UTC (07:30 IST)
--    Defined in supabase/migrations/20260915_audit_sale_items.sql.
select cron.schedule('sale-items-reconciliation', '0 2 * * *',
  $job$SELECT public.run_sale_items_reconciliation();$job$);

-- 7. snapshot-sweep              Sundays 03:30 UTC (09:00 IST)
select cron.schedule('snapshot-sweep', '30 3 * * 0',
  $job$SELECT snap.sweep()$job$);
