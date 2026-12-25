-- ============================================================================
-- HOLD: COST GROUND, ONLY ON THE OWNER'S WORD. Do not apply before that.
--
-- A purchase line keeps one stock lot when its expiry date arrives on its own
-- ============================================================================
--
-- process_purchase writes the lot of a purchase line (product_batches), without an expiry
-- date. The web then puts the date on that lot. The phone sends the date as a second lot
-- with the same quantity, so the same goods stand in two open lots: the shelf count is
-- right, but the average cost and the cost of later sales are worked out over goods that
-- are not there, and editing the purchase is refused ("has 2 batches").
--
-- With this trigger, an inserted row that carries an expiry date and names a purchase line
-- which already has its lot puts the date on that lot, and adds nothing.
--
-- When it acts. ALL of these must hold; otherwise the insert goes on as it does today:
--   * no restore is running (app.restoring);
--   * the new row names a purchase and has an expiry date (process_purchase sends none, and
--     opening stock, adjustments, production and returns name no purchase);
--   * that purchase line has exactly ONE live lot of the same product and shop, and it was
--     received in the same quantity. None, two or more, or another quantity: not guessed at.
-- purchase_id is the purchase LINE, not the bill (the bill is purchases.bill_id), so two
-- lines of one product on one bill each keep their own lot and their own date.
--
-- Sent again: the date is written again and nothing else, so a lot that was sold from is
-- not set back to full. If the phone's own lot is already there from before this file (a
-- row with the same id), only its date is written; that old second lot is not repaired here.
--
-- The lot keeps what process_purchase wrote: quantity, cost (line total / quantity),
-- received date, supplier. The unit price typed on the phone, which on a GST bill can
-- differ from that cost, is not used. A production date comes along if one is sent.
--
-- SECURITY INVOKER on purpose: the date is written with the rights of whoever inserts, so
-- row level security keeps it inside their shop.
--
-- Not changed: any function, any existing row, any other insert. No column is added.
-- Run twice: the same result.
-- Undo: supabase/tests/purchase_one_lot_undo.sql
-- Test: supabase/tests/purchase_one_lot_local.sh
-- ============================================================================

SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.tg_purchase_one_lot()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path TO 'public'
AS $$
DECLARE
  v_lots uuid[];
  v_same boolean;
BEGIN
  -- Called only for a row with a purchase and an expiry date (the trigger's WHEN).
  IF COALESCE(current_setting('app.restoring', true), '') = 'on' THEN
    RETURN NEW;
  END IF;

  -- Sent again, and this very row is there (it came before this trigger did).
  UPDATE public.product_batches
     SET expiry_date = NEW.expiry_date,
         manufacturing_date = COALESCE(NEW.manufacturing_date, manufacturing_date)
   WHERE id = NEW.id AND tenant_id = NEW.tenant_id
     AND purchase_id = NEW.purchase_id AND product_id = NEW.product_id;
  IF FOUND THEN
    RETURN NULL;
  END IF;

  SELECT array_agg(id), bool_and(qty_received = NEW.qty_received)
    INTO v_lots, v_same
    FROM public.product_batches
   WHERE tenant_id = NEW.tenant_id AND purchase_id = NEW.purchase_id
     AND product_id = NEW.product_id AND deleted_at IS NULL;
  IF cardinality(v_lots) IS DISTINCT FROM 1 OR v_same IS NOT TRUE THEN
    RETURN NEW;
  END IF;

  UPDATE public.product_batches
     SET expiry_date = NEW.expiry_date,
         manufacturing_date = COALESCE(NEW.manufacturing_date, manufacturing_date)
   WHERE id = v_lots[1];
  -- Seen but not allowed to be changed: as today.
  IF NOT FOUND THEN
    RETURN NEW;
  END IF;
  RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.tg_purchase_one_lot() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_purchase_one_lot ON public.product_batches;
CREATE TRIGGER trg_purchase_one_lot
  BEFORE INSERT ON public.product_batches
  FOR EACH ROW
  WHEN (NEW.purchase_id IS NOT NULL AND NEW.expiry_date IS NOT NULL)
  EXECUTE FUNCTION public.tg_purchase_one_lot();
