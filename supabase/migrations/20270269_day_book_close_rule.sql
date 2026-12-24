-- ============================================================================
-- A closed day stays closed: one function saves the opening, the count, the close
-- ============================================================================
--
-- (20270264, 20270266, 20270267 and 20270268 are not used here; the next free
-- number after this one is 20270270 or later: ask before taking one.)
--
-- Closing a day had no rule in the database. The apps write public.day_book with a
-- plain upsert, so a second close, opening or count wrote over a closed day, and the
-- web posted the cash difference again. An app that reads the row first (PR 649)
-- still loses to another device in the same second.
--
-- 1. save_day_book(...) is the one way to save an opening ('OPENING'), a cash count
--    ('COUNT') or a close ('CLOSE'):
--      - it locks the day's row (shop, date, drawer), so two devices take turns;
--      - a closed day is refused: "This day is already closed. Nothing was changed."
--        (hint DAY_CLOSED);
--      - p_op_id is one id per thing the person pressed. The same id sent again
--        writes nothing and answers with the day as it is now (duplicate = true);
--      - a close with a count posts the difference to the cash account in the same
--        transaction, once. The account is the one a cash sale goes to
--        (post_sale_to_ledger). A close without a count posts nothing, as before.
--      - a close from an old page is refused and nothing is written: the opening is no
--        longer the one the page had (hint OPENING_CHANGED), or a sale, payment,
--        expense, purchase or refund of the day came, went or changed since the page
--        read them, or another cash count was saved (hint DAY_CHANGED). The page reads
--        the day again and says so, and the next press closes it. A shop that is still
--        billing while it closes is refused each time a bill lands in between;
--      - a close that sends no count uses the count saved on the day and posts its
--        difference. A count the person cleared is sent as cleared
--        (p_count_cleared): the day closes with no count and posts nothing.
--    The closing balance is the app's own figure, as before; the difference is
--    worked out here, from it and the count. The database does not work the figure
--    out a second time: what counts as drawer cash is one rule, in the apps, and a
--    copy of it here would refuse or post wrongly the day the two differ. It checks
--    instead that the page added up the entries that are there now. For that the app
--    asks day_book_stamp(...) before it reads the day, and sends the answer back with
--    the close (p_seen). A count never changes the opening of a day that is already
--    there.
-- 2. A trigger refuses any other change of a closed day by a signed-in app: an older
--    app's upsert, or a delete. Closing an open day by an older app still works. It
--    stands aside for a restore (app.restoring), and for the database's own
--    functions and support, which do not run as a signed-in app.
--
-- There is no way to re-open a closed day today, in any app or function; this adds
-- none. If one is wanted, it is a function of its own.
--
-- Support: a closed day removed by hand (deleted_at) can be closed again and posts its
-- difference again, so remove its first posting with it: the account_transactions row
-- with ref_type 'DAY_CLOSE_VARIANCE' and ref_id = the day's id.
--
-- One index is added: account_transactions by shop and date, which day_book_stamp reads
-- by. Built the plain way, not CONCURRENTLY: the table is small, and writes to it wait
-- only for the moment it takes.
--
-- No row, column or existing function is changed.
--
-- Undo: supabase/tests/day_book_close_rule_undo.sql
-- Test: supabase/tests/day_book_close_rule_local.sh
-- ============================================================================

SET LOCAL lock_timeout = '10s';

-- What a day's cash figures are made of, as one short text: it is another one as soon as
-- a row is added, removed or changed. The opening and the cash count the page read are in
-- it, so an older count never silently replaces a newer one, or that there was no opening: the page then shows one carried from the last closed day over every day since, so
-- that closing and those days are in it too. 20 and 20.00 are the same amount.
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
  ) y(x));
END;
$function$;

REVOKE ALL ON FUNCTION public.day_book_stamp(uuid, date, uuid, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.day_book_stamp(uuid, date, uuid, boolean) TO authenticated, service_role;

CREATE INDEX IF NOT EXISTS idx_account_transactions_tenant_date
  ON public.account_transactions (tenant_id, date);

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
    IF p_seen <> public.day_book_stamp(p_tenant_id, p_date, v_loc, NOT v_new) THEN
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
         closed_by       = CASE WHEN p_action = 'CLOSE' THEN auth.uid() ELSE closed_by END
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

-- SECURITY INVOKER on purpose: current_user is the app's role only when the app
-- writes the table itself, not when a SECURITY DEFINER function does.
CREATE OR REPLACE FUNCTION public.tg_day_book_stays_closed()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF OLD.is_closed AND OLD.deleted_at IS NULL AND current_user IN ('authenticated', 'anon')
     AND COALESCE(current_setting('app.restoring', true), '') <> 'on' THEN
    RAISE EXCEPTION 'This day is already closed. Nothing was changed.' USING HINT = 'DAY_CLOSED';
  END IF;
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END;
$function$;

DROP TRIGGER IF EXISTS trg_day_book_stays_closed ON public.day_book;
CREATE TRIGGER trg_day_book_stays_closed BEFORE UPDATE OR DELETE ON public.day_book
  FOR EACH ROW EXECUTE FUNCTION public.tg_day_book_stays_closed();
