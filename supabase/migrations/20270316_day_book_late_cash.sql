-- ============================================================================
-- Money that reaches the cash book after a day was closed: "Arrived after the close"
-- ============================================================================
--
-- A bill, a purchase, an expense, a void, a refund or an edit dated on a closed day
-- can be saved after the close (a till that was offline, a correction). The closed
-- day does not change, and the next day starts from its closing figure, so that
-- money was in the cash book and in no day's expected cash.
--
-- "Created after the close" cannot tell it: an edit posts an old bill's rows again
-- with a new time. So a close now remembers what the cash book said:
--
-- 1. day_book.cash_book_total: the drawer's cash-book total up to and including the
--    day, at the moment of the close. Late cash = the same total now, less this one.
--    Empty on every day closed before this, and on a day an older app closes by
--    writing the table itself: no late figure there, as today. Nothing is filled in
--    for old days.
--    day_book.cash_book_account_id: the cash account it was taken from. Another
--    default cash account later must not look like late money.
--    day_book.late_cash: the late cash this day was closed with. What arrives after that
--    belongs to the next open day, and must not show on this one as well.
-- 2. day_book_cash_total(...) is that total. It counts what the Day Book counts as
--    drawer cash: money of a sale, a customer, a refund, a purchase, a supplier or an
--    expense paid in CASH; and a transfer, a loan payment, an entry by hand or a staff
--    advance on the drawer's account. A store's own day has the store's sales and
--    expenses, and the rest of the shop, as its page has. The difference a close posts
--    (DAY_CLOSE_VARIANCE) is left out: it is no money that moved, and the close of an
--    earlier day must not look late on a later one.
-- 3. day_book_late_cash(shop, day, store): what arrived for the last closed day before
--    this one, and all before it, since that close. NULL when that day has no total.
--    Once the next day is closed, its own total has the money, so it shows once. Asked
--    for a day that is closed itself, it answers what that day was closed with.
-- 4. save_day_book fills the three columns on a CLOSE. The total is taken in the same
--    statement as the check of what the page read: an entry saved a moment later is in
--    neither, and so is late. Its difference, its answer and its refusals are as before.
-- 5. day_book_stamp also has the money paid for purchases, the other cash of the
--    drawer and the late cash, so a close is refused when one of them changed since the
--    page read the day. An app passes the stamp back as it got it: no app needs a change.
--    A page that read the day before this was applied is told once to check and close again.
--
-- The two bodies are those of 20270269 with these additions; anything else on the
-- database stops this file. Three nullable columns, no row changed. The columns must stay
-- nullable: a restore of an older backup leaves them empty.
--
-- Support: a day opened again by hand (is_closed = false) needs the three emptied.
-- Removed by hand (deleted_at), save_day_book empties them.
--
-- Undo:  supabase/tests/day_book_late_cash_undo.sql
-- Test:  supabase/tests/day_book_late_cash_local.sh
-- Check: supabase/tests/day_book_late_cash_check.sql (reads only)
-- ============================================================================

-- day_book is locked for the moment the columns take; behind a long reader it gives up.
SET LOCAL lock_timeout = '3s';

DO $guard$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('public.day_book_stamp(uuid,date,uuid,boolean)', 'fa7ecbf87561cce6f89b1acd49fcbe99', 'c020e76c7e5837e9b50cdafdfcb44ffe'),
      ('public.save_day_book(uuid,text,date,text,uuid,numeric,numeric,numeric,numeric,numeric,text,text,boolean)', '803e1fe6307dbdc7efa02379c40d56b4', '98555c57df616171f3e8d811796b1f23')
    ) x(fn, was, is_now) LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = to_regprocedure(r.fn) AND md5(prosrc) IN (r.was, r.is_now)) THEN
      RAISE EXCEPTION '20270316: % is not the body this was written against (20270269); nothing changed', r.fn;
    END IF;
  END LOOP;
END
$guard$;

ALTER TABLE public.day_book
  ADD COLUMN IF NOT EXISTS cash_book_total      numeric,
  ADD COLUMN IF NOT EXISTS cash_book_account_id text,
  ADD COLUMN IF NOT EXISTS late_cash            numeric;

COMMENT ON COLUMN public.day_book.cash_book_total IS
  'Drawer cash in the cash book up to and including this day, when it was closed (day_book_cash_total). Empty: not closed, or closed before 20270316 or by an older app.';
COMMENT ON COLUMN public.day_book.cash_book_account_id IS
  'The cash account cash_book_total was taken from.';
COMMENT ON COLUMN public.day_book.late_cash IS
  'Drawer cash that reached the cash book for days closed before this one, as this day was closed with it. Empty: not closed, or no total to compare with.';

-- The drawer's account, as both apps pick it (cashAccountId); NULL in a shop with no cash account.
CREATE OR REPLACE FUNCTION public.day_book_drawer(p_tenant_id uuid)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT id FROM public.accounts
   WHERE tenant_id = p_tenant_id AND deleted_at IS NULL AND upper(type) = 'CASH'
   ORDER BY is_default DESC, created_at, id LIMIT 1;
