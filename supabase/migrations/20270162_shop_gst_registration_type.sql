-- The shop's GST registration: regular, composition or unregistered
-- ============================================================================
--
-- Before (read 6 Dec 2026): business_profile has no gst_registration_type.
-- Every place that needs it (process_purchase, purchase_line_tax_verdict,
-- get_gstr3b_inward on the server; gstDocument.resolveRegistrationType on the
-- web; the phone) reads it through to_jsonb(bp) ->> 'gst_registration_type',
-- which is NULL while the column is missing, and then falls back to:
--   tax_mode NONE, or no GSTIN  -> UNREGISTERED
--   otherwise                   -> REGULAR
-- So a composition shop cannot be told apart from a regular one: it is
-- treated as REGULAR, shown GST fields on purchase bills and counted ITC it
-- cannot claim.
--
-- After: the column exists, NULL for every shop (so every shop resolves
-- exactly as it did before), and settable to REGULAR, COMPOSITION or
-- UNREGISTERED from Settings > Business (web) or the phone. The readers above
-- already take it when it is set; none of them changes here.
--
-- Nothing is backfilled: NULL means "decide from tax_mode and GSTIN", which is
-- today's answer for every shop.
--
-- Restore: a backup taken before this column existed restores it as NULL,
-- which is the same answer as today.
--
-- Rollback (only while no shop has set it):
--   ALTER TABLE public.business_profile DROP COLUMN gst_registration_type;

DO $guard$
BEGIN
  IF to_regclass('public.business_profile') IS NULL THEN
    RAISE EXCEPTION 'public.business_profile does not exist';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
               AND table_name = 'business_profile' AND column_name = 'gst_registration_type') THEN
    RAISE EXCEPTION 'business_profile.gst_registration_type already exists: this migration has run, or something else added it';
  END IF;
END
$guard$;

ALTER TABLE public.business_profile
  ADD COLUMN gst_registration_type text
  CONSTRAINT business_profile_gst_registration_type_check
  CHECK (gst_registration_type IS NULL OR gst_registration_type IN ('REGULAR', 'COMPOSITION', 'UNREGISTERED'));

COMMENT ON COLUMN public.business_profile.gst_registration_type IS
  'REGULAR, COMPOSITION or UNREGISTERED. NULL: decided from tax_mode and gst_no (NONE or no GSTIN is UNREGISTERED, else REGULAR). Only a REGULAR shop claims input tax credit and costs stock before GST (20270163).';

-- ── what was meant is what landed ───────────────────────────────────────────
DO $post$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
                   AND table_name = 'business_profile' AND column_name = 'gst_registration_type'
                   AND data_type = 'text' AND is_nullable = 'YES' AND column_default IS NULL) THEN
    RAISE EXCEPTION 'business_profile.gst_registration_type is not a nullable text column with no default';
  END IF;
  IF EXISTS (SELECT 1 FROM public.business_profile WHERE gst_registration_type IS NOT NULL) THEN
    RAISE EXCEPTION 'a shop already has a registration type set: nothing should be backfilled';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'business_profile_gst_registration_type_check'
                   AND conrelid = 'public.business_profile'::regclass
                   AND pg_get_constraintdef(oid) LIKE '%COMPOSITION%') THEN
    RAISE EXCEPTION 'the registration type check constraint is missing';
  END IF;
END
$post$;
