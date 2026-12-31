-- ==============================================================
-- Undo 20270204_helpers_need_sign_in
-- ==============================================================
-- Gives the 16 helper functions back to PUBLIC and anon, and puts the two
-- products policies back on role public (expressions were never changed).
-- Writes no data. Run only with the owner's yes.

DO $undo$
DECLARE
  r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('public.current_indian_fy(date)'),
    ('public.can_write_inventory(text)'),
    ('public._billing_plan_key(text)'),
    ('public._billing_refund_lease()'),
    ('public._ist_date(timestamp with time zone)'),
    ('public.billing_grace_days()'),
    ('public.plan_rank(text)'),
    ('public.plan_modules(text)'),
    ('public.gl_account_id(uuid,text)'),
    ('public.gl_drop_source_journal(uuid,text,text)'),
    ('public.gl_is_credit_purchase(text)'),
    ('public.gl_txn_date(text,date)'),
    ('public.sale_gst_amount(text,text,numeric)'),
    ('public.sales_return_gst_amount(text,uuid,text,numeric)'),
    ('public.shop_backup_excluded()'),
    ('public.products_tax_rate_follows()')
  ) AS x(sig) LOOP
    IF to_regprocedure(r.sig) IS NULL THEN
      RAISE EXCEPTION '% does not exist; nothing changed', r.sig;
    END IF;
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO PUBLIC, anon', to_regprocedure(r.sig)::regprocedure);
  END LOOP;
  ALTER POLICY tenant_insert ON public.products TO public;
  ALTER POLICY tenant_update ON public.products TO public;
END $undo$;

NOTIFY pgrst, 'reload schema';
