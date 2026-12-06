-- Second access fix, part 2 of 2: shop checks (function bodies).
-- Runs AFTER 20270132_collections_are_receipts and 20270133-20270136
-- (edit-delete-web), and after 20270140_close_access_holes_2_grants.
--
-- B. Shop checks that let a caller with no shop through. Written as
--      IF p_tenant_id <> current_tenant_id() AND NOT is_global_admin()
--    or IF NOT (... p_tenant_id = current_tenant_id() ...), they are NULL,
--    not true, when current_tenant_id() is NULL (a signed-in account with no
--    users row or no shop), so the IF does not fire. Each such comparison is
--    rewritten so that an unknown shop never matches:
--      x <> current_tenant_id()   ->  NOT COALESCE(x = current_tenant_id(), false)
--      x =  current_tenant_id()   ->  COALESCE(x = current_tenant_id(), false)
--    (Plain IS DISTINCT FROM would still let a no-shop caller through when it
--    passes p_tenant_id NULL.) Only that one line of each function changes:
--    each body must still be byte-for-byte what production had on
--    6 Dec 2026 (md5 of pg_get_functiondef), the line must occur exactly
--    once, and the new body must hash to the value computed from production.
--    Bodies pinned to production (6 Dec 2026): the 36 functions below plus
--    process_purchase and adjust_inventory_atomic (20270136 pins them but
--    does not change them, which is why this file must run after it).
--    Bodies pinned to what 20270132-20270136 create:
--      settle_client_payment (9 arguments), settle_sale_payment, delete_sale,
--      delete_purchase (whose check, written IS DISTINCT FROM, still let a
--      no-shop caller passing p_tenant_id NULL through).
--
--    convert_sale_to_invoice took the shop from p_user_id, which the caller
--    chooses: p_user_id must now be the caller (or a global admin).
--
-- Signatures, SECURITY, owner, settings and grants are unchanged.
--
-- v_strict: on production every function named here must exist and match.
-- (The local rules harness runs a copy with this set to false: missing or
-- different objects are skipped.)
DO $all$
DECLARE
  v_strict boolean := true;
  r record;
  v_oid oid;
  v_def text;
  v_old text;
  v_new text;
  v_n int;
  v_patched int := 0;
