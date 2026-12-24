-- md5(pg_get_functiondef) of the functions in snapshot_before.sql whose body
-- applied-migrations.txt replaced, as the harness produces them. Production
-- must hash the same, or the pending migrations' guards are not testing what
-- production holds. "checked" = compared with production (by the Director,
-- read-only); "local" = not yet compared: check before relying on it.
-- Delete a row when the reference is re-captured.
CREATE TABLE harness.applied_md5 (proname text, md5 text, provenance text);
INSERT INTO harness.applied_md5 VALUES
  ('reverse_sales_return',            '15db9dbb407c99414ed6b640d3470d76', 'checked 2026-12-06 (prod_today.sql: 20270114 + 20270146 shop check)'),
  ('process_sales_return',            '2fa8dd4f4dbaadcd9ea70f09e54bf5a7', 'checked 2026-12-06 (prod_today.sql: 20270117 + 20270146 shop check)'),
  ('void_sale',                       '122cd14ae4d8e8d98e9cacf1d807650e', 'checked 2026-12-06 (prod_today.sql: 20270116 + 20270146 shop check)'),
  ('unvoid_sale',                     'd127eab83a74497209cea9b456aa06f1', 'checked 2026-12-06 (prod_today.sql: 20270116 + 20270146 shop check)'),
  ('gl_post_purchase_row',            '0cf522bd2981e027c7cfb12cc50624bb', 'checked 2026-12-06 (20270108..12)'),
  ('gl_post_purchases',               'a06d01c580d58ca24a5a26ceb9a2006f', 'checked 2026-12-06 (20270108..12)'),
  ('gl_post_supplier_payment_row',    '60632d5b020350da1d63061e5a88ae8b', 'checked 2026-12-06 (20270108..12)'),
  ('post_client_payment_to_ledger',   'ee0caecffff8b51e44339f20624dce58', 'checked 2026-12-06 (20270109)'),
  ('post_purchase_to_ledger',         '5ef6d2647d26bc738b6116fd6806ea15', 'checked 2026-12-06 (20270108..12)'),
  ('post_sale_to_ledger',             'd180002878651863b8ee9627669ef312', 'checked 2026-12-06 (20270109)'),
  ('post_supplier_payment_to_ledger', '7087e7a185e87b10b084448153796670', 'checked 2026-12-06 (20270109)'),
  ('reconcile_purchase_money',        '137d56d6064b82c413b81b96bdf909e5', 'checked 2026-12-06 (20270108..12)'),
  ('write_sale_lines',                '46e283466e77f9dfe9e9916c716a2dc1', 'checked 2026-12-06 (20270116)');
