-- ==============================================================
-- 20270251: an out-of-state customer's invoice says so
-- ==============================================================
-- The printed invoice shows IGST when invoices.is_interstate is true, else
-- CGST + SGST. Nothing set it for an invoice made from a bill: not the
-- automatic one (process_sale, edit_sale) nor the GST invoice
-- (convert_sale_to_invoice). A customer in another state got a paper with
-- CGST + SGST while GSTR-1 / GSTR-3B (gst_outward_rows) counted the same bill
-- as IGST.
--
-- After: a trigger on invoices sets is_interstate for an invoice that belongs
-- to a bill, by the return's own rule: the shop's state and the customer's
-- state are both known and differ. The customer's state is the client's, else
-- the place of supply on the invoice, else the one saved on the bill.
--   * on insert, and when the invoice moves to another client;
--   * never when the invoice saved its own CGST / SGST / IGST split, or was
--     inserted already marked out of state;
--   * never while a shop restore runs.
--
-- The mark only. No amount is written, so the return keeps reading the bill's
-- lines and its figures do not move. Existing invoices are not repaired.
--
-- Undo:
--   DROP TRIGGER IF EXISTS trg_invoices_out_of_state ON public.invoices;
--   DROP FUNCTION IF EXISTS public.tg_invoices_out_of_state();

SET lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.tg_invoices_out_of_state()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_shop     text;
  v_customer text;
BEGIN
  IF public.is_restoring() THEN RETURN NEW; END IF;
  IF NEW.sale_id IS NULL
     OR COALESCE(NEW.cgst_amount, 0) + COALESCE(NEW.sgst_amount, 0) + COALESCE(NEW.igst_amount, 0) <> 0 THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'INSERT' THEN
    IF NEW.is_interstate THEN RETURN NEW; END IF;
  ELSIF NEW.client_id IS NOT DISTINCT FROM OLD.client_id THEN
    RETURN NEW;
  END IF;

  SELECT g.state INTO v_shop FROM public.gst_shop_settings(NEW.tenant_id) g;
  -- The same order gst_outward_rows (party.pstate) uses once the bill is saved.
  SELECT lower(btrim(COALESCE(NULLIF(btrim(c.state), ''), NULLIF(btrim(NEW.place_of_supply), ''),
                              NULLIF(btrim(s."customerInfo"->>'state'), ''), '')))
    INTO v_customer
    FROM public.sales s
    LEFT JOIN public.clients c ON c.id = COALESCE(NEW.client_id, s."shopId") AND c.tenant_id = s.tenant_id
   WHERE s.id = NEW.sale_id AND s.tenant_id = NEW.tenant_id;

  NEW.is_interstate := COALESCE(v_shop <> '' AND v_customer <> '' AND v_customer <> v_shop, false);
  RETURN NEW;
END $$;

REVOKE ALL ON FUNCTION public.tg_invoices_out_of_state() FROM PUBLIC, anon, authenticated;

COMMENT ON FUNCTION public.tg_invoices_out_of_state() IS
  'Marks a bill''s invoice out of state (IGST on paper) by the rule gst_outward_rows uses (20270251).';

DROP TRIGGER IF EXISTS trg_invoices_out_of_state ON public.invoices;
CREATE TRIGGER trg_invoices_out_of_state
  BEFORE INSERT OR UPDATE OF client_id ON public.invoices
  FOR EACH ROW EXECUTE FUNCTION public.tg_invoices_out_of_state();
