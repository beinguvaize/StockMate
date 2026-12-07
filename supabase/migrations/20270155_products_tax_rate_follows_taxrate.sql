-- 20270155: products."taxRate" is the one tax rate; tax_rate follows it.
--
-- PREPARED, NOT APPLIED. Waits for the owner.
--
-- Why
--   products carries two rate columns. "taxRate" is written by every app
--   writer (web form, import, quick-create, bulk_add_products, phone form,
--   phone purchase screen) and is the only one any bill reads (web cart,
--   phone cart, process_sale/write_sale_lines via the items JSON, purchases,
--   estimates). tax_rate is never written by any app: it is the column
--   default 18 on every product. No SQL function reads products.tax_rate.
--   Checked on prod, read-only: every sale line of the last 60 days on a
--   product where the two disagree stored the "taxRate" value, none the
--   tax_rate value.
--
-- So this changes NO bill. It removes a trap: a future reader that picks
-- tax_rate (or a `tax_rate ?? taxRate` fallback in the wrong order) would
-- charge 18% on goods that are 0/5/12/28.
--
-- What it does
--   1. Snapshot (id, tenant_id, tax_rate, updated_at) of every product
--      where tax_rate IS DISTINCT FROM "taxRate"  ->  snap.products_tax_rate_20270155.
--   2. tax_rate := "taxRate" on those rows.
--   3. DROP DEFAULT 18 on tax_rate.
--   4. BEFORE INSERT OR UPDATE trigger: NEW.tax_rate := NEW."taxRate".
--      Guarded by is_restoring() like every shop-table trigger (a restore
--      writes rows exactly as saved).
--
-- Triggers that fire on step 2: trg_set_updated_at only (bumps updated_at,
-- so phones re-download about 194 product rows once). No ledger, GL, stock,
-- cost or balance trigger exists on products.
--
-- Size at preparation time (prod, read-only): 194 products in 4 tenants,
-- all "taxRate" X vs tax_rate 18. Refuses above 1000 rows.
--
-- Undo (one statement, then drop the trigger and put the default back):
--   UPDATE public.products p SET tax_rate = b.tax_rate
--     FROM snap.products_tax_rate_20270155 b
--    WHERE p.id = b.id AND p.tenant_id = b.tenant_id;
--   DROP TRIGGER IF EXISTS trg_products_tax_rate_follows ON public.products;
--   ALTER TABLE public.products ALTER COLUMN tax_rate SET DEFAULT 18;

DO $pre$
DECLARE n int;
BEGIN
  IF public.is_restoring() THEN
    RAISE EXCEPTION '20270155 refused: a shop restore is running';
  END IF;
  SELECT count(*) INTO n FROM public.products
   WHERE tax_rate IS DISTINCT FROM "taxRate";
  IF n > 1000 THEN
    RAISE EXCEPTION '20270155 refused: % products differ, expected about 194', n;
  END IF;
  -- Guard: nothing in SQL may read products.tax_rate as a rate source.
  IF EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace ns ON ns.oid = p.pronamespace
     WHERE ns.nspname = 'public'
       AND p.prosrc ~* 'products[^;]*\mtax_rate\M'
       AND p.prosrc !~* 'purchase'
       AND p.proname <> 'products_tax_rate_follows'
  ) THEN
    RAISE NOTICE '20270155: a function mentions products and tax_rate; re-check before applying';
  END IF;
END
$pre$;

CREATE SCHEMA IF NOT EXISTS snap;

CREATE TABLE snap.products_tax_rate_20270155 AS
SELECT id, tenant_id, tax_rate, "taxRate" AS taxrate_at_snapshot, updated_at, now() AS taken_at
  FROM public.products
 WHERE tax_rate IS DISTINCT FROM "taxRate";

INSERT INTO snap.registry (table_name, reason, row_count, expires_at)
SELECT 'products_tax_rate_20270155',
       'before 20270155: products.tax_rate set to "taxRate" (undo source)',
       count(*), NULL
  FROM snap.products_tax_rate_20270155;

UPDATE public.products
   SET tax_rate = "taxRate"
 WHERE tax_rate IS DISTINCT FROM "taxRate";

ALTER TABLE public.products ALTER COLUMN tax_rate DROP DEFAULT;

COMMENT ON COLUMN public.products.tax_rate IS
  'Mirror of "taxRate", kept by trg_products_tax_rate_follows. Do not read or write; use "taxRate".';

CREATE OR REPLACE FUNCTION public.products_tax_rate_follows()
RETURNS trigger LANGUAGE plpgsql AS $fn$
BEGIN
  IF public.is_restoring() THEN
    RETURN NEW;
  END IF;
  NEW.tax_rate := NEW."taxRate";
  RETURN NEW;
END
$fn$;

DROP TRIGGER IF EXISTS trg_products_tax_rate_follows ON public.products;
CREATE TRIGGER trg_products_tax_rate_follows
  BEFORE INSERT OR UPDATE ON public.products
  FOR EACH ROW EXECUTE FUNCTION public.products_tax_rate_follows();

DO $post$
DECLARE left_over int; snapped int; moved int;
BEGIN
  SELECT count(*) INTO left_over FROM public.products
   WHERE tax_rate IS DISTINCT FROM "taxRate";
  IF left_over <> 0 THEN
    RAISE EXCEPTION '20270155 post: % products still differ', left_over;
  END IF;
  SELECT count(*) INTO snapped FROM snap.products_tax_rate_20270155;
  -- "taxRate" itself must not have moved on any snapped row.
  SELECT count(*) INTO moved
    FROM snap.products_tax_rate_20270155 b
    JOIN public.products p ON p.id = b.id AND p.tenant_id = b.tenant_id
   WHERE p."taxRate" IS DISTINCT FROM b.taxrate_at_snapshot;
  IF moved <> 0 THEN
    RAISE EXCEPTION '20270155 post: "taxRate" changed on % rows', moved;
  END IF;
  RAISE NOTICE '20270155 done: % products now carry tax_rate = "taxRate"', snapped;
END
$post$;
