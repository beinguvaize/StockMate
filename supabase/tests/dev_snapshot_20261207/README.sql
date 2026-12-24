-- DEV (tiywdsbaymrnqmlkxupj) as it was on 7 Dec 2026, before it was levelled
-- to production for the purchase GST trial. Everything the levelling removed
-- or replaced, so DEV can be put back. Every *.def.sql here is DEV's
-- pg_get_functiondef text, byte for byte (md5 checked against DEV):
--
--   process_purchase.def.sql              8d5a6b49613eb78c651e90f8acf7947f  (23 args; dropped)
--   edit_purchase.def.sql                 7e917f20c066e3867d890407b89380da  (21 args; dropped)
--   edit_purchase_bill.def.sql            2a4acd81f47896dfff5190ce7892b172  (10 args; dropped)
--   reconcile_purchase_money.def.sql      cd9a2aea57132a233aee8c66589f5dc1  (7 args; dropped)
--   post_purchase_to_ledger.def.sql       5a6d5f13bb96402cbeb4b73ba13c83fe  (replaced)
--   gl_post_purchase_row.def.sql          2662012ace7a9d8297b38e52fe62d1e9  (replaced)
--   gl_post_purchases.def.sql             23f659b03af4e9f455e77a40a70c3d36  (replaced)
--   seed_tenant_chart_of_accounts.def.sql f27932d587962f0ee3ab09e62b163b43  (replaced)
--   delete_purchase.def.sql               61cd2e5a2d1fe9f0ff5492ef1ae817ff  (replaced)
--   purchases_set_amount_owed.def.sql     44382e1985f2eccb8aefd7de613abadd  (kept; only its trigger dropped)
--
-- Put back (DEV only, one transaction, after removing what the trial added:
-- 20270162-20270165 objects and production's process_purchase(21) /
-- edit_purchase(20) / reconcile_purchase_money(6) / purchase_paid_at_counter /
-- _trg_purchase_delete_through_rpc / ledger_account_provision and its two
-- triggers):
--   1. EXECUTE each *.def.sql above.
--   2. Grants, as DEV had them:
REVOKE ALL ON FUNCTION public.process_purchase(text,text,numeric,numeric,text,text,text,text,text,uuid,uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.process_purchase(text,text,numeric,numeric,text,text,text,text,text,uuid,uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text,text,text,text) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.edit_purchase(text,uuid,text,text,numeric,numeric,numeric,text,text,text,text,text,numeric,numeric,numeric,numeric,numeric,boolean,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.edit_purchase(text,uuid,text,text,numeric,numeric,numeric,text,text,text,text,text,numeric,numeric,numeric,numeric,numeric,boolean,text,text,text) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.edit_purchase_bill(uuid,text,text,text,text,text,jsonb,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.edit_purchase_bill(uuid,text,text,text,text,text,jsonb,text,text,text) TO authenticated, service_role;
-- DEV had reconcile_purchase_money(7) open to PUBLIC and anon (as found):
GRANT EXECUTE ON FUNCTION public.reconcile_purchase_money(text,uuid,numeric,text,text,text,text) TO PUBLIC, anon, authenticated, service_role;
--      post_purchase_to_ledger, gl_post_purchase_row, gl_post_purchases,
--      seed_tenant_chart_of_accounts: postgres + service_role only.
--      delete_purchase: authenticated + service_role.
--   3. The trigger:
CREATE TRIGGER trg_purchases_amount_owed BEFORE INSERT OR UPDATE OF total_amount, taxable_amount, tax_rate, cgst_amount, sgst_amount, igst_amount, amount_owed ON public.purchases FOR EACH ROW EXECUTE FUNCTION purchases_set_amount_owed();
--   4. The column 20270162 replaced (DEV's had the same type and check, no
--      default, all 4 rows NULL):
--        ALTER TABLE public.business_profile ADD COLUMN gst_registration_type text
--          CONSTRAINT business_profile_gst_registration_type_check
--          CHECK (((gst_registration_type IS NULL) OR (gst_registration_type = ANY (ARRAY['REGULAR'::text, 'COMPOSITION'::text, 'UNREGISTERED'::text]))));
--        COMMENT ON COLUMN public.business_profile.gst_registration_type IS
--          'REGULAR | COMPOSITION | UNREGISTERED. NULL = not chosen: derived from tax_mode and gst_no (see resolve_gst_registration_type).';
--   Left on DEV untouched: purchases.amount_owed (+ purchases_amount_owed_sane),
--   purchases.paid_account_id, supplier_payments.account_id, GL account 1400,
--   event trigger ensure_rls.

-- 7 Dec 2026, later: DEV's public.accounts had NO constraints at all (3 rows,
-- no NULL or duplicate ids); production has accounts_pkey PRIMARY KEY (id),
-- which ledger_account_provision's ON CONFLICT (id) needs. Added on DEV:
--   ALTER TABLE public.accounts ADD CONSTRAINT accounts_pkey PRIMARY KEY (id);
-- To put DEV back as it was:
--   ALTER TABLE public.accounts DROP CONSTRAINT accounts_pkey;