$function$;

CREATE OR REPLACE FUNCTION public.day_book_cash_total(
  p_tenant_id   uuid,
  p_date        date,
  p_location_id uuid,
  p_account_id  text
)
 RETURNS numeric
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT COALESCE(sum(CASE WHEN upper(t.direction) = 'IN' THEN t.amount ELSE -t.amount END), 0)
    FROM public.account_transactions t
   WHERE t.tenant_id = p_tenant_id AND t.date <= p_date
     AND CASE
           WHEN t.ref_type IN ('TRANSFER', 'LOAN_EMI', 'MANUAL') THEN t.account_id = p_account_id
           WHEN t.ref_type = 'STAFF_ADVANCE' THEN t.account_id = p_account_id
             AND upper(COALESCE(t.mode, '')) NOT IN ('BANK', 'UPI', 'TRANSFER', 'NEFT', 'RTGS', 'CARD', 'CHEQUE')
           WHEN t.ref_type IN ('SALE', 'PAYMENT', 'CLIENT_REFUND', 'PURCHASE', 'SUPPLIER_PAYMENT', 'EXPENSE')
             THEN upper(COALESCE(t.mode, 'CASH')) = 'CASH'
           ELSE false
         END
     AND (p_location_id = '00000000-0000-0000-0000-000000000000'
          OR CASE t.ref_type
               WHEN 'SALE' THEN t.location_id = p_location_id
               WHEN 'EXPENSE' THEN EXISTS (SELECT 1 FROM public.expenses e
                      WHERE e.id = t.ref_id AND e.tenant_id = p_tenant_id AND e.location_id = p_location_id)
               ELSE true
             END);
$function$;

CREATE OR REPLACE FUNCTION public.day_book_late_cash(
  p_tenant_id   uuid,
  p_date        date,
  p_location_id uuid DEFAULT '00000000-0000-0000-0000-000000000000'::uuid
)
 RETURNS numeric
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_last public.day_book;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = '42501';
  END IF;
  -- the newest closed day up to this one: this one itself, or the one it starts from
  SELECT * INTO v_last FROM public.day_book
   WHERE tenant_id = p_tenant_id AND location_id = COALESCE(p_location_id, '00000000-0000-0000-0000-000000000000')
     AND date <= to_char(p_date, 'YYYY-MM-DD') AND is_closed AND deleted_at IS NULL
   ORDER BY date DESC LIMIT 1;
  IF v_last.date = to_char(p_date, 'YYYY-MM-DD') THEN
    RETURN v_last.late_cash;
  END IF;
  IF v_last.cash_book_total IS NULL THEN
    RETURN NULL;
  END IF;
  RETURN round(public.day_book_cash_total(p_tenant_id, v_last.date::date, v_last.location_id, v_last.cash_book_account_id)
               - v_last.cash_book_total, 2);
END;
$function$;

