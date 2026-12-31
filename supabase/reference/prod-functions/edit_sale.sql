CREATE OR REPLACE FUNCTION public.edit_sale(p_id text, p_items jsonb, p_total_amount numeric, p_payment_method text DEFAULT 'CASH'::text, p_payment_status text DEFAULT 'PAID'::text, p_paid_amount numeric DEFAULT NULL::numeric, p_date text DEFAULT NULL::text, p_shop_id text DEFAULT NULL::text, p_user_id uuid DEFAULT NULL::uuid, p_tenant_id uuid DEFAULT NULL::uuid, p_gst_after_discount boolean DEFAULT false, p_discount numeric DEFAULT NULL::numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- edit_sale_costs_like_process_sale (20270107)
DECLARE
  v_tenant_id UUID; v_user_tenant UUID; v_is_admin BOOLEAN;
  v_sale RECORD; v_loc UUID; v_old RECORD; v_con RECORD; item RECORD;
  v_remaining NUMERIC; v_batch RECORD; v_take NUMERIC;
  v_paid NUMERIC; v_status TEXT; v_outstanding NUMERIC; v_total_rounded NUMERIC;
  v_client_name TEXT; v_eff_date TEXT; v_total_cogs NUMERIC := 0;
  -- receipt_money_respreads (20270233)
  v_rs_client TEXT; v_rs_before JSONB := '{}'::jsonb; v_rs_adv_before NUMERIC := 0; v_rs_keep BOOLEAN := false;
  v_rs_own_before NUMERIC; v_rs_own_after NUMERIC;
  v_rs_coll NUMERIC := 0; v_rs_target NUMERIC; v_rs_o1 NUMERIC; v_rs_olast NUMERIC;
  v_rs_a NUMERIC; v_rs_x NUMERIC; v_rs_r NUMERIC; v_rs_p NUMERIC; v_rs_again BOOLEAN := false;
  v_rs_lockc TEXT; v_rs_lockk BIGINT; v_rs_mk JSONB; v_rs_mk_at TIMESTAMPTZ; v_rs_new JSONB;
BEGIN
  -- caller check (20270209): the login named in p_user_id must be a login of the caller's own shop
  IF p_user_id IS NOT NULL AND NOT public.is_global_admin()
     AND NOT EXISTS (SELECT 1 FROM public.users cc_u
                      WHERE cc_u.id = p_user_id::text AND cc_u.tenant_id = public.current_tenant_id()) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  SELECT tenant_id, (roles @> ARRAY['GLOBAL_ADMIN']::text[]) INTO v_user_tenant, v_is_admin
  FROM public.users WHERE id = p_user_id::text LIMIT 1;
  IF v_user_tenant IS NULL THEN RAISE EXCEPTION 'User not found or has no tenant assignment'; END IF;
  IF p_tenant_id IS NOT NULL AND COALESCE(v_is_admin, FALSE) THEN v_tenant_id := p_tenant_id;
  ELSE v_tenant_id := v_user_tenant; END IF;

  -- 20270233: the client lock(s) before the bill row lock, old and new client
  -- in a fixed order; _fifo_replay_client_payments takes the same lock first,
  -- so an edit and a client payment wait in turn instead of deadlocking.
  SELECT "shopId" INTO v_rs_lockc FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id;
  FOR v_rs_lockk IN
    SELECT DISTINCT hashtextextended('client:' || v_tenant_id::text || ':' || c, 0) AS k
      FROM unnest(ARRAY[v_rs_lockc, p_shop_id]) c WHERE c IS NOT NULL ORDER BY 1
  LOOP
    PERFORM pg_advisory_xact_lock(v_rs_lockk);
  END LOOP;
  SELECT * INTO v_sale FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id FOR UPDATE;
  IF FOUND AND v_sale."shopId" IS DISTINCT FROM v_rs_lockc AND v_sale."shopId" IS NOT NULL THEN
    -- the bill changed client between the read and the row lock (rare)
    PERFORM pg_advisory_xact_lock(hashtextextended('client:' || v_tenant_id::text || ':' || v_sale."shopId", 0));
  END IF;
  IF NOT FOUND THEN RAISE EXCEPTION 'Sale % not found', p_id; END IF;

  -- edit_sale_not_live (20270234): a cancelled (voided) or deleted bill is
  -- not edited. Before this an edit of a voided bill un-voided it and posted
  -- its money again with no audit line; an edit of a deleted bill rewrote
  -- its lines and stock while it stayed deleted.
  IF v_sale.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION USING
      MESSAGE = 'This bill was deleted. It cannot be edited.',
      HINT = 'BILL_NOT_LIVE';
  END IF;
  IF v_sale.voided_at IS NOT NULL OR UPPER(COALESCE(v_sale."paymentStatus", '')) = 'VOIDED' THEN
    RAISE EXCEPTION USING
      MESSAGE = 'This bill is cancelled. Restore it first, then edit.',
      HINT = 'BILL_NOT_LIVE';
  END IF;
  -- 20270234: money taken at the till cannot vanish. A credit bill's paid is
  -- its client's receipts only (_fifo_replay_client_payments), so making a
  -- bill holding till money CREDIT dropped that money from the cash book.
  -- Till money = paid - receipt money - later collections (net). A bill with
  -- later collections is refused by 20270227's guard with its own sentence
  -- (reverse the collection first); this check stands aside for it.
  -- One case is allowed, the same one credit_bill_paid_is_replay_owned
  -- allows: a client's bill paid in full at the till, no receipt money and no
  -- collections, sent with paid 0. The web sends that when a credit sale was
  -- rung up as cash and only the method is corrected.
  IF UPPER(COALESCE(p_payment_method, 'CASH')) = 'CREDIT'
     AND UPPER(COALESCE(v_sale."paymentMethod", 'CASH')) <> 'CREDIT' THEN
    DECLARE
      v_nl_coll NUMERIC;
      v_nl_till NUMERIC;
    BEGIN
      SELECT COALESCE(SUM(CASE WHEN note = 'Collection reversed' THEN -amount ELSE amount END), 0)
        INTO v_nl_coll
        FROM public.account_transactions
       WHERE ref_type = 'SALE' AND ref_id = p_id AND tenant_id = v_tenant_id
         AND note IN ('Collection on sale', 'Collection reversed');
      v_nl_till := ROUND((COALESCE(v_sale."paidAmount", 0) - COALESCE(v_sale.receipt_paid, 0) - v_nl_coll)::numeric, 2);
      IF v_nl_coll <= 0 AND v_nl_till > 0
         AND NOT (COALESCE(p_paid_amount, -1) = 0 AND v_nl_coll = 0 AND COALESCE(v_sale.receipt_paid, 0) = 0
                  AND v_nl_till >= ROUND(COALESCE(v_sale."totalAmount", 0)::numeric, 2)
                  AND p_shop_id IS NOT NULL
                  AND EXISTS (SELECT 1 FROM public.clients WHERE id = p_shop_id AND tenant_id = v_tenant_id)) THEN
        RAISE EXCEPTION USING
          MESSAGE = chr(8377) || to_char(v_nl_till, 'FM999999999990.00')
                    || ' was taken at the till for this bill. A credit bill cannot hold till money: keep it a cash bill'
                    || ' (the rest stays owed), or lower paid by ' || chr(8377) || to_char(v_nl_till, 'FM999999999990.00')
                    || ' first (it goes back to the customer), then make it credit.',
          HINT = 'TILL_MONEY_ON_BILL';
      END IF;
    END;
  END IF;

  -- same_document_waits (20270274): a void that was running has finished. A voided bill has given its
  -- goods back; an edit would take them again and post its money again. (The voided-bill rule.)
  IF v_sale.voided_at IS NOT NULL THEN
    RAISE EXCEPTION USING
      MESSAGE = 'This bill is cancelled. Restore it first, then edit.',
      HINT    = 'BILL_NOT_LIVE';
  END IF;

  -- edit_sale_client_money (20270235): a client's CREDIT bill made non-credit.
  -- Money on a credit bill beyond its own receipts and later collections is
  -- the client's money booked as a payment: what was paid at the counter for
  -- a bill ('CP-' || bill, 20270101) and older unallocated receipts, spread
  -- over the client's credit bills by age. A non-credit bill reads it as till
  -- money: the edit posted it again as a sale row and the client's balance
  -- dropped by it. Decided by the bill's OWN payment first:
  --   a live 'CP-' || this bill exists -> refused, the sentence names it (its
  --     money may sit on an older bill by age, so this bill can show 0);
  --   else money of other payments on the bill -> refused, the sentence names
  --     those payments and the way out (delete them on the client's page).
  -- An unpaid credit bill, a credit bill of no client, and credit -> credit
  -- stay as they were.
  IF UPPER(COALESCE(v_sale."paymentMethod", 'CASH')) = 'CREDIT'
     AND UPPER(COALESCE(p_payment_method, 'CASH')) <> 'CREDIT'
     AND v_sale."shopId" IS NOT NULL
     AND EXISTS (SELECT 1 FROM public.clients WHERE id = v_sale."shopId" AND tenant_id = v_tenant_id) THEN
    DECLARE
      v_cm NUMERIC; v_cm_cp RECORD; v_cm_who TEXT; v_cm_src TEXT; v_cm_ids TEXT; v_cm_n BIGINT;
    BEGIN
      SELECT COALESCE(NULLIF(TRIM(name), ''), 'the client') INTO v_cm_who
        FROM public.clients WHERE id = v_sale."shopId" AND tenant_id = v_tenant_id;
      SELECT id, amount INTO v_cm_cp
        FROM public.client_payments
       WHERE id = 'CP-' || p_id AND tenant_id = v_tenant_id AND deleted_at IS NULL;
      IF FOUND THEN
        RAISE EXCEPTION USING
          MESSAGE = chr(8377) || to_char(v_cm_cp.amount, 'FM999999999990.00')
                    || ' was taken at the counter for this bill and is recorded as a payment from '
                    || v_cm_who || ' (' || v_cm_cp.id || '). Delete that payment on the client''s page first,'
                    || ' then make it a cash bill.',
          HINT = 'CLIENT_MONEY_ON_BILL';
      END IF;
      SELECT ROUND((COALESCE(v_sale."paidAmount", 0) - COALESCE(v_sale.receipt_paid, 0)
                    - COALESCE(SUM(CASE WHEN note = 'Collection reversed' THEN -amount ELSE amount END), 0))::numeric, 2)
        INTO v_cm
        FROM public.account_transactions
       WHERE ref_type = 'SALE' AND ref_id = p_id AND tenant_id = v_tenant_id
         AND note IN ('Collection on sale', 'Collection reversed');
      IF v_cm > 0 THEN
        SELECT string_agg(src, ', ' ORDER BY rn) FILTER (WHERE rn <= 3)
               || CASE WHEN count(*) > 3 THEN ' and ' || (count(*) - 3) || ' more' ELSE '' END,
               string_agg(id, ', ' ORDER BY rn) FILTER (WHERE rn <= 3)
               || CASE WHEN count(*) > 3 THEN ' and ' || (count(*) - 3) || ' more' ELSE '' END,
               count(*)
          INTO v_cm_src, v_cm_ids, v_cm_n
          FROM (SELECT row_number() OVER (ORDER BY cp.date, cp.created_at, cp.id) rn, cp.id,
                       CASE WHEN cp.id LIKE 'CP-%'
                            THEN 'paid at the counter for bill '
                                 || COALESCE((SELECT s.bill_no::text FROM public.sales s
                                               WHERE s.id = substr(cp.id, 4) AND s.tenant_id = v_tenant_id),
                                             substr(cp.id, 4))
                            ELSE 'a receipt' END AS src
                  FROM public.client_payments cp
                 WHERE cp.tenant_id = v_tenant_id AND cp.client_id = v_sale."shopId"
                   AND cp.deleted_at IS NULL AND cp.allocated_to IS NULL) x;
        RAISE EXCEPTION USING
          MESSAGE = chr(8377) || to_char(v_cm, 'FM999999999990.00')
                    || ' on this credit bill is ' || v_cm_who || '''s money from '
                    || CASE WHEN COALESCE(v_cm_n, 0) > 1 THEN 'other payments: ' ELSE 'another payment: ' END
                    || COALESCE(v_cm_src, 'an older payment')
                    || '. It sits here because this is the oldest open credit bill.'
                    || ' A cash bill cannot hold it: keep it a credit bill, or delete '
                    || CASE WHEN COALESCE(v_cm_n, 0) > 1 THEN 'those payments (' ELSE 'that payment (' END
                    || COALESCE(v_cm_ids, '-') || ') on the client''s page first.',
          HINT = 'CLIENT_MONEY_ON_BILL';
      END IF;
    END;
  END IF;
  IF EXISTS (SELECT 1 FROM public.sales_returns WHERE sale_id = p_id AND tenant_id = v_tenant_id) THEN
    RAISE EXCEPTION 'Cannot edit a sale that has returns. Reverse the return first.';
  END IF;
  IF EXISTS (SELECT 1 FROM public.invoices WHERE sale_id = p_id AND tenant_id = v_tenant_id AND id <> 'INV-' || p_id) THEN
    RAISE EXCEPTION 'Sale already converted to a GST invoice. Edit the invoice instead.';
  END IF;

  v_loc := v_sale.location_id;
  -- bill_date_check (20270223): a real date; 2000-01-01 .. today + 1 year only when the date changes; NULL = keep.
  PERFORM public._bill_date_checked(p_date, left(p_date, 10) IS DISTINCT FROM left(v_sale.date, 10));
  v_eff_date := COALESCE(p_date, v_sale.date);

  -- Resolve default warehouse if the original sale had no location.
  -- Must happen BEFORE the reversal loop so inventory_balances is correctly
  -- credited back (the new-items block also resolves this way — both blocks
  -- now use the same location, preventing double-deduction).
  IF v_loc IS NULL THEN
    SELECT id INTO v_loc FROM public.inventory_locations
      WHERE tenant_id = v_tenant_id AND type = 'WAREHOUSE'
      ORDER BY created_at ASC NULLS LAST LIMIT 1;
  END IF;

  -- dispatch_costs_the_bill (20270192): a dispatched bill has its batches and cost too.
  IF COALESCE(v_sale.fulfillment_status, 'FULFILLED') IN ('FULFILLED', 'DISPATCHED') THEN
    -- stock_rows_in_one_order (20270265): the rows of every product on the bill before and after
    -- the edit, then the products, in process_sale's order (20270262). Nothing is counted here.
    -- A row is made only for a product new to the bill: the old lines go back only to rows that exist.
    IF v_loc IS NOT NULL THEN
      DECLARE v_lock text; v_new boolean;
      BEGIN
        FOR v_lock, v_new IN
          SELECT z.id, bool_and(z.is_new) FROM (
            SELECT x.id, false AS is_new FROM jsonb_to_recordset(COALESCE(v_sale.items, '[]'::jsonb)) AS x(id TEXT)
            UNION ALL
            SELECT x.id, true FROM jsonb_to_recordset(p_items) AS x(id TEXT)
          ) z WHERE z.id IS NOT NULL GROUP BY z.id ORDER BY z.id COLLATE "C" LOOP
          IF v_new THEN
            INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
            SELECT v_loc, p.id, 0, v_tenant_id FROM public.products p WHERE p.id = v_lock ON CONFLICT DO NOTHING;
          END IF;
          PERFORM 1 FROM public.inventory_balances WHERE location_id = v_loc AND product_id = v_lock FOR UPDATE;
          PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
        END LOOP;
      END;
    END IF;
    FOR v_old IN SELECT * FROM jsonb_to_recordset(COALESCE(v_sale.items, '[]'::jsonb))
                              AS x(id TEXT, quantity NUMERIC, name TEXT) LOOP
      IF v_loc IS NOT NULL THEN
        UPDATE public.inventory_balances
          SET quantity = COALESCE(quantity,0) + v_old.quantity, updated_at = NOW()
          WHERE location_id = v_loc AND product_id = v_old.id AND tenant_id = v_tenant_id;
      END IF;
      -- products.stock is derived from inventory_balances by trg_sync_product_stock; writing it here deducted the same units a second time.
      INSERT INTO public.movement_log (id, date, product_id, product_name, type, quantity, reason, user_id, tenant_id)
      VALUES (gen_random_uuid()::text, v_eff_date, v_old.id, v_old.name, 'IN', v_old.quantity,
              'Sale edit reversal: ' || p_id, p_user_id::text, v_tenant_id);
    END LOOP;
    FOR v_con IN SELECT * FROM public.sale_batch_consumption WHERE sale_id = p_id AND tenant_id = v_tenant_id LOOP
      UPDATE public.product_batches SET qty_remaining = qty_remaining + v_con.qty_taken, updated_at = NOW()
        WHERE id = v_con.batch_id;
    END LOOP;
    DELETE FROM public.sale_batch_consumption WHERE sale_id = p_id AND tenant_id = v_tenant_id;
  END IF;

  DELETE FROM public.invoices WHERE id = 'INV-' || p_id AND tenant_id = v_tenant_id;

  v_total_rounded := ROUND(COALESCE(p_total_amount, 0), 2);
  IF p_paid_amount IS NOT NULL THEN
    v_paid := GREATEST(0, ROUND(p_paid_amount, 2));
    IF v_paid >= v_total_rounded THEN v_status := 'PAID'; v_paid := v_total_rounded;
    ELSIF v_paid > 0 THEN v_status := 'PARTIAL'; ELSE v_status := 'UNPAID'; END IF;
  ELSE
    v_status := UPPER(COALESCE(p_payment_status, 'PAID'));
    IF v_status = 'PAID' THEN
      v_paid := v_total_rounded;
    ELSE
      -- Caller said nothing about the payment: keep what was already
      -- collected, capped at the new total in case the sale shrank.
      v_paid := LEAST(GREATEST(0, COALESCE(v_sale."paidAmount", 0)), v_total_rounded);
      -- Keep the status honest about the amount we just preserved.
      IF v_paid >= v_total_rounded AND v_total_rounded > 0 THEN v_status := 'PAID';
      ELSIF v_paid > 0 THEN v_status := 'PARTIAL';
      END IF;
    END IF;
  END IF;
  v_outstanding := GREATEST(0, v_total_rounded - v_paid);

  -- credit_bill_paid_is_replay_owned (20270236): a client's CREDIT bill holds
  -- only what the client's payments give it, and the replay
  -- (_fifo_replay_client_payments) decides that: counter payments
  -- ('CP-' || bill) and older receipts spread over credit bills by age, new
  -- receipts on the bills they name or by age. The paid typed on the edit
  -- was written as is, and the sales trigger does not re-spread a credit bill
  -- for a paid change: typed 300 on a bill whose counter money sits on an
  -- older bill counted the 300 twice; typed 0 dropped money the bill held.
  -- Now, against the bill's stored paid (capped at the new total; a bill
  -- made credit by this edit: its client receipt money):
  --   typed above  -> refused, nothing saved: money for a credit bill is a
  --                   payment (Collect payment on the client's page);
  --   typed below  -> the stored paid stays, the rest of the edit saves, and
  --                   app.edit_sale_paid_kept says so (edit_sale's answer
  --                   carries it as paid_kept where it returns one);
  --   equal / none -> the stored paid stays.
  -- A cash (UPI, card) bill made credit while it holds money of its own is
  -- refused after write_sale_lines below, with its own sentence: that money
  -- was taken already, so "take it on the client's page" would book it twice.
  -- The replay sets the paid when the total, date, method or client changes.
  -- A credit bill of no client is unchanged.
  PERFORM set_config('app.edit_sale_paid_kept', '', true);
  IF UPPER(COALESCE(p_payment_method, 'CASH')) = 'CREDIT' AND p_shop_id IS NOT NULL
     AND EXISTS (SELECT 1 FROM public.clients WHERE id = p_shop_id AND tenant_id = v_tenant_id) THEN
    DECLARE
      v_cb_base NUMERIC; v_cb_typed NUMERIC; v_cb_who TEXT;
    BEGIN
      v_cb_base := LEAST(v_total_rounded, GREATEST(0, ROUND((CASE
                     WHEN UPPER(COALESCE(v_sale."paymentMethod", 'CASH')) = 'CREDIT' THEN COALESCE(v_sale."paidAmount", 0)
                     ELSE COALESCE(v_sale.receipt_paid, 0) END)::numeric, 2)));
      IF p_paid_amount IS NOT NULL THEN
        v_cb_typed := LEAST(v_total_rounded, GREATEST(0, ROUND(p_paid_amount, 2)));
        IF v_cb_typed > v_cb_base
           AND (UPPER(COALESCE(v_sale."paymentMethod", 'CASH')) = 'CREDIT'
                OR ROUND((COALESCE(v_sale."paidAmount", 0) - COALESCE(v_sale.receipt_paid, 0))::numeric, 2) <= 0) THEN
          SELECT COALESCE(NULLIF(TRIM(name), ''), 'the client') INTO v_cb_who
            FROM public.clients WHERE id = p_shop_id AND tenant_id = v_tenant_id;
          RAISE EXCEPTION USING
            MESSAGE = 'Money for a credit bill is recorded as a payment. Take the ' || chr(8377)
                      || to_char(v_cb_typed - v_cb_base, 'FM999999999990.00') || ' on '
                      || v_cb_who || '''s page (Collect payment), then edit the bill.',
            HINT = 'CREDIT_PAID_IS_PAYMENTS';
        ELSIF v_cb_typed < v_cb_base THEN
          PERFORM set_config('app.edit_sale_paid_kept', v_cb_base::text, true);
        END IF;
      END IF;
    END;
    v_paid := CASE WHEN UPPER(COALESCE(v_sale."paymentMethod", 'CASH')) = 'CREDIT'
                   THEN LEAST(v_total_rounded, GREATEST(0, ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2)))
                   ELSE 0 END;
    v_status := CASE WHEN v_paid >= v_total_rounded AND v_total_rounded > 0 THEN 'PAID'
                     WHEN v_paid > 0 THEN 'PARTIAL' ELSE 'UNPAID' END;
    v_outstanding := GREATEST(0, v_total_rounded - v_paid);
  END IF;

  -- sale_edit_keeps_collections (20270227): money collected later on this
  -- bill is real; the edit may not take paid below it or make it CREDIT.
  DECLARE
    v_kc_coll  NUMERIC;
    v_kc_floor NUMERIC;
  BEGIN
    SELECT COALESCE(SUM(CASE WHEN note = 'Collection reversed' THEN -amount ELSE amount END), 0) INTO v_kc_coll  -- 20270230
      FROM public.account_transactions
     WHERE ref_type = 'SALE' AND ref_id = p_id AND tenant_id = v_tenant_id
       AND note IN ('Collection on sale', 'Collection reversed');
    IF v_kc_coll > 0 THEN
      -- 20270233: receipt money is the client's; a lower total re-spreads it
      -- (_fifo_replay_client_payments) and the answer says where. No floor.
      v_kc_floor := v_kc_coll;
      -- The edited total is below the money collected: paid is capped at
      -- the total, so no paid figure can meet it. Refund first.
      IF v_total_rounded < v_kc_floor THEN
        RAISE EXCEPTION USING
          MESSAGE = 'PAID_BELOW_COLLECTED: ' || chr(8377) || to_char(v_kc_floor, 'FM999999999990.00')
                    || ' was collected on this bill later, more than the new total '
                    || chr(8377) || to_char(v_total_rounded, 'FM999999999990.00')
                    -- 20270230: only the collections can be reversed here; receipts are the rest.
                    || '. Reverse ' || chr(8377)
                    || to_char(LEAST(v_kc_floor - v_total_rounded, v_kc_coll), 'FM999999999990.00')
                    || ' of that collection first (Reverse collection on this bill)'
                    || ', then edit.',
          HINT = 'PAID_BELOW_COLLECTED';
      END IF;
      IF UPPER(COALESCE(p_payment_method, 'CASH')) = 'CREDIT' OR v_paid < v_kc_floor THEN
        RAISE EXCEPTION USING
          MESSAGE = 'PAID_BELOW_COLLECTED: This bill has ' || chr(8377)
                    || to_char(v_kc_floor, 'FM999999999990.00')
                    || ' collected later; paid cannot go below that'
                    || CASE WHEN UPPER(COALESCE(p_payment_method, 'CASH')) = 'CREDIT'
                            THEN ' and it cannot be made a credit bill.' ELSE '.' END,
          HINT = 'PAID_BELOW_COLLECTED';
      END IF;
    END IF;
  END;

  -- receipt_money_respreads (20270233): a bill holding client receipt money.
  -- Money on the bill = later collections C + receipt money + till money;
  -- own money = till + C.
  -- THE RULE: only a paid the cashier typed moves till money. Received left as
  -- it was, or not sent: own money stays as it was (capped at the total, never
  -- below C), whatever the receipts do; the bill's paid is own money plus the
  -- receipt money the replay puts on it, so it can end above or below the
  -- figure on the form.
  -- A typed P is the bill's total paid, receipts included. X = what C and the
  -- client's receipt money (refitted to the new total by the replay) pay:
  --   X = C + least(A, total - C), A = the receipt money that reaches this
  --   bill when it has room (it does not depend on the bill's own money).
  --   P below X         -> refused; nothing changes.
  --   P below the total -> own money = P - A, in one step.
  --   P = the total     -> own money stays as far as it fits, new till money
  --                        fills what the receipts leave.
  -- Here own money is written as it was with receipt_paid 0; after the UPDATE
  -- one replay refits the receipts and a typed P sets the own money.
  -- An edit that changes none of total, date, method, client or paid (a name,
  -- a line's text, the same edit sent again) is left as the last replay
  -- spread it: no replay.
  -- The same edit sent again (the web queue, a retry after a lost answer):
  -- when a save leaves a paid other than the Received it was sent, it writes a
  -- mark (audit_log SALE_EDIT_PAID_RAISED: typed, -1 for none sent; total,
  -- date, method, client, paid and receipt money after). Once a bill has a
  -- mark, every later save that is not a repeat writes its own, a save as
  -- CREDIT too, so the latest mark is always the bill's newest edit and only
  -- that edit can be a repeat. A send that matches it is that edit again when
  --   * the mark is less than 24 hours old, and
  --   * the stored paid is above the typed figure (receipts filled the bill;
  --     also when it arrives late, a receipt changed since), or
  --     the bill still holds exactly the paid and receipt money the mark says
  --     (receipt money left the bill, nothing happened since).
  -- Then the paid stays, nothing is replayed, the answer says same_edit. Else
  -- the typed figure is a real one (a receipt was deleted, the cashier took
  -- cash). The jsonb comparisons cast nothing: a malformed mark is no mark.
  -- Not told apart (it needs an id sent with each edit): the same figure typed
  -- on purpose right after the save that marked it, also when the receipt that
  -- save moved to another bill was deleted in between. It reads as a repeat.
  SELECT al.metadata, al.created_at INTO v_rs_mk, v_rs_mk_at
    FROM public.audit_log al
   WHERE al.entity_type = 'sale' AND al.entity_id = p_id AND al.tenant_id = v_tenant_id
     AND al.action = 'SALE_EDIT_PAID_RAISED' AND al.deleted_at IS NULL
     AND jsonb_typeof(al.metadata->'typed') = 'number'
     AND jsonb_typeof(al.metadata->'total') = 'number'
   ORDER BY al.created_at DESC, al.id DESC LIMIT 1;
  IF p_paid_amount IS NOT NULL AND p_shop_id IS NOT NULL
     AND ROUND(p_paid_amount, 2) <> ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2)
     AND v_total_rounded = ROUND(COALESCE(v_sale."totalAmount", 0)::numeric, 2)
     AND v_eff_date IS NOT DISTINCT FROM v_sale.date
     AND UPPER(COALESCE(p_payment_method, 'CASH')) = UPPER(COALESCE(v_sale."paymentMethod", 'CASH'))
     AND p_shop_id IS NOT DISTINCT FROM v_sale."shopId"
     AND v_rs_mk_at > now() - interval '24 hours'
     AND v_rs_mk->'typed' = to_jsonb(ROUND(p_paid_amount, 2))
     AND v_rs_mk->'total' = to_jsonb(v_total_rounded)
     AND (COALESCE(v_sale."paidAmount", 0) > ROUND(p_paid_amount, 2)
          OR (v_rs_mk->'paid_after' = to_jsonb(ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2))
              AND v_rs_mk->'receipt_after' = to_jsonb(ROUND(COALESCE(v_sale.receipt_paid, 0)::numeric, 2))))
     AND v_rs_mk->>'date' IS NOT DISTINCT FROM v_eff_date
     AND UPPER(v_rs_mk->>'method') = UPPER(COALESCE(p_payment_method, 'CASH'))
     AND v_rs_mk->>'client' IS NOT DISTINCT FROM p_shop_id THEN
    v_rs_again := true;
    v_paid := ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2);
    v_status := CASE WHEN v_paid >= v_total_rounded THEN 'PAID' WHEN v_paid > 0 THEN 'PARTIAL' ELSE 'UNPAID' END;
    v_outstanding := GREATEST(0, v_total_rounded - v_paid);
  END IF;
  IF COALESCE(v_sale.receipt_paid, 0) > 0
     AND UPPER(COALESCE(p_payment_method, 'CASH')) <> 'CREDIT'
     AND p_shop_id IS NOT DISTINCT FROM v_sale."shopId"
     AND NOT (v_total_rounded = ROUND(COALESCE(v_sale."totalAmount", 0)::numeric, 2)
              AND v_eff_date IS NOT DISTINCT FROM v_sale.date
              AND UPPER(COALESCE(p_payment_method, 'CASH')) = UPPER(COALESCE(v_sale."paymentMethod", 'CASH'))
              AND v_paid = ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2)) THEN
    v_rs_keep := true;
    SELECT GREATEST(0, COALESCE(SUM(CASE WHEN note = 'Collection reversed' THEN -amount ELSE amount END), 0))
      INTO v_rs_coll
      FROM public.account_transactions
     WHERE ref_type = 'SALE' AND ref_id = p_id AND tenant_id = v_tenant_id
       AND note IN ('Collection on sale', 'Collection reversed');
    v_rs_own_before := GREATEST(0, ROUND((COALESCE(v_sale."paidAmount", 0) - v_sale.receipt_paid)::numeric, 2));
    IF p_paid_amount IS NOT NULL
       AND ROUND(p_paid_amount, 2) <> ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2) THEN
      v_rs_target := LEAST(v_total_rounded, GREATEST(0, ROUND(p_paid_amount, 2)));
    END IF;
    v_paid := LEAST(v_total_rounded, GREATEST(v_rs_coll, v_rs_own_before));
    v_rs_o1 := v_paid;
    v_status := CASE WHEN v_paid >= v_total_rounded THEN 'PAID' WHEN v_paid > 0 THEN 'PARTIAL' ELSE 'UNPAID' END;
    v_outstanding := GREATEST(0, v_total_rounded - v_paid);
  ELSIF COALESCE(v_sale.receipt_paid, 0) > 0
        AND UPPER(COALESCE(p_payment_method, 'CASH')) <> 'CREDIT'
        AND p_shop_id IS NOT DISTINCT FROM v_sale."shopId" THEN
    -- unchanged: the answer still says the bill's own money (no change)
    v_rs_own_before := GREATEST(0, ROUND((COALESCE(v_sale."paidAmount", 0) - v_sale.receipt_paid)::numeric, 2));
    v_rs_own_after := v_rs_own_before;
  END IF;

  PERFORM public.write_sale_lines(p_id, v_tenant_id, p_items);
  -- credit_bill_paid_is_replay_owned (20270236): a bill holding money of its
  -- own (till money, later collections: paid less client receipts) is not made
  -- credit: a credit bill holds only the client's payments, so that money left
  -- the cash book, whatever was typed. One case stays allowed: a bill paid in
  -- full at the till, sent with paid 0. That is what the web sends when a
  -- credit sale was rung up as cash and only the method is corrected.
  -- Here, after sale_edit_keeps_collections' check (later collections: its
  -- sentence wins when it is applied); a refusal rolls the whole edit back.
  IF UPPER(COALESCE(p_payment_method, 'CASH')) = 'CREDIT'
     AND UPPER(COALESCE(v_sale."paymentMethod", 'CASH')) <> 'CREDIT' AND p_shop_id IS NOT NULL
     AND EXISTS (SELECT 1 FROM public.clients WHERE id = p_shop_id AND tenant_id = v_tenant_id) THEN
    DECLARE
      v_cb_own NUMERIC := ROUND((COALESCE(v_sale."paidAmount", 0) - COALESCE(v_sale.receipt_paid, 0))::numeric, 2);
      v_cb_coll NUMERIC;
    BEGIN
      SELECT COALESCE(SUM(CASE WHEN note = 'Collection reversed' THEN -amount ELSE amount END), 0) INTO v_cb_coll
        FROM public.account_transactions
       WHERE ref_type = 'SALE' AND ref_id = p_id AND tenant_id = v_tenant_id
         AND note IN ('Collection on sale', 'Collection reversed');
      IF v_cb_own > 0
         AND NOT (COALESCE(p_paid_amount, -1) = 0 AND v_cb_coll = 0 AND COALESCE(v_sale.receipt_paid, 0) = 0
                  AND v_cb_own >= ROUND(COALESCE(v_sale."totalAmount", 0)::numeric, 2)) THEN
        RAISE EXCEPTION USING
          MESSAGE = chr(8377) || to_char(v_cb_own, 'FM999999999990.00')
                    || CASE WHEN v_cb_coll > 0 THEN ' was already collected on this bill.'
                            ELSE ' was already taken at the counter on this bill.' END
                    || ' A credit bill cannot hold counter money: keep the payment method as it is (the rest stays owed).'
                    || CASE WHEN v_cb_coll > 0 THEN ''
                            ELSE ' Only if the money was given back: save the bill with Received 0 first, then make it credit.' END,
          HINT = 'TILL_MONEY_ON_BILL';
      END IF;
    END;
  END IF;

  -- sale_edit_is_not_a_collection (20270225): post_sale_to_ledger reposts, never a collection.
  -- receipt_money_respreads (20270233): where the client's receipt money sat
  -- before the edit (bills, and what no bill held: the advance).
  v_rs_client := v_sale."shopId";
  IF v_rs_client IS NOT NULL THEN
    SELECT COALESCE(jsonb_object_agg(s.id, ROUND(s.receipt_paid::numeric, 2)), '{}'::jsonb) INTO v_rs_before
      FROM public.sales s
     WHERE s.tenant_id = v_tenant_id AND s."shopId" = v_rs_client
       AND s.deleted_at IS NULL AND s.voided_at IS NULL AND COALESCE(s.receipt_paid, 0) <> 0;
    SELECT COALESCE(SUM(GREATEST(0, cp.amount - COALESCE((SELECT SUM((e->>'amount')::numeric)
                                                       FROM jsonb_array_elements(cp.allocated_to) e), 0))), 0)
      INTO v_rs_adv_before
      FROM public.client_payments cp
     WHERE cp.tenant_id = v_tenant_id AND cp.client_id = v_rs_client
       AND cp.deleted_at IS NULL AND cp.allocated_to IS NOT NULL;
  END IF;
  -- edit_sale runs the replay itself below (once); the sales trigger
  -- stands aside for this bill until then.
  IF v_rs_keep THEN PERFORM set_config('app.sale_edit_replay', p_id, true); END IF;
  PERFORM set_config('app.sale_edit', 'on', true);
  UPDATE public.sales SET items = p_items, "totalAmount" = v_total_rounded,
    "paymentMethod" = p_payment_method, "paymentStatus" = v_status, "paidAmount" = v_paid,
    "shopId" = p_shop_id, date = v_eff_date,
    receipt_paid = CASE WHEN v_rs_keep THEN 0 ELSE receipt_paid END,  -- 20270233
    gst_after_discount = COALESCE(p_gst_after_discount, false),
    -- 20270179: the discount is saved in this call. NULL (older callers)
    -- keeps the stored one. Stored as sent; no figure is worked from it.
    discount = COALESCE(p_discount, discount)
  WHERE id = p_id AND tenant_id = v_tenant_id;
  PERFORM set_config('app.sale_edit', '', true);

  -- dispatch_costs_the_bill (20270192): a dispatched bill has its batches and cost too.
  IF COALESCE(v_sale.fulfillment_status, 'FULFILLED') IN ('FULFILLED', 'DISPATCHED') THEN
    FOR item IN SELECT * FROM jsonb_to_recordset(p_items)
                             AS x(id TEXT, quantity NUMERIC, name TEXT) LOOP
      IF v_loc IS NOT NULL THEN
        INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
        VALUES (v_loc, item.id, 0, v_tenant_id)
        ON CONFLICT DO NOTHING;
        UPDATE public.inventory_balances
          SET quantity = GREATEST(0, quantity - item.quantity), updated_at = NOW()
          WHERE location_id = v_loc AND product_id = item.id AND tenant_id = v_tenant_id;
        -- first_stock_at_once (20270262): as in process_sale (20270261), never save a
        -- bill that takes no stock because the row is filed under another shop.
        IF NOT FOUND AND EXISTS (SELECT 1 FROM public.inventory_balances
             WHERE location_id = v_loc AND product_id = item.id) THEN
          RAISE EXCEPTION 'The stock record of % at this place is filed under another shop, so the bill was not saved.', COALESCE(item.name, item.id)
            USING HINT = 'STOCK_ROW_OF_ANOTHER_SHOP';
        END IF;
      END IF;
      -- products.stock is derived from inventory_balances by trg_sync_product_stock; writing it here deducted the same units a second time.
      INSERT INTO public.movement_log (id, date, product_id, product_name, type, quantity, reason, user_id, tenant_id)
      VALUES (gen_random_uuid()::text, v_eff_date, item.id, item.name, 'OUT', item.quantity,
              'Sale edit: ' || p_id, p_user_id::text, v_tenant_id);
      v_remaining := item.quantity;
      FOR v_batch IN SELECT id, qty_remaining, unit_cost FROM public.product_batches
        WHERE tenant_id = v_tenant_id AND product_id = item.id AND deleted_at IS NULL AND qty_remaining > 0
        -- Same order as process_sale: earliest expiry first.
        ORDER BY expiry_date ASC NULLS LAST, received_date ASC NULLS LAST, created_at ASC LOOP
        EXIT WHEN v_remaining <= 0;
        v_take := LEAST(v_batch.qty_remaining, v_remaining);
        v_total_cogs := v_total_cogs + v_take * COALESCE(v_batch.unit_cost, 0);
        INSERT INTO public.sale_batch_consumption (id, tenant_id, sale_id, product_id, batch_id, qty_taken, unit_cost)
        VALUES (gen_random_uuid(), v_tenant_id, p_id, item.id, v_batch.id, v_take, v_batch.unit_cost);
        UPDATE public.product_batches SET qty_remaining = qty_remaining - v_take, updated_at = NOW()
          WHERE id = v_batch.id;
        v_remaining := v_remaining - v_take;
      END LOOP;

      -- Same fallback as process_sale: units no batch covers are costed at
      -- the product's current cost price, not at zero.
      IF v_remaining > 0 THEN
        v_total_cogs := v_total_cogs + v_remaining *
          COALESCE((SELECT "costPrice" FROM public.products
                    WHERE id = item.id AND tenant_id = v_tenant_id), 0);
      END IF;
    END LOOP;
    UPDATE public.sales SET "totalCogs" = v_total_cogs WHERE id = p_id AND tenant_id = v_tenant_id;
  END IF;

  -- 20270233: one replay refits the client's receipts to the bill as written
  -- above (own money as it was); the sales trigger stands aside for this bill
  -- (app.sale_edit_replay), so a save runs the replay once. Received left as
  -- it was or not sent: that is the answer, no till money moves. Only a paid
  -- typed below the total on a bill the receipts filled needs a second pass
  -- (own money at C) to learn A.
  IF v_rs_keep THEN
    PERFORM public._fifo_replay_client_payments(v_tenant_id, v_rs_client);
    SELECT ROUND(COALESCE(receipt_paid, 0)::numeric, 2) INTO v_rs_r
      FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id;
    v_rs_olast := v_rs_o1;
    IF v_rs_target IS NULL THEN
      v_rs_own_after := v_rs_o1;
    ELSE
      IF v_rs_o1 + v_rs_r < v_total_rounded THEN
        v_rs_a := v_rs_r;
      ELSIF v_rs_o1 > v_rs_coll AND v_rs_target < v_total_rounded THEN
        -- second pass: own money at C, to learn A.
        PERFORM set_config('app.sale_edit', 'on', true);
        UPDATE public.sales
           SET "paidAmount" = v_rs_coll, receipt_paid = 0,
               "paymentStatus" = CASE WHEN v_rs_coll >= v_total_rounded THEN 'PAID'
                                      WHEN v_rs_coll > 0 THEN 'PARTIAL' ELSE 'UNPAID' END
         WHERE id = p_id AND tenant_id = v_tenant_id;
        PERFORM set_config('app.sale_edit', '', true);
        PERFORM public._fifo_replay_client_payments(v_tenant_id, v_rs_client);
        SELECT ROUND(COALESCE(receipt_paid, 0)::numeric, 2) INTO v_rs_r
          FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id;
        v_rs_olast := v_rs_coll;
        IF v_rs_coll + v_rs_r < v_total_rounded THEN v_rs_a := v_rs_r; END IF;
      END IF;
      -- A unknown here means the receipts fill the bill: X = the total.
      v_rs_x := CASE WHEN v_rs_a IS NULL THEN v_total_rounded ELSE v_rs_coll + v_rs_a END;
      IF v_rs_target < v_rs_x THEN
        RAISE EXCEPTION USING
          MESSAGE = 'PAID_BELOW_COLLECTED: Client receipts and collections already pay '
                    || chr(8377) || to_char(v_rs_x, 'FM999999999990.00')
                    || ' on this bill; Received cannot be below '
                    || chr(8377) || to_char(v_rs_x, 'FM999999999990.00') || '.',
          HINT = 'PAID_BELOW_COLLECTED';
      END IF;
      -- A unknown and P accepted: P is the total and the receipts fill what
      -- the own money leaves, so the own money stays.
      v_rs_own_after := CASE WHEN v_rs_a IS NULL THEN v_rs_o1 ELSE v_rs_target - v_rs_a END;
    END IF;
    IF v_rs_own_after <> v_rs_olast THEN
      -- The receipts keep the spread the last pass gave (it is A, and it fits
      -- beside the new own money): write the till.
      PERFORM set_config('app.sale_edit', 'on', true);
      UPDATE public.sales
         SET "paidAmount" = v_rs_own_after + v_rs_r, receipt_paid = v_rs_r,
             "paymentStatus" = CASE WHEN v_rs_own_after + v_rs_r >= v_total_rounded THEN 'PAID'
                                    WHEN v_rs_own_after + v_rs_r > 0 THEN 'PARTIAL' ELSE 'UNPAID' END
       WHERE id = p_id AND tenant_id = v_tenant_id;
      PERFORM set_config('app.sale_edit', '', true);
      PERFORM public._recalc_outstanding_for_client(v_tenant_id, v_rs_client);
    END IF;
    PERFORM set_config('app.sale_edit_replay', '', true);
  END IF;
  -- The mark ('sent again' above): written when the paid stored is not the
  -- Received that was sent (receipt money came to the bill or left it), and by
  -- every later save of a bill that has one. Not written twice for the same
  -- edit while the first one still counts.
  SELECT ROUND("paidAmount"::numeric, 2), ROUND(COALESCE(receipt_paid, 0)::numeric, 2)
    INTO v_rs_p, v_rs_r
    FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id;
  v_rs_new := jsonb_build_object('typed', COALESCE(ROUND(p_paid_amount, 2), -1), 'total', v_total_rounded, 'date', v_eff_date,
                                 'method', UPPER(COALESCE(p_payment_method, 'CASH')), 'client', p_shop_id,
                                 'paid_after', v_rs_p, 'receipt_after', v_rs_r);
  IF NOT v_rs_again
     AND (v_rs_mk IS NOT NULL
          OR (p_paid_amount IS NOT NULL AND p_shop_id IS NOT NULL
              AND UPPER(COALESCE(p_payment_method, 'CASH')) <> 'CREDIT'
              AND v_rs_p <> LEAST(v_total_rounded, ROUND(p_paid_amount, 2))))
     AND NOT COALESCE(v_rs_mk = v_rs_new AND v_rs_mk_at > now() - interval '24 hours', false) THEN
    INSERT INTO public.audit_log (tenant_id, actor_id, actor_email, action, entity_type, entity_id, summary, metadata, created_at)
    SELECT v_tenant_id, au.id, au.email, 'SALE_EDIT_PAID_RAISED', 'sale', p_id,
           'Bill edit: ' || COALESCE('Received ' || chr(8377) || to_char(ROUND(p_paid_amount, 2), 'FM999999999990.00'), 'no Received')
             || ' sent; with client receipts the bill''s paid is ' || chr(8377) || to_char(v_rs_p, 'FM999999999990.00'),
           v_rs_new, clock_timestamp()
      FROM (SELECT 1) one LEFT JOIN auth.users au ON au.id = auth.uid();
  END IF;
  -- (also a walk-in bill given a client by this edit: the client's advance may
  -- have come onto it)
  IF p_shop_id IS NOT NULL
     AND UPPER(COALESCE(p_payment_method, 'CASH')) <> 'CREDIT' THEN
    SELECT "paymentStatus" INTO v_status FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id;
    v_paid := v_rs_p;
    v_outstanding := GREATEST(0, v_total_rounded - v_paid);
  END IF;

  -- invoice_for_paid_named_bills (20270176): every bill of a named client
  -- keeps its invoice, paid or not. The soft DELETE above left the old row
  -- in place; bring it back with the edited figures (its number and
  -- delivery fields stay).
  IF p_shop_id IS NOT NULL
     AND (v_outstanding > 0
          OR EXISTS (SELECT 1 FROM public.clients
                      WHERE id = p_shop_id AND tenant_id = v_tenant_id)) THEN
    SELECT name INTO v_client_name FROM public.clients WHERE id = p_shop_id AND tenant_id = v_tenant_id;
    INSERT INTO public.invoices (id, tenant_id, invoice_number, client_id, client_name, sale_id,
      invoice_date, grand_total, paid_amount, payment_status, items, created_at, delivery_status)
    VALUES ('INV-' || p_id, v_tenant_id,
      'INV-' || lpad((COALESCE((SELECT count(*)+1 FROM public.invoices WHERE tenant_id=v_tenant_id),1))::text, 4, '0'),
      p_shop_id, COALESCE(v_client_name, 'Walk-in'), p_id, v_eff_date, v_total_rounded, v_paid, v_status, p_items, NOW(),
      CASE WHEN v_outstanding > 0 THEN 'PENDING' END)
    ON CONFLICT (id) DO UPDATE
      SET deleted_at     = NULL,
          client_id      = EXCLUDED.client_id,
          client_name    = EXCLUDED.client_name,
          invoice_date   = EXCLUDED.invoice_date,
          grand_total    = EXCLUDED.grand_total,
          paid_amount    = EXCLUDED.paid_amount,
          payment_status = EXCLUDED.payment_status,
          items          = EXCLUDED.items
      WHERE public.invoices.tenant_id = v_tenant_id;
  END IF;

  -- receipt_money_respreads (20270233): the answer says what receipt money
  -- this bill holds now and where any difference went (other bills by id,
  -- or the client's advance). The re-spread itself is the replay's
  -- (_fifo_replay_client_payments).
  DECLARE
    v_rs_after JSONB := '{}'::jsonb; v_rs_adv_after NUMERIC := 0; v_rs_moved JSONB;
    v_rs_was NUMERIC := ROUND(COALESCE(v_sale.receipt_paid, 0)::numeric, 2); v_rs_now NUMERIC;
  BEGIN
    SELECT ROUND(COALESCE(receipt_paid, 0)::numeric, 2) INTO v_rs_now
      FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id;
    IF v_rs_client IS NOT NULL THEN
      SELECT COALESCE(jsonb_object_agg(s.id, ROUND(s.receipt_paid::numeric, 2)), '{}'::jsonb) INTO v_rs_after
        FROM public.sales s
       WHERE s.tenant_id = v_tenant_id AND s."shopId" = v_rs_client
         AND s.deleted_at IS NULL AND s.voided_at IS NULL AND COALESCE(s.receipt_paid, 0) <> 0;
      SELECT COALESCE(SUM(GREATEST(0, cp.amount - COALESCE((SELECT SUM((e->>'amount')::numeric)
                                                         FROM jsonb_array_elements(cp.allocated_to) e), 0))), 0)
        INTO v_rs_adv_after
        FROM public.client_payments cp
       WHERE cp.tenant_id = v_tenant_id AND cp.client_id = v_rs_client
         AND cp.deleted_at IS NULL AND cp.allocated_to IS NOT NULL;
    END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object('sale_id', k, 'amount', d) ORDER BY k), '[]'::jsonb)
      INTO v_rs_moved
      FROM (SELECT k, ROUND(COALESCE((v_rs_after->>k)::numeric, 0) - COALESCE((v_rs_before->>k)::numeric, 0), 2) d
              FROM (SELECT jsonb_object_keys(v_rs_before) k UNION SELECT jsonb_object_keys(v_rs_after)) ks) x
     WHERE k <> p_id AND d <> 0;
    IF v_rs_was <> COALESCE(v_rs_now, 0) THEN
      INSERT INTO public.audit_log (tenant_id, actor_id, actor_email, action, entity_type, entity_id, summary, metadata)
      SELECT v_tenant_id, au.id, au.email, 'RECEIPT_MONEY_MOVED', 'sale', p_id,
             'Bill edit moved ' || chr(8377) || to_char(v_rs_was - COALESCE(v_rs_now, 0), 'FM999999999990.00')
               || ' of client receipt money',
             jsonb_build_object('client_id', v_rs_client, 'receipt_before', v_rs_was, 'receipt_after', v_rs_now,
                                'moved_to', v_rs_moved, 'advance_change', ROUND(v_rs_adv_after - v_rs_adv_before, 2),
                                'actor', auth.uid())
        FROM (SELECT 1) one LEFT JOIN auth.users au ON au.id = auth.uid();
    END IF;
    RETURN jsonb_build_object(
      'sale_id', p_id, 'client_id', v_rs_client,
      'same_edit', v_rs_again,  -- a repeat of the last edit: the paid stayed as it is
      'receipt_before', v_rs_was, 'receipt_after', COALESCE(v_rs_now, 0),
      'receipt_moved', ROUND(v_rs_was - COALESCE(v_rs_now, 0), 2),
      'moved_to', v_rs_moved,
      'advance_change', ROUND(v_rs_adv_after - v_rs_adv_before, 2),
      -- own money (till + later collections): before, after, cut (change
      -- given back to the customer) or added (new till money). Null when
      -- the bill held no receipt money (the plain edit rule applied).
      'own_before', v_rs_own_before, 'own_after', v_rs_own_after,
      'own_reduced', CASE WHEN v_rs_own_before IS NOT NULL THEN GREATEST(0, v_rs_own_before - v_rs_own_after) END,
      'own_added', CASE WHEN v_rs_own_before IS NOT NULL THEN GREATEST(0, v_rs_own_after - v_rs_own_before) END,
      -- a client's credit bill whose typed paid was below its stored paid:
      -- the stored paid it kept (credit_bill_paid_is_replay_owned sets it; null otherwise).
      'paid_kept', NULLIF(COALESCE(current_setting('app.edit_sale_paid_kept', true), ''), '')::numeric);
  END;
END;
$function$
