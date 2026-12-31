CREATE OR REPLACE FUNCTION public.unvoid_sale(p_id text, p_paid_amount numeric DEFAULT NULL::numeric, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_sale     RECORD;
  item       RECORD;
  v_location UUID;
BEGIN
  SELECT * INTO v_sale FROM public.sales WHERE id = p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Sale % not found', p_id; END IF;
  IF v_sale.voided_at IS NULL THEN
    UPDATE public.sales
       SET "paymentStatus" = 'PAID',
           "paidAmount"    = COALESCE(p_paid_amount, v_sale."totalAmount")
     WHERE id = p_id;
    RETURN;
  END IF;

  SELECT id INTO v_location FROM public.inventory_locations
   WHERE tenant_id = v_sale.tenant_id AND type = 'WAREHOUSE'
   ORDER BY created_at ASC NULLS LAST LIMIT 1;

  FOR item IN
    SELECT si.product_id AS pid, COALESCE(si.quantity, 0) AS qty, si.product_name AS name
      FROM public.sale_items si
     WHERE si.sale_id = p_id AND si.deleted_at IS NULL
     ORDER BY si.line_no
  LOOP
    IF v_location IS NOT NULL AND item.pid IS NOT NULL THEN
      INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
      VALUES (v_location, item.pid, 0, v_sale.tenant_id)
      ON CONFLICT (location_id, product_id, tenant_id) DO NOTHING;

      UPDATE public.inventory_balances
         SET quantity   = GREATEST(0, quantity - item.qty),
             updated_at = NOW()
       WHERE location_id = v_location
         AND product_id  = item.pid
         AND tenant_id   = v_sale.tenant_id;
    END IF;

    -- products.stock is derived from inventory_balances by trg_sync_product_stock; a second writer here double-counted the movement.

    INSERT INTO public.movement_log (
      id, date, product_id, product_name, type, quantity, reason, user_id, tenant_id
    ) VALUES (
      gen_random_uuid()::text,
      to_char(NOW(), 'YYYY-MM-DD'),
      item.pid, item.name, 'OUT', item.qty,
      'Unvoid sale: ' || p_id,
      COALESCE(p_user_id::text, v_sale."bookedBy"),
      v_sale.tenant_id
    );
  END LOOP;

  UPDATE public.sales
     SET voided_at      = NULL,
         void_reason    = NULL,
         -- status is cleared too. void_sale sets status = 'VOIDED' and this
         -- did not undo it, so an un-voided sale had its stock and its payment
         -- restored while the general ledger went on excluding it -- every
         -- ledger reader tests status. The sale came back to life everywhere
         -- except the books. Latent, not active: no production sale is
         -- currently in that state.
         status         = NULL,
         "paymentStatus" = 'PAID',
         "paidAmount"    = COALESCE(p_paid_amount, "totalAmount")
   WHERE id = p_id;
END;
$function$