-- The first two take any shop's id and do not ask who calls: for the functions here only.
REVOKE ALL ON FUNCTION public.day_book_drawer(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.day_book_cash_total(uuid, date, uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.day_book_late_cash(uuid, date, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.day_book_late_cash(uuid, date, uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.day_book_stamp(
  p_tenant_id   uuid,
  p_date        date,
  p_location_id uuid DEFAULT '00000000-0000-0000-0000-000000000000'::uuid,
  p_opened      boolean DEFAULT NULL   -- does the day have a row; looked up when not given
)
 RETURNS text
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_loc  uuid := COALESCE(p_location_id, '00000000-0000-0000-0000-000000000000');
  v_to   text := to_char(p_date, 'YYYY-MM-DD');
  v_from text := v_to;
  v_open boolean := COALESCE(p_opened, EXISTS (SELECT 1 FROM public.day_book
        WHERE tenant_id = p_tenant_id AND date = to_char(p_date, 'YYYY-MM-DD') AND location_id = v_loc AND deleted_at IS NULL));
  v_last public.day_book;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = '42501';
  END IF;
  IF NOT v_open THEN
    SELECT * INTO v_last FROM public.day_book
     WHERE tenant_id = p_tenant_id AND location_id = v_loc AND date < v_to AND is_closed AND deleted_at IS NULL
     ORDER BY date DESC LIMIT 1;
    v_from := COALESCE(to_char(v_last.date::date + 1, 'YYYY-MM-DD'), v_to);
  END IF;
  RETURN (SELECT md5(string_agg(x, E'\n' ORDER BY x COLLATE "C")) FROM (
    SELECT CASE WHEN v_open
             THEN (SELECT jsonb_build_array('opened', trim_scale(opening_balance), trim_scale(physical_cash))::text FROM public.day_book
                    WHERE tenant_id = p_tenant_id AND date = v_to AND location_id = v_loc)
             ELSE jsonb_build_array('not opened', v_last.date, trim_scale(v_last.closing_balance), trim_scale(v_last.physical_cash))::text END
    UNION ALL
    SELECT jsonb_build_array('sale', id, date, trim_scale("totalAmount"), trim_scale("paidAmount"), "paymentMethod", "paymentStatus", location_id)::text
      FROM public.sales WHERE tenant_id = p_tenant_id AND date BETWEEN v_from AND v_to AND deleted_at IS NULL
    UNION ALL
    SELECT jsonb_build_array('expense', id, date, trim_scale(amount), payment_method, location_id)::text
      FROM public.expenses WHERE tenant_id = p_tenant_id AND date BETWEEN v_from AND v_to AND deleted_at IS NULL
    UNION ALL
    SELECT jsonb_build_array('purchase', id, date, trim_scale(total_amount), payment_type)::text
      FROM public.purchases WHERE tenant_id = p_tenant_id AND date BETWEEN v_from AND v_to AND deleted_at IS NULL
    UNION ALL
    SELECT jsonb_build_array('client payment', id, date, trim_scale(amount), payment_method)::text
      FROM public.client_payments WHERE tenant_id = p_tenant_id AND date BETWEEN v_from AND v_to AND deleted_at IS NULL
    UNION ALL
    SELECT jsonb_build_array('supplier payment', id, date, trim_scale(amount), payment_method)::text
      FROM public.supplier_payments WHERE tenant_id = p_tenant_id AND date BETWEEN v_from::date AND p_date AND deleted_at IS NULL
    UNION ALL
    SELECT jsonb_build_array('cash book', id, date, direction, trim_scale(amount), mode, ref_type, ref_id, note, location_id)::text
      FROM public.account_transactions WHERE tenant_id = p_tenant_id AND date BETWEEN v_from::date AND p_date AND ref_type IN ('SALE', 'CLIENT_REFUND')
    UNION ALL
    -- what was paid at the counter for a purchase; the same money posted again is no change
    SELECT jsonb_build_array('purchase money', date, direction, trim_scale(amount), mode, ref_id)::text
      FROM public.account_transactions WHERE tenant_id = p_tenant_id AND date BETWEEN v_from::date AND p_date AND ref_type = 'PURCHASE'
    UNION ALL
    -- the drawer's own account only: a transfer between two banks is not in the day's cash
    SELECT jsonb_build_array('other cash', id, date, direction, trim_scale(amount), mode, ref_type, account_id)::text
      FROM public.account_transactions WHERE tenant_id = p_tenant_id AND date BETWEEN v_from::date AND p_date
       AND ref_type IN ('TRANSFER', 'LOAN_EMI', 'MANUAL', 'STAFF_ADVANCE') AND account_id = public.day_book_drawer(p_tenant_id)
    UNION ALL
    SELECT jsonb_build_array('late', trim_scale(COALESCE(public.day_book_late_cash(p_tenant_id, p_date, v_loc), 0)))::text
  ) y(x));
END;
$function$;

REVOKE ALL ON FUNCTION public.day_book_stamp(uuid, date, uuid, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.day_book_stamp(uuid, date, uuid, boolean) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.save_day_book(
  p_tenant_id      uuid,
  p_action         text,
  p_date           date,
  p_op_id          text,
  p_location_id    uuid    DEFAULT '00000000-0000-0000-0000-000000000000'::uuid,
  p_opening        numeric DEFAULT NULL,
  p_closing        numeric DEFAULT NULL,
  p_physical       numeric DEFAULT NULL,
  p_total_sales    numeric DEFAULT NULL,
  p_total_expenses numeric DEFAULT NULL,
  p_note           text    DEFAULT NULL,
  p_seen           text    DEFAULT NULL,
  p_count_cleared  boolean DEFAULT false
)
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

  -- A close is made of what its page read. An old page is told so; it would put its old
  -- opening back, or post a difference that is not there.
  IF p_action = 'CLOSE' THEN
    IF NOT v_new AND round(p_opening, 2) <> round(COALESCE(v_day.opening_balance, 0), 2) THEN
      RAISE EXCEPTION 'The opening balance changed since this page read it, so the day was not closed. Check the figures and close again.'
        USING HINT = 'OPENING_CHANGED';
    END IF;
    -- One statement, so one moment: an entry saved after it is not in the total, and so is late.
    v_drawer := public.day_book_drawer(p_tenant_id);
    SELECT public.day_book_stamp(p_tenant_id, p_date, v_loc, NOT v_new), public.day_book_cash_total(p_tenant_id, p_date, v_loc, v_drawer),
           public.day_book_late_cash(p_tenant_id, p_date, v_loc)
      INTO v_seen, v_total, v_late;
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
         cash_book_total      = v_total,   -- these three are empty on a day that is not closed
         cash_book_account_id = v_drawer,
         late_cash            = v_late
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
$function$;

REVOKE ALL ON FUNCTION public.save_day_book(uuid, text, date, text, uuid, numeric, numeric, numeric, numeric, numeric, text, text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_day_book(uuid, text, date, text, uuid, numeric, numeric, numeric, numeric, numeric, text, text, boolean) TO authenticated, service_role;
