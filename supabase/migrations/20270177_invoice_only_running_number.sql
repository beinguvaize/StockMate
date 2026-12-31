-- Invoice only: a running number per shop, MB-0001, MB-0002, ... (Dec 2026)
-- ============================================================================
--
-- DEV ONLY so far (tiywdsbaymrnqmlkxupj). Not applied to production.
--
-- Before this, an "Invoice only" document (estimates row, doc_type
-- MANUAL_INVOICE, status ACCEPTED) was numbered on the device as
-- MB-<time in base 36>. The owner asked for running numbers. Two devices must
-- never get the same one, so the server gives it.
--
-- What this adds:
--   create_invoice_only(p_id text, p_doc jsonb) RETURNS jsonb
--     SECURITY DEFINER, the caller's own shop only (current_tenant_id()).
--     Inserts the estimates row with the next number of the shop's 'MB-'
--     series and returns { id, estimate_number, created }.
--     - Number: invoice_counters, series 'MB-', fy 'ALL' (the table the INV-
--       and bill series already use; 'MB-' / 'ALL' collides with neither:
--       issue_invoice_number keys its series by financial year, the bill
--       series start with 'BILL:'). Each call raises the counter to at least
--       the highest MB-<digits> the shop already has (deleted rows included),
--       so the first number is above any existing MB-NNNN, and a number a
--       restore brought back is never issued again.
--     - Two saves at once: a per-shop advisory lock, one number each.
--     - Resend: p_id is made once per document on the device and sent again
--       on a retry. A row with that id already in this shop is answered with
--       its own number (created = false): no second row, no number burned.
--       An id that belongs to another shop is refused.
--     - doc_type and status are fixed here (MANUAL_INVOICE / ACCEPTED): this
--       function makes nothing else.
--   estimates_invoice_only_number_unique: a partial unique index over
--     (tenant_id, estimate_number) for MANUAL_INVOICE rows numbered
--     MB-<digits>. Created only when no shop already has such a duplicate
--     (otherwise a NOTICE says so and the lock above is the only guard).
--
-- Untouched:
--   - Old MB-<time> rows keep their numbers. Nothing is renumbered or
--     rewritten.
--   - No trigger is added, so shop restore (app.restoring) puts every row back
--     with its stored number exactly. restore_shop already keeps the higher
--     invoice_counters value; the max() above covers a counter that is behind.
--   - No column is added; no existing function's parameters change, so there
--     is no old overload to drop.
--   - Quotation / proforma / challan numbering (client side) is unchanged.
--
-- Known limit: a legacy MB-<base 36> number made only of digits (about 1 in
-- 30,000) would be read as a running number and the shop's series would
-- continue above it. Still unique; just a jump.
--
-- Rollback (no data to undo; rows made by it are ordinary estimates rows):
--   DROP FUNCTION IF EXISTS public.create_invoice_only(text, jsonb);
--   DROP INDEX IF EXISTS public.estimates_invoice_only_number_unique;
--   -- optional, the counters only:
--   -- DELETE FROM public.invoice_counters WHERE series = 'MB-' AND fy = 'ALL';
--   and ship a web build that numbers on the device again.

