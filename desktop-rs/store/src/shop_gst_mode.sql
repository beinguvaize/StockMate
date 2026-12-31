-- The GST way a bill was sold in (EXCLUSIVE, INCLUSIVE, NONE), as the server keeps it from
-- 20270295 on. Empty = the server does not say. A server without the column is not asked for it:
-- see `AWAITED` in sync/src/shop.rs.
ALTER TABLE shop_sales ADD COLUMN "gst_mode" TEXT;
