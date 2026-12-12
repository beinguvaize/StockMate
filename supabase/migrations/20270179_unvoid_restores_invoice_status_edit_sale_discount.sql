-- 20270179_unvoid_restores_invoice_status_edit_sale_discount
--
-- Two follow-ups to 20270178 (invoice follows bill) / PR 338.
--
-- A. Un-void puts back the automatic invoice's real earlier status.
--    20270178 cancelled the automatic invoice ('INV-' || sale id) on void and
--    always wrote 'DRAFT' on un-void. An automatic invoice the owner had
--    ISSUED (or marked PAID) came back as DRAFT. The earlier status cannot be
--    worked out afterwards (automatic invoices are written DRAFT; ISSUED /
--    PAID are later choices of the owner), so it is remembered:
--
--      * new NULLABLE column invoices.status_before_cancel (no default).
--        Nullable on purpose: the shop restore fills columns with
--        jsonb_populate_recordset, so a backup file taken before this column
--        existed restores it as NULL; export_shop_table is SELECT *, so a
--        backup taken after carries it and restores it exactly.
--      * void: status_before_cancel := the status it had, status :=
--        'CANCELLED'. An invoice that was already CANCELLED before the void
--        remembers 'CANCELLED', so un-void leaves it cancelled.
--      * un-void: a CANCELLED automatic invoice gets back
--        COALESCE(status_before_cancel, 'DRAFT') -- DRAFT for invoices
--        cancelled by 20270178 before this fix, which remember nothing --
--        and status_before_cancel is cleared.
--    Still skips while a shop restore runs (is_restoring()). Still writes
--    invoices only, and only the automatic one; GST invoices untouched.
--
-- B. edit_sale takes the discount in the same call.
--    The web saved an edit through edit_sale and then sent a separate
--    UPDATE sales SET discount, whose failure was only logged while the
--    screen said "saved". edit_sale gains p_discount numeric DEFAULT NULL
--    (last parameter) and stores it in the UPDATE it already makes:
--      discount = COALESCE(p_discount, discount)
--    NULL (every existing caller: old queued desktop ops, anything not
--    sending it) leaves the stored discount exactly as it is, i.e. as today.
--    A value is stored as is, the same way the separate update stored it.
--    No calculation changes: edit_sale never read the discount (totals,
--    GST-after-discount and COGS come from p_total_amount / p_items /
--    p_gst_after_discount), and no trigger on sales reads it.
--    Patched as text from the live definition (md5-guarded, anchors must
--    match exactly once; dev and prod prosrc md5 c449a48b...). The new
--    parameter list makes a NEW function, so the old signature is DROPPED
--    here (two overloads would make every call "function is not unique")
--    and the grants of the old one are put back on the new one.
--
-- Depends on 20270178 (the trigger). Books, profit / COGS: not touched.
--
-- ROLLBACK:
--   -- B: put the old edit_sale back (pg_get_functiondef of the new one with
--   --    ', p_discount numeric DEFAULT NULL::numeric' and
--   --    ',\n    discount = COALESCE(p_discount, discount)' removed), then
--   --    DROP FUNCTION public.edit_sale(text,jsonb,numeric,text,text,numeric,text,text,uuid,uuid,boolean,numeric);
--   --    REVOKE ALL ON FUNCTION public.edit_sale(text,jsonb,numeric,text,text,numeric,text,text,uuid,uuid,boolean) FROM PUBLIC, anon;
--   --    GRANT EXECUTE ON FUNCTION public.edit_sale(text,jsonb,numeric,text,text,numeric,text,text,uuid,uuid,boolean) TO authenticated, service_role;
--   --    and restore the web's follow-up discount update (deploy order: web first).
--   -- A: re-run the function body of 20270178, then
--   --    ALTER TABLE public.invoices DROP COLUMN status_before_cancel;
--   --    (remembered statuses are lost; un-void falls back to DRAFT again)

-- ---------------------------------------------------------------------------
-- A. invoices.status_before_cancel + the trigger
-- ---------------------------------------------------------------------------
ALTER TABLE public.invoices ADD COLUMN IF NOT EXISTS status_before_cancel text;

COMMENT ON COLUMN public.invoices.status_before_cancel IS
  'Status of the automatic invoice just before its bill was voided (set by tg_sales_invoice_follows_bill, cleared on un-void). NULL otherwise.';

CREATE OR REPLACE FUNCTION public.tg_sales_invoice_follows_bill()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
-- invoice_follows_bill (20270178); un-void restores the status (20270179)
DECLARE
  v_paid   numeric;
  v_total  numeric;
  v_status text;