BEGIN
  IF v_strict AND (to_regprocedure('public.delete_purchase(uuid,text,boolean)') IS NULL
                   OR to_regprocedure('public.settle_client_payment(text,uuid,text,numeric,date,text,text,text,text[])') IS NULL
                   OR to_regprocedure('public.caller_may(text,text)') IS NULL) THEN
    RAISE EXCEPTION 'apply 20270132-20270136 first';
  END IF;
  FOR r IN SELECT * FROM (VALUES
    -- (signature, md5(pg_get_functiondef) before, md5(prosrc) after)
    ('_payroll_run_guard(uuid)', 'fa5837dd4952fdc1e903b3f24f2d3963', '13150466e11a0c6055f47ba756cfc80d'),
    ('complete_appointment(uuid,uuid,text,numeric,uuid,text)', '6060c031f798f2f5398cbadb5e90a71f', '5389dc4dc6918aa6664ba56cc05fbc14'),
    ('complete_production_order(uuid,uuid)', '4ac0e447756d0b9319ba57fbd5cb5a45', '6f57bd910b4cdae15e6869403aaddf43'),
    ('delete_client_payment(uuid,text)', '7a82c157aa37d7edb42eab8275e16d88', '059107653dce45f127d118f7ca89f4c4'),
    ('delete_supplier_payment(uuid,text)', '03a1e8fdb2ebed9f98f2cd685b8e22b4', '1119e655bd5a3ce8d04edca3dad0d17d'),
    ('dispatch_vehicle_route(text,text,text,numeric,jsonb,jsonb,uuid,text,numeric,text)', 'f81cd4fe2e3710e7944df0fef1c87637', '2b1c781b7bad67627a08bb5187774a92'),
    ('edit_client_payment(uuid,text,numeric,text,date,text)', 'f38d2310e59125f65f6ae1e41f956c2f', '270f57e141aab84199e326ef4538ab54'),
    ('edit_purchase_bill(uuid,text,text,text,text,text,jsonb,text,text)', 'e5dd2105a8c9507385fd8dedfabf7d72', '4cb51a7d2aa324540265a11be64888db'),
    ('edit_purchase(text,uuid,text,text,numeric,numeric,numeric,text,text,text,text,text,numeric,numeric,numeric,numeric,numeric,boolean,text,text)', 'eec340953243d2b510c93b496d7e429c', 'a0dc656a0c80b8a1eaaf413454a60621'),
    ('edit_sale(text,jsonb,numeric,text,text,numeric,text,text,uuid,uuid)', '80c008227069e392cf19671b1fc3bb6f', '2ddf44a6ce52040f8437ba91e4846174'),
    ('edit_supplier_payment(uuid,text,numeric,text,date,text,text)', '674535a5bc4e24594c24e34d7cad7e02', '0f2a13c371930da7c530d179ac44da7c'),
    ('get_account_balances(uuid,text)', '0a7fe9ebdf6217b1ffb7b7d5a5206cd2', 'f601e51cb19927fcc03ad6bee7fef2c3'),
    ('get_dashboard_kpis(uuid,text)', 'db529fac058182459e895ccecd5766ed', '721ae9269d07563e56e76064f66ff6b4'),
    ('get_gl_balances(uuid)', 'f32416520e44269528e9cf8225acc26c', '6da2e17942e9b4dbe7eb896d849eed11'),
    ('get_pl_ranged(uuid,date,date)', 'fdf1eb73dbbf2592f0f55717a2329afe', '9c2777f1b0b0c50724745e770324cc9c'),
    ('get_supplier_owed(uuid)', 'ec965425d85d02e53f60981f32bf6424', '6100057e4c930381004900baaffb8c1c'),
    ('get_unpaid_sales(uuid)', '5202ac8aea6e3ee3bc36f02d4dd1790c', '0ad149b043031e2c91edd362b0befb62'),
    ('issue_invoice_number(uuid,text)', '8ec581a6a7c93880c52250f916dff41e', '0ee2b2ec6ef699009848308c0e6ebd6f'),
    ('lock_van_opening_stock(text,text,uuid)', '388cf0bd9afcc09fd02605054b25b141', '31541b89cf46bfb6c0eed0f384c2db60'),
    ('offset_supplier_credit_note(uuid,text)', '82ce669b2dd033ebba5776bc453f6d6b', '06c85b20e64bac6180762c2a5b824346'),
    ('phone_sync_probe(uuid,jsonb)', '3d7fba3bc8eaf9b5ab970e54d4b8f15e', 'bfe87a59bdafc8e899e405c5e8f86420'),
    ('process_purchase_return(text,uuid,text,uuid,text,text,text,numeric,numeric,numeric,text,date,uuid)', '9b58b0ad7acd27319f4b6ac9f43cb716', '44e36f0fa3bef5b1647e7556e773c753'),
    ('process_sale(text,text,jsonb,numeric,text,text,text,uuid,uuid,text,uuid,text,text,numeric,numeric,timestamp with time zone,text,text)', 'fa9179a36a2f77048a2529fb0ce506cf', '3179a79fed7271da57ae796ee44da899'),
    ('process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date)', '08a55ff3c41b2714e1c6cc330eed686a', '3d396a1da525a715e4fc1ab24437ec11'),
    ('reconcile_purchase_money(text,uuid,numeric,text,text,text)', '137d56d6064b82c413b81b96bdf909e5', '0bc31b1797952b5bf331a58d1724dd7d'),
    ('reconcile_vehicle_route(text,numeric,jsonb,numeric,uuid)', 'ccd8b046649224f6dac52d943709a105', '59ce165812a220502a47d3bb1e5b2600'),
    ('record_platform_error(uuid,uuid,text,text,text,text,text,text,text,text)', 'c45828d771e360fac91d6f79e3965e66', '808170fb97101d96121ba43f89a8b079'),
    ('resync_purchase_batch(text,uuid)', 'bf7ab1e301d0fec8b49b93e2257c01d1', '3856c0732062525a120ad6841be8bcbd'),
    ('reverse_sales_return(text,uuid)', '3ef757c27bc37627d10cbd1efaec249c', '767b8bf5db7f74b1556f5880ef27c895'),
    ('set_invoice_delivery(text,boolean,uuid)', '54a406d6b88e4bb75439924747a14c09', '56512e74371f9d7d283b180b8d416b5e'),
    ('set_production_order_qty(uuid,uuid,numeric)', '3d81a2e2e6e5a49fef639cb38776ebd3', '5cca97d5863f79edd3519f3a747a7eb8'),
    ('settle_purchase_payment(text,uuid,text,text,numeric,text,date,text,text)', '22a96c9ffb8d9697f6ed7f8feefd0e42', 'bc054ec9f6a3f0c75a033aab2bf3e4f5'),
    ('settle_supplier_payment(text,uuid,text,numeric,text,date,text,text)', '442d80bd03cabdb256a2bbf94e7dc0a5', '063b1e40fea6dd644b2d999450cf8822'),
    ('submit_van_eod(text,text,uuid,jsonb)', '38136617b0d3554c54524feb6d884abf', 'c75cdff0f420f5b024ee90bb7241a6ec'),
    ('transfer_inventory_atomic(text,uuid,uuid,numeric,uuid,text,text)', '6091bb93d8483ba536baf1278019533b', '39897d1cdc507815f43136f5fac87f1a'),
    ('write_off_batch(text,uuid,text)', '26e2af9af47488b7b0795ca7bb1e490d', '992959b6511fb4f625c7d396798cd912'),
    -- pinned (unchanged) by 20270136: production bodies
    ('process_purchase(text,text,numeric,numeric,text,text,text,text,text,uuid,uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text,text)', '7dea85a342cf8fb7db327bda28499176', '390be6d46eb368bb23b5eb3db4267727'),
    ('adjust_inventory_atomic(text,uuid,numeric,text,text,uuid,text,text,text,boolean,numeric,text)', '3930c53dda1f1718301d4958346a9fd1', '603a93e007941efeb32a435981d6771d'),
    -- the bodies 20270132 / 20270134 / 20270136 create
    ('settle_client_payment(text,uuid,text,numeric,date,text,text,text,text[])', '24470527b6a101158f7b3eacfe63e5e3', '08a42482968c02992649e219a0a21213'),
    ('settle_sale_payment(text,numeric,uuid,text,date,text)', 'a0b9d3573dec8267ccd2bbeebd7fdc5e', '4568aea7b8dddd7ddde805e46d2dda2d'),
    ('delete_sale(text,uuid,uuid)', '8bde9b0cfe3e8052ede3c0e4ad57fd18', 'ea1e0c20fecac9a31ab3e82a7e01171a'),
    ('delete_purchase(uuid,text,boolean)', 'f99e4a0097a30c283e2d95b577c4e33c', '1c5feed90d8044efaff87877450ab387')
  ) AS t(sig, before_md5, after_md5) LOOP
    v_oid := to_regprocedure('public.' || r.sig);
    IF v_oid IS NULL OR md5(pg_get_functiondef(v_oid)) <> r.before_md5 THEN
      IF v_strict THEN
        RAISE EXCEPTION '% is missing or not the body this was written against; re-read it before applying', r.sig;
      END IF;
      RAISE NOTICE 'skipped (not the production body here): %', r.sig;
      CONTINUE;
    END IF;
    v_def := pg_get_functiondef(v_oid);
    -- the one line holding the shop check
    SELECT count(*) INTO v_n FROM regexp_matches(v_def,
      '[^\n]*(?:(?:<>|!=|IS DISTINCT FROM)\s*(?:public\.)?current_tenant_id\(\)|NOT\s*\([^\n]*=\s*(?:public\.)?current_tenant_id\(\))[^\n]*', 'g');
    IF v_n <> 1 THEN RAISE EXCEPTION '%: % shop-check lines, expected 1', r.sig, v_n; END IF;
    v_old := (regexp_match(v_def,
      '[^\n]*(?:(?:<>|!=|IS DISTINCT FROM)\s*(?:public\.)?current_tenant_id\(\)|NOT\s*\([^\n]*=\s*(?:public\.)?current_tenant_id\(\))[^\n]*'))[1];
    v_new := regexp_replace(regexp_replace(regexp_replace(v_old,
      '([a-z_]+\.)?([a-z_]*tenant_id) = ((public\.)?current_tenant_id\(\))', 'COALESCE(\1\2 = \3, false)'),
      '([a-z_]+\.)?([a-z_]*tenant_id) (<>|!=) ((public\.)?current_tenant_id\(\))', 'NOT COALESCE(\1\2 = \4, false)'),
      '([a-z_]+\.)?([a-z_]*tenant_id) IS DISTINCT FROM ((public\.)?current_tenant_id\(\))', 'NOT COALESCE(\1\2 = \3, false)');
    IF v_new = v_old OR (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old) <> 1 THEN
      RAISE EXCEPTION '%: shop-check line not rewritten exactly once', r.sig;
    END IF;
    EXECUTE replace(v_def, v_old, v_new);
    IF md5((SELECT prosrc FROM pg_proc WHERE oid = v_oid)) <> r.after_md5 THEN
      RAISE EXCEPTION '%: new body is not the one computed from production', r.sig;
    END IF;
    v_patched := v_patched + 1;
  END LOOP;
  IF v_strict AND v_patched <> 42 THEN RAISE EXCEPTION 'patched % shop checks, expected 42', v_patched; END IF;

  -- ── convert_sale_to_invoice: p_user_id must be the caller ──────────────
  v_oid := to_regprocedure('public.convert_sale_to_invoice(text,uuid,text,text,text,text,text,text,integer,text,text)');
  IF v_oid IS NULL OR md5(pg_get_functiondef(v_oid)) <> 'cdd70557f2c2486962805ab40124658a' THEN
    IF v_strict THEN RAISE EXCEPTION 'convert_sale_to_invoice is missing or changed since 6 Dec 2026'; END IF;
    RAISE NOTICE 'skipped (not the production body here): convert_sale_to_invoice';
  ELSE
    v_def := pg_get_functiondef(v_oid);
    v_old := E'  SELECT tenant_id INTO v_tenant_id FROM public.users WHERE id = p_user_id::text LIMIT 1;\n';
    IF (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old) <> 1 THEN
      RAISE EXCEPTION 'convert_sale_to_invoice: anchor not found exactly once';
    END IF;
    v_new := E'  -- The shop comes from p_user_id, so it must be the caller (or a global admin).\n'
          || E'  IF p_user_id IS DISTINCT FROM auth.uid() AND NOT public.is_global_admin() THEN\n'
          || E'    RAISE EXCEPTION ''Access denied'' USING ERRCODE = ''42501'';\n'
          || E'  END IF;\n' || v_old;
    EXECUTE replace(v_def, v_old, v_new);
    IF md5((SELECT prosrc FROM pg_proc WHERE oid = v_oid)) <> '2ce9b06d08628a2b8bb068f97f4d61d8' THEN
      RAISE EXCEPTION 'convert_sale_to_invoice: new body is not the one computed from production';
    END IF;
  END IF;
