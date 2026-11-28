-- Deleting a supplier payment removes that payment and nothing else
-- ============================================================================
--
-- THE BUG
-- delete_supplier_payment (production body recorded in
-- 20261130_record_supplier_payment_functions.sql, md5 d0540dbe...) found "the
-- rest of the handover" by string alone:
--
--   v_root := strip '-APPn', then strip a trailing '-N'
--   delete every live row WHERE id = v_root OR id LIKE v_root || '-%'
--
-- The web's payPurchase (pay one bill) made ids SUPP-<base36 ms>-<0..999>.
-- Such an id is a whole payment, but the rule read it as slice N of
-- SUPP-<ms>. So deleting SUPP-T-12 also deleted, in the same tenant:
--   * every other payPurchase made in the same millisecond (SUPP-T-845),
--     which happens when the desktop offline queue records a multi-line bill
--     payment in one loop; and
--   * a legacy paySupplier payment SUPP-T (old paySupplier used exactly
--     SUPP-<ms>) and all its slices SUPP-T-1, SUPP-T-2 ... on other bills.
-- Each one had its bill's paid_amount reduced and the supplier balance raised.
-- edit_supplier_payment calls this function, so editing one of them did the
-- same and then re-paid only the edited amount: the others' money vanished.
-- LIKE also treats '_' in an id as a wildcard.
--
-- THE FIX
-- The handed-in id must exist, live, in the caller's tenant (exact match).
-- Its root is climbed one step at a time, and each step must be proven by a
-- real row, not by the shape of the id:
--   '-APPn' -> parent   only apply_supplier_advances writes -APPn, and the
--                       parent (the advance) must exist for the same supplier;
--   '-N'    -> parent   the parent must exist for the same supplier AND carry
--                       the same created_at. settle_supplier_payment writes all
--                       slices of one handover in one statement, so they share
--                       now(); two separate payments never do.
-- The rows reversed are the root plus its proven slices (same supplier,
-- '-N' slices with the root's created_at, '-APPn' children of either),
-- compared with left()/substr(), never LIKE.
--
-- For a slice of a genuine split payment the result is unchanged (the whole
-- handover is reversed, which is what the ledger shows and the dialog says).
-- For a payPurchase id, only that one row goes.
--
-- Same signature (uuid, text), RETURNS numeric, VOLATILE, SECURITY DEFINER,
-- search_path=public. CREATE OR REPLACE keeps the existing grants
-- (postgres, authenticated, service_role). edit_supplier_payment is not
-- touched: it reads the exact row first and then calls this.
--
-- New ids: payPurchase now uses newSupplierPaymentId() (no trailing -digits).
-- Existing rows are not changed.

CREATE OR REPLACE FUNCTION public.delete_supplier_payment(p_tenant_id uuid, p_payment_id text)
 RETURNS numeric
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_self    record;
  v_root    text;
  v_root_at timestamptz;
  v_cur_at  timestamptz;
  v_parent  text;
  v_par     record;
  v_total   numeric := 0;
  r         record;
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  -- The exact row the button was on.
  SELECT id, supplier_id, created_at INTO v_self
    FROM public.supplier_payments
   WHERE tenant_id = p_tenant_id AND id = p_payment_id AND deleted_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Payment % not found, or already deleted', p_payment_id;
  END IF;

  v_root    := v_self.id;
  v_cur_at  := v_self.created_at;

  -- Step 1: '-APPn' -> the advance it was taken from (any state: a fully used
  -- advance is soft-deleted, its allocations are not).
  IF v_root ~ '-APP[0-9]+$' THEN
    v_parent := regexp_replace(v_root, '-APP[0-9]+$', '');
    SELECT id, created_at INTO v_par FROM public.supplier_payments
     WHERE tenant_id = p_tenant_id AND id = v_parent AND supplier_id = v_self.supplier_id;
    IF FOUND THEN
      v_root   := v_par.id;
      v_cur_at := v_par.created_at;
    END IF;
  END IF;

  -- Step 2: '-N' -> the first row of the same settle_supplier_payment call.
  IF v_root ~ '-[0-9]+$' THEN
    v_parent := regexp_replace(v_root, '-[0-9]+$', '');
    SELECT id, created_at INTO v_par FROM public.supplier_payments
     WHERE tenant_id = p_tenant_id AND id = v_parent AND supplier_id = v_self.supplier_id;
    IF FOUND AND v_par.created_at IS NOT DISTINCT FROM v_cur_at THEN
      v_root := v_par.id;
    END IF;
  END IF;

  SELECT created_at INTO v_root_at FROM public.supplier_payments
   WHERE tenant_id = p_tenant_id AND id = v_root;

  FOR r IN
    SELECT sp.id, sp.amount, sp.supplier_id, sp.purchase_id
      FROM public.supplier_payments sp
     WHERE sp.tenant_id = p_tenant_id
       AND sp.deleted_at IS NULL
       AND sp.supplier_id = v_self.supplier_id
       AND (
             sp.id = v_root
          OR sp.id = v_self.id
          OR ( left(sp.id, length(v_root) + 1) = v_root || '-'
               AND (
                     -- root-N: a slice of the same statement
                     ( substr(sp.id, length(v_root) + 2) ~ '^[0-9]+$'
                       AND sp.created_at IS NOT DISTINCT FROM v_root_at )
                     -- root-APPn: allocation of the root as an advance
                  OR substr(sp.id, length(v_root) + 2) ~ '^APP[0-9]+$'
                     -- root-N-APPn: allocation of a proven slice
                  OR ( substr(sp.id, length(v_root) + 2) ~ '^[0-9]+-APP[0-9]+$'
                       AND EXISTS (
                         SELECT 1 FROM public.supplier_payments s2
                          WHERE s2.tenant_id = p_tenant_id
                            AND s2.id = regexp_replace(sp.id, '-APP[0-9]+$', '')
                            AND s2.supplier_id = v_self.supplier_id
                            AND s2.created_at IS NOT DISTINCT FROM v_root_at ) )
                   ) )
           )
     FOR UPDATE
  LOOP
    UPDATE public.supplier_payments SET deleted_at = now()
     WHERE id = r.id AND tenant_id = p_tenant_id;

    IF r.purchase_id IS NOT NULL THEN
      UPDATE public.purchases
         SET paid_amount = GREATEST(0, COALESCE(paid_amount, 0) - r.amount),
             updated_at  = now()
       WHERE id = r.purchase_id AND tenant_id = p_tenant_id;
    END IF;

    UPDATE public.suppliers
       SET balance = COALESCE(balance, 0) + r.amount, updated_at = now()
     WHERE id = r.supplier_id AND tenant_id = p_tenant_id;

    v_total := v_total + r.amount;
  END LOOP;

  IF v_total = 0 THEN
    RAISE EXCEPTION 'Payment % not found, or already deleted', p_payment_id;
  END IF;

  RETURN v_total;
END $function$
;