CREATE OR REPLACE FUNCTION public.create_invoice_only(p_id text, p_doc jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant   uuid := public.current_tenant_id();
  v_existing public.estimates%ROWTYPE;
  v_max      bigint;
  v_n        bigint;
  v_number   text;
  v_doc      jsonb := COALESCE(p_doc, '{}'::jsonb);
BEGIN
  IF v_tenant IS NULL OR auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_id IS NULL OR btrim(p_id) = '' OR length(p_id) > 80 THEN
    RAISE EXCEPTION 'INVOICE_ONLY_INVALID: a document id is required' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF jsonb_typeof(v_doc) <> 'object' THEN
    RAISE EXCEPTION 'INVOICE_ONLY_INVALID: the document must be an object' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF NULLIF(btrim(v_doc->>'client_name'), '') IS NULL THEN
    RAISE EXCEPTION 'INVOICE_ONLY_INVALID: an invoice needs the customer''s name' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF v_doc ? 'items' AND jsonb_typeof(v_doc->'items') <> 'array' THEN
    RAISE EXCEPTION 'INVOICE_ONLY_INVALID: items must be a list' USING ERRCODE = 'invalid_parameter_value';
  END IF;

  -- One number at a time per shop.
  PERFORM pg_advisory_xact_lock(hashtextextended('invoice_only_number:' || v_tenant::text, 0));

  -- A resend: the row is there, answer with its number.
  SELECT * INTO v_existing FROM public.estimates WHERE id = p_id;
  IF FOUND THEN
    IF v_existing.tenant_id IS DISTINCT FROM v_tenant THEN
      RAISE EXCEPTION 'INVOICE_ONLY_INVALID: that document id is already used' USING ERRCODE = 'unique_violation';
    END IF;
    RETURN jsonb_build_object('id', v_existing.id, 'estimate_number', v_existing.estimate_number, 'created', false);
  END IF;

  SELECT COALESCE(max(substr(e.estimate_number, 4)::bigint), 0) INTO v_max
    FROM public.estimates e
   WHERE e.tenant_id = v_tenant AND e.doc_type = 'MANUAL_INVOICE'
     AND e.estimate_number ~ '^MB-[0-9]{1,15}$';

  INSERT INTO public.invoice_counters (tenant_id, series, fy, last_number, updated_at)
  VALUES (v_tenant, 'MB-', 'ALL', v_max + 1, now())
  ON CONFLICT (tenant_id, series, fy)
  DO UPDATE SET last_number = GREATEST(public.invoice_counters.last_number, v_max) + 1,
                updated_at  = now()
  RETURNING last_number INTO v_n;

  v_number := 'MB-' || CASE WHEN v_n < 10000 THEN lpad(v_n::text, 4, '0') ELSE v_n::text END;

  INSERT INTO public.estimates (
    id, tenant_id, doc_type, status, estimate_number, estimate_date,
    client_id, client_name, client_gstin, client_address, client_phone,
    place_of_supply, is_interstate, items,
    taxable_amount, tax_total, cgst_amount, sgst_amount, igst_amount,
    discount_total, round_off, grand_total, notes
  ) VALUES (
    p_id, v_tenant, 'MANUAL_INVOICE', 'ACCEPTED', v_number,
    COALESCE(NULLIF(v_doc->>'estimate_date', ''), to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD')),
    NULLIF(v_doc->>'client_id', ''), btrim(v_doc->>'client_name'), NULLIF(v_doc->>'client_gstin', ''),
    NULLIF(v_doc->>'client_address', ''), NULLIF(v_doc->>'client_phone', ''),
    NULLIF(v_doc->>'place_of_supply', ''), COALESCE((v_doc->>'is_interstate')::boolean, false),
    COALESCE(v_doc->'items', '[]'::jsonb),
    COALESCE((v_doc->>'taxable_amount')::numeric, 0), COALESCE((v_doc->>'tax_total')::numeric, 0),
    COALESCE((v_doc->>'cgst_amount')::numeric, 0), COALESCE((v_doc->>'sgst_amount')::numeric, 0),
    COALESCE((v_doc->>'igst_amount')::numeric, 0), COALESCE((v_doc->>'discount_total')::numeric, 0),
    COALESCE((v_doc->>'round_off')::numeric, 0), COALESCE((v_doc->>'grand_total')::numeric, 0),
    NULLIF(v_doc->>'notes', '')
  );

  RETURN jsonb_build_object('id', p_id, 'estimate_number', v_number, 'created', true);
END
$function$;

REVOKE ALL ON FUNCTION public.create_invoice_only(text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_invoice_only(text, jsonb) TO authenticated, service_role;

DO $idx$
BEGIN
  IF EXISTS (
    SELECT 1 FROM public.estimates
     WHERE doc_type = 'MANUAL_INVOICE' AND estimate_number ~ '^MB-[0-9]{1,15}$'
     GROUP BY tenant_id, estimate_number HAVING count(*) > 1
  ) THEN
    RAISE NOTICE 'estimates_invoice_only_number_unique not created: a shop already has a repeated MB-<digits> number';
  ELSE
    CREATE UNIQUE INDEX IF NOT EXISTS estimates_invoice_only_number_unique
      ON public.estimates (tenant_id, estimate_number)
      WHERE doc_type = 'MANUAL_INVOICE' AND estimate_number ~ '^MB-[0-9]{1,15}$';
  END IF;
END
$idx$;

NOTIFY pgrst, 'reload schema';
