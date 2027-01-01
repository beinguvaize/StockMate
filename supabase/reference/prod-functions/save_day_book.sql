CREATE OR REPLACE FUNCTION public.save_day_book(p_tenant_id uuid, p_action text, p_date date, p_op_id text, p_location_id uuid DEFAULT '00000000-0000-0000-0000-000000000000'::uuid, p_opening numeric DEFAULT NULL::numeric, p_closing numeric DEFAULT NULL::numeric, p_physical numeric DEFAULT NULL::numeric, p_total_sales numeric DEFAULT NULL::numeric, p_total_expenses numeric DEFAULT NULL::numeric, p_note text DEFAULT NULL::text, p_seen text DEFAULT NULL::text, p_count_cleared boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  c_all    constant uuid := '00000000-0000-0000-0000-000000000000';
  v_loc    uuid := COALESCE(p_location_id, c_all);
  v_date   text := to_char(p_date, 'YYYY-MM-DD');
  v_txn    text := 'DCV-' || md5(p_tenant_id::text || ':' || p_op_id);
  v_day    public.day_book;
  v_diff   numeric;
  v_new    boolean;
  v_acc    public.accounts;
  v_acc_id text;
  v_seen   text;
  v_total  numeric;
  v_late   numeric;
  v_before numeric;
  v_carry  numeric;
  v_drawer text;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = '42501';
  END IF;
  IF p_date IS NULL OR COALESCE(p_op_id, '') = '' OR p_action IS NULL OR p_action NOT IN ('OPENING', 'COUNT', 'CLOSE') THEN
    RAISE EXCEPTION 'save_day_book needs a date, a request id and OPENING, COUNT or CLOSE' USING ERRCODE = '22023';
  END IF;

  -- The same request again: say what is there, write nothing. Asked before the
  -- permission, so a person whose access was changed meanwhile still learns that
  -- the first try was saved.
  INSERT INTO public.processed_ops (fn, op_id, tenant_id)
  VALUES ('save_day_book', p_tenant_id::text || ':' || p_op_id, p_tenant_id)
  ON CONFLICT DO NOTHING;
  IF NOT FOUND THEN
    SELECT * INTO v_day FROM public.day_book
     WHERE tenant_id = p_tenant_id AND date = v_date AND location_id = v_loc;
    RETURN jsonb_build_object('duplicate', true, 'day', to_jsonb(v_day),
      'difference_posted', (SELECT CASE direction WHEN 'IN' THEN amount ELSE -amount END
                              FROM public.account_transactions WHERE id = v_txn AND tenant_id = p_tenant_id));
  END IF;

  IF NOT public.can_write_daybook() THEN
    RAISE EXCEPTION 'You do not have permission to change the Day Book.' USING ERRCODE = '42501';
  END IF;
  IF v_loc <> c_all AND NOT EXISTS (
       SELECT 1 FROM public.inventory_locations WHERE id = v_loc AND tenant_id = p_tenant_id) THEN
    RAISE EXCEPTION 'This store is not one of this shop''s.' USING ERRCODE = '42501';
  END IF;
  IF (p_action = 'OPENING' AND p_opening IS NULL)
     OR (p_action = 'COUNT' AND (p_physical IS NULL OR p_closing IS NULL))
     OR (p_action = 'CLOSE' AND (p_closing IS NULL OR p_opening IS NULL))
     OR EXISTS (SELECT 1 FROM unnest(ARRAY[p_opening, p_closing, p_physical, p_total_sales, p_total_expenses]) a
                 WHERE abs(a) >= 1e12) THEN   -- and NaN, which is above every number
    RAISE EXCEPTION 'An amount is missing or is not a number. Nothing was saved.' USING ERRCODE = '22023';
  END IF;
  IF p_action = 'CLOSE' AND p_seen IS NULL THEN
    RAISE EXCEPTION 'A close needs what day_book_stamp said when the day was read (p_seen)' USING ERRCODE = '22023';
  END IF;

  -- The day's row, made if it is not there, then locked. No key is named: the row
  -- has two (its id, and shop + date + drawer), and two first saves at once can meet either.
  INSERT INTO public.day_book (id, tenant_id, date, location_id)
  VALUES (left('DB-' || v_date || '-' || left(v_loc::text, 8) || '-' || p_tenant_id::text, 60), p_tenant_id, v_date, v_loc)
  ON CONFLICT DO NOTHING;
  v_new := FOUND;
  SELECT * INTO STRICT v_day FROM public.day_book
   WHERE tenant_id = p_tenant_id AND date = v_date AND location_id = v_loc
     FOR UPDATE;

  IF v_day.deleted_at IS NOT NULL THEN   -- a removed day starts again
    UPDATE public.day_book
       SET deleted_at = NULL, is_closed = false, closed_at = NULL, closed_by = NULL, opening_balance = 0,
           closing_balance = 0, total_sales = 0, total_expenses = 0, physical_cash = NULL, variance = NULL
     WHERE id = v_day.id RETURNING * INTO v_day;
    v_new := true;
  ELSIF v_day.is_closed THEN
    RAISE EXCEPTION 'This day is already closed. Nothing was changed.' USING HINT = 'DAY_CLOSED';
  END IF;

  -- What the cash book says, all in one statement, so one moment: an entry saved after it is
  -- in none of these, and so is late. A count on a day that is there leaves its opening alone.
  IF p_action <> 'COUNT' OR v_new THEN
    v_drawer := public.day_book_drawer(p_tenant_id);
    SELECT CASE WHEN p_action = 'CLOSE' OR p_seen IS NOT NULL THEN public.day_book_stamp(p_tenant_id, p_date, v_loc, NOT v_new) END,
           CASE WHEN p_action = 'CLOSE' THEN public.day_book_cash_total(p_tenant_id, NULL, p_date, v_loc, v_drawer) END,
           public.day_book_cash_total(p_tenant_id, NULL, p_date - 1, v_loc, v_drawer),
           -- an opening is set against the last closed day, also when it is saved again
           public.day_book_late_cash(p_tenant_id, p_date, v_loc, p_action <> 'OPENING' AND NOT v_new),
           -- the cash carried into the day, as the apps offer it: without what is late
           CASE WHEN p_action = 'OPENING' THEN (
             SELECT round(COALESCE(d.physical_cash, d.closing_balance) + public.day_book_cash_total(p_tenant_id, d.date::date + 1, p_date - 1, v_loc, v_drawer), 2)
               FROM public.day_book d
              WHERE d.tenant_id = p_tenant_id AND d.location_id = v_loc AND d.date < v_date AND d.is_closed AND d.deleted_at IS NULL
              ORDER BY d.date DESC LIMIT 1) END
      INTO v_seen, v_total, v_before, v_late, v_carry;
    -- Any other opening was counted, and has what came late in it.
    IF p_action <> 'OPENING' OR round(p_opening, 2) = v_carry THEN
      v_before := v_before - COALESCE(v_late, 0);
    END IF;
    IF p_action <> 'CLOSE' THEN
      v_late := NULL;
      IF p_seen <> v_seen THEN
        RAISE EXCEPTION 'The day changed since this page read it, so nothing was saved. Check the figures and save again.'
          USING HINT = 'DAY_CHANGED';
      END IF;
    END IF;
  END IF;

  -- A close is made of what its page read. An old page is told so; it would put its old
  -- opening back, or post a difference that is not there.
  IF p_action = 'CLOSE' THEN
    IF NOT v_new AND round(p_opening, 2) <> round(COALESCE(v_day.opening_balance, 0), 2) THEN
      RAISE EXCEPTION 'The opening balance changed since this page read it, so the day was not closed. Check the figures and close again.'
        USING HINT = 'OPENING_CHANGED';
    END IF;
    IF p_seen <> v_seen THEN
      RAISE EXCEPTION 'A bill, a payment, an expense or a cash count was saved while you were closing, so the day was not closed. Check the figures and press Close again.'
        USING HINT = 'DAY_CHANGED';
    END IF;
    IF p_physical IS NULL AND NOT v_new AND NOT COALESCE(p_count_cleared, false) THEN
      p_physical := v_day.physical_cash;   -- counted and saved earlier: that is the count
    END IF;
  END IF;

  -- A count is only a count: a day that is there keeps the opening it has, which
  -- another device may have changed since this page was read, and the expected cash
  -- moves with it.
  IF p_action = 'COUNT' AND NOT v_new AND p_opening IS NOT NULL THEN
    p_closing := p_closing - p_opening + v_day.opening_balance;
    p_opening := NULL;
  END IF;

  IF p_action <> 'OPENING' THEN
    v_diff := round(p_physical, 2) - round(p_closing, 2);   -- NULL when nothing was counted
  END IF;

  UPDATE public.day_book
     SET opening_balance = COALESCE(round(p_opening, 2), opening_balance),
         physical_cash   = CASE WHEN p_action = 'OPENING' THEN physical_cash ELSE round(p_physical, 2) END,
         variance        = CASE WHEN p_action = 'OPENING' THEN variance ELSE v_diff END,
         closing_balance = CASE WHEN p_action = 'CLOSE' THEN round(p_closing, 2) ELSE closing_balance END,
         total_sales     = CASE WHEN p_action = 'CLOSE' THEN COALESCE(round(p_total_sales, 2), total_sales) ELSE total_sales END,
         total_expenses  = CASE WHEN p_action = 'CLOSE' THEN COALESCE(round(p_total_expenses, 2), total_expenses) ELSE total_expenses END,
         is_closed       = CASE WHEN p_action = 'CLOSE' THEN true ELSE is_closed END,
         closed_at       = CASE WHEN p_action = 'CLOSE' THEN now() ELSE closed_at END,
         closed_by       = CASE WHEN p_action = 'CLOSE' THEN auth.uid() ELSE closed_by END,
         cash_book_total      = v_total,   -- this and late_cash are empty on a day that is not closed
         late_cash            = v_late,
         cash_book_before     = COALESCE(v_before, cash_book_before),
         cash_book_opening    = CASE WHEN v_before IS NULL THEN cash_book_opening ELSE COALESCE(round(p_opening, 2), opening_balance) END,
         cash_book_account_id = CASE WHEN v_before IS NULL THEN cash_book_account_id ELSE v_drawer END
   WHERE id = v_day.id RETURNING * INTO v_day;

  IF p_action <> 'CLOSE' OR COALESCE(v_diff, 0) = 0 THEN
    RETURN jsonb_build_object('duplicate', false, 'day', to_jsonb(v_day), 'difference_posted', NULL);
  END IF;

  -- The cash account, picked (and made, in a shop with none) as post_sale_to_ledger does.
  SELECT * INTO v_acc FROM public.accounts
   WHERE tenant_id = p_tenant_id AND deleted_at IS NULL AND type <> 'LOAN'
   ORDER BY type = 'CASH' DESC, is_default DESC, created_at LIMIT 1;
  v_acc_id := COALESCE(v_acc.linked_bank_account_id, v_acc.id);
  IF v_acc_id IS NULL THEN
    v_acc_id := 'ACC-' || upper(substr(md5(p_tenant_id::text || 'CASH'), 1, 10));
    INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default)
    VALUES (v_acc_id, p_tenant_id, 'Cash', 'CASH', 0,
            NOT EXISTS (SELECT 1 FROM public.accounts WHERE tenant_id = p_tenant_id AND deleted_at IS NULL))
    ON CONFLICT (id) DO NOTHING;
    IF NOT EXISTS (SELECT 1 FROM public.accounts WHERE id = v_acc_id AND tenant_id = p_tenant_id AND deleted_at IS NULL) THEN
      RAISE EXCEPTION 'There is no cash account to post the cash difference to. Add one in Accounts, then close the day.';
    END IF;
  END IF;

  INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note)
  VALUES (v_txn, p_tenant_id, v_acc_id, p_date, CASE WHEN v_diff > 0 THEN 'IN' ELSE 'OUT' END, abs(v_diff), 'CASH',
          'DAY_CLOSE_VARIANCE', v_day.id,
          CASE WHEN btrim(COALESCE(p_note, '')) <> '' THEN 'Day close variance · ' || btrim(p_note)
               ELSE 'Day close variance ' || v_date END);

  RETURN jsonb_build_object('duplicate', false, 'day', to_jsonb(v_day), 'difference_posted', v_diff);
END;
$function$