END
$all$;

-- ── what was meant is what landed ───────────────────────────────────────────
DO $post$
DECLARE v_bad text;
BEGIN
  -- no shop check of the old shape (or the IS DISTINCT FROM shape) left in
  -- the functions this file owns; only on a full (production-shaped) schema
  -- (a comparison already wrapped in COALESCE(..., false) is the fixed shape:
  -- it is taken out before looking, or NOT (... COALESCE(x = ...) ...) would
  -- be reported as if it were still open)
  SELECT string_agg(p.proname, ', ') INTO v_bad
    FROM (SELECT proname, regexp_replace(prosrc,
                   'COALESCE\(([a-z_]+\.)?[a-z_]*tenant_id = (public\.)?current_tenant_id\(\), false\)',
                   'SHOP_OK', 'g') AS prosrc
            FROM pg_proc WHERE pronamespace = 'public'::regnamespace) p
   WHERE (p.prosrc ~ '(<>|!=)\s*(public\.)?current_tenant_id\(\)'
          OR p.prosrc ~ 'NOT\s*\([^\n]*[a-z_]tenant_id = (public\.)?current_tenant_id\(\)'
          OR (p.prosrc ~ 'IS DISTINCT FROM\s*(public\.)?current_tenant_id\(\)'
              -- reported for a later fix, outside this file's scope
              AND p.proname NOT IN ('_staff_advance_guard', 'advance_order_status', 'bulk_add_products',
                                    'dispatch_sale', 'unvoid_sale', 'void_sale')));
  IF v_bad IS NOT NULL AND to_regprocedure('public.get_dashboard_kpis(uuid,text)') IS NOT NULL THEN
    RAISE EXCEPTION 'shop checks that let a no-shop caller through remain in: %', v_bad;
  END IF;

  -- grants unchanged: the signed-in apps keep what they call
  IF EXISTS (SELECT 1 FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace
              AND p.proname IN ('process_sale', 'process_purchase', 'edit_sale', 'settle_client_payment',
                                'settle_sale_payment', 'delete_sale', 'delete_purchase', 'convert_sale_to_invoice',
                                'complete_appointment', 'adjust_inventory_atomic')
              AND NOT has_function_privilege('authenticated', p.oid, 'EXECUTE')) THEN
    RAISE EXCEPTION 'a signed-in function lost EXECUTE';
  END IF;
END
$post$;
