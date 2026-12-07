-- --migrated only: what the functions look like after the captured
-- definitions and applied-migrations.txt (= production today), before the
-- pending migrations. migration_checks.sql compares against it.
CREATE TABLE harness.fn_before AS
SELECT p.proname::text AS proname, p.prosecdef, p.proconfig, pg_get_userbyid(p.proowner) AS owner,
       ARRAY(SELECT format('%s:%s:%s', CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END,
                           a.privilege_type, a.is_grantable)
               FROM aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a ORDER BY 1) AS acl,
       md5(pg_get_functiondef(p.oid)) AS md5
  FROM pg_proc p
 WHERE p.pronamespace = 'public'::regnamespace
   AND p.proname IN ('settle_sale_payment', 'adjust_inventory_atomic', 'post_purchase_to_ledger', 'edit_sale', 'gl_post_purchase_row', 'post_sale_to_ledger', 'post_client_payment_to_ledger', 'gl_post_purchases', 'reconcile_purchase_money', 'post_supplier_payment_to_ledger', 'gl_post_supplier_payment_row', 'reverse_sales_return', 'write_sale_lines', 'process_sales_return', 'void_sale', 'unvoid_sale');