BEGIN
  -- A restore puts back exactly what was saved; stand aside.
  IF public.is_restoring() THEN
    RETURN NULL;
  END IF;

  -- delete_sale soft-deletes the bill's invoices itself.
  IF NEW.deleted_at IS NOT NULL THEN
    RETURN NULL;
  END IF;

  -- Voided now: the automatic invoice is cancelled, kept, figures untouched.
  -- It remembers the status it had (CANCELLED if it already was).
  IF NEW.voided_at IS NOT NULL THEN
    IF OLD.voided_at IS NULL THEN
      UPDATE public.invoices
         SET status_before_cancel = status,
             status = 'CANCELLED'
       WHERE tenant_id = NEW.tenant_id
         AND id = 'INV-' || NEW.id
         AND deleted_at IS NULL;
    END IF;
    RETURN NULL;
  END IF;

  -- Un-voided: the automatic invoice gets back the status it had before the
  -- void (DRAFT when nothing was remembered: cancelled before 20270179).
  IF OLD.voided_at IS NOT NULL THEN
    UPDATE public.invoices
       SET status = CASE WHEN status = 'CANCELLED'
                         THEN COALESCE(status_before_cancel, 'DRAFT')
                         ELSE status END,
           status_before_cancel = NULL
     WHERE tenant_id = NEW.tenant_id
       AND id = 'INV-' || NEW.id
       AND deleted_at IS NULL
       AND (status = 'CANCELLED' OR status_before_cancel IS NOT NULL);
  END IF;

  v_paid  := round(COALESCE(NEW."paidAmount", 0)::numeric, 2);
  v_total := round(COALESCE(NEW."totalAmount", 0)::numeric, 2);
  v_status := upper(COALESCE(NEW."paymentStatus", ''));
  IF v_status NOT IN ('PAID', 'PARTIAL', 'UNPAID') THEN
    v_status := CASE WHEN v_paid >= v_total AND v_total > 0 THEN 'PAID'
                     WHEN v_paid > 0 THEN 'PARTIAL'
                     ELSE 'UNPAID' END;
  END IF;

  UPDATE public.invoices
     SET paid_amount = v_paid, payment_status = v_status
   WHERE tenant_id = NEW.tenant_id
     AND (id = 'INV-' || NEW.id OR sale_id = NEW.id)
     AND deleted_at IS NULL
     AND (paid_amount IS DISTINCT FROM v_paid OR payment_status IS DISTINCT FROM v_status);

  RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.tg_sales_invoice_follows_bill() FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- B. edit_sale(..., p_discount numeric DEFAULT NULL)
-- ---------------------------------------------------------------------------
DO $patch$
DECLARE
  v_old text := 'public.edit_sale(text,jsonb,numeric,text,text,numeric,text,text,uuid,uuid,boolean)';
  v_def text;
  a text[][] := ARRAY[
    [E'p_gst_after_discount boolean DEFAULT false)\n RETURNS void',
     E'p_gst_after_discount boolean DEFAULT false, p_discount numeric DEFAULT NULL::numeric)\n RETURNS void'],
    [E'    gst_after_discount = COALESCE(p_gst_after_discount, false)\n  WHERE id = p_id AND tenant_id = v_tenant_id;',
     E'    gst_after_discount = COALESCE(p_gst_after_discount, false),\n    -- 20270179: the discount is saved in this call. NULL (older callers)\n    -- keeps the stored one. Stored as sent; no figure is worked from it.\n    discount = COALESCE(p_discount, discount)\n  WHERE id = p_id AND tenant_id = v_tenant_id;']
  ];
  i int;
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_old::regprocedure)
     <> 'c449a48b9331cb5ea17143c347e52101' THEN
    RAISE EXCEPTION 'edit_sale changed; re-anchor 20270179';
  END IF;
  SELECT pg_get_functiondef(v_old::regprocedure) INTO v_def;
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_def) - length(replace(v_def, a[i][1], ''))) / length(a[i][1]) <> 1 THEN
      RAISE EXCEPTION 'edit_sale anchor % not found exactly once', i;
    END IF;
    v_def := replace(v_def, a[i][1], a[i][2]);
  END LOOP;
  EXECUTE v_def;   -- a new function (new parameter list)
  EXECUTE 'DROP FUNCTION ' || v_old;
END $patch$;

-- The old one's grants: authenticated and service_role, never anon / PUBLIC.
REVOKE ALL ON FUNCTION public.edit_sale(text,jsonb,numeric,text,text,numeric,text,text,uuid,uuid,boolean,numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.edit_sale(text,jsonb,numeric,text,text,numeric,text,text,uuid,uuid,boolean,numeric) TO authenticated, service_role;

DO $check$
BEGIN
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'edit_sale'
        AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'edit_sale must have exactly one signature';
  END IF;
END $check$;

NOTIFY pgrst, 'reload schema';
