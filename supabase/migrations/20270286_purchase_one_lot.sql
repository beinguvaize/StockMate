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
-- puts the date on the lot that line has, and adds nothing. process_purchase sends no expiry
-- date, and opening stock, adjustments, production and returns name no purchase: for them it
-- is not even called. It stands aside while a restore runs (app.restoring).
--
-- purchase_id is the purchase LINE, not the bill (the bill is purchases.bill_id), so two
-- lines of one product on one bill each keep their own lot and their own date.
--
-- What it does, by the lots that line has:
--   * one: the date goes on it, whatever its quantity. The phone always sends
--     the whole line, so another quantity means the purchase was edited meanwhile;
--   * two or more (from before this file): nothing is added. The date is written only when
--     exactly one of them has no date and no dated lot has its quantity. Otherwise the
--     undated one is the twin of a dated one, or it is not clear which lot is meant;
--   * the purchase was deleted, or is for another product now: nothing is added and nothing
--     is written. A lot with nothing on the shelf is worse than a lost date;
--   * the purchase is not there (not saved yet, or being saved at this instant): the same
--     error the foreign key gives, before the row is written. The foreign key alone looks
--     later than this trigger, so a purchase saved in between got a second lot. Sent again,
--     the date lands;
--   * the purchase is there and never had a lot: the row goes in, as it does today.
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
  v_all   int;       -- lots of this purchase line, removed ones too
  v_own   boolean;   -- this very row is there (it came before this trigger did)
  v_lots  uuid[];    -- the live ones of this product
  v_lot   uuid;
  v_dead  boolean;
  v_other boolean;
BEGIN
  -- Called only for a row with a purchase and an expiry date (the trigger's WHEN).
  IF COALESCE(current_setting('app.restoring', true), '') = 'on' THEN
    RETURN NEW;
  END IF;

  FOR i IN 1..2 LOOP
    SELECT count(*), COALESCE(bool_or(id = NEW.id), false),
           array_agg(id) FILTER (WHERE deleted_at IS NULL AND product_id = NEW.product_id)
      INTO v_all, v_own, v_lots
      FROM public.product_batches
     WHERE tenant_id = NEW.tenant_id AND purchase_id = NEW.purchase_id;
    EXIT WHEN v_all > 0;

    SELECT deleted_at IS NOT NULL, linked_product_id IS DISTINCT FROM NEW.product_id
      INTO v_dead, v_other
      FROM public.purchases WHERE id = NEW.purchase_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING
        ERRCODE = 'foreign_key_violation',
        MESSAGE = 'insert or update on table "product_batches" violates foreign key constraint "product_batches_purchase_id_fkey"',
        DETAIL  = format('Key (purchase_id)=(%s) is not present in table "purchases".', NEW.purchase_id),
        SCHEMA = 'public', TABLE = 'product_batches', CONSTRAINT = 'product_batches_purchase_id_fkey';
    END IF;
    IF v_dead OR v_other THEN
      RETURN NULL;
    END IF;
    -- The purchase is there: read its lots once more, it may have come just now.
  END LOOP;

  IF v_all = 0 THEN
    RETURN NEW;
  END IF;

  IF v_own THEN
    v_lot := NEW.id;
  ELSIF cardinality(v_lots) = 1 THEN
    v_lot := v_lots[1];
  ELSE
    SELECT min(b.id::text)::uuid INTO v_lot
      FROM public.product_batches b
     WHERE b.id = ANY (v_lots) AND b.expiry_date IS NULL
    HAVING count(*) = 1
       AND NOT EXISTS (SELECT 1 FROM public.product_batches d
                        WHERE d.id = ANY (v_lots) AND d.expiry_date IS NOT NULL
                          AND d.qty_received = min(b.qty_received));
  END IF;

  -- The conditions again: a delete or an edit may have got there first.
  UPDATE public.product_batches
     SET expiry_date = NEW.expiry_date,
         manufacturing_date = COALESCE(NEW.manufacturing_date, manufacturing_date)
   WHERE id = v_lot AND deleted_at IS NULL
     AND tenant_id = NEW.tenant_id AND purchase_id = NEW.purchase_id AND product_id = NEW.product_id;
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
