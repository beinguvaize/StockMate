-- Dashboard balances read on the server: Cash balance and You owe
-- ============================================================================
--
-- The web Dashboard worked out two "Right now" figures in the browser, which
-- meant downloading whole tables on every open:
--
--   Cash balance  every account and EVERY account_transactions row
--                 (useAccounts.balances, Dashboard currentCashBalance)
--   You owe       every purchase, supplier, purchase return and supplier
--                 payment (lib/supplierOwed.supplierOwedSummary over
--                 lib/bills.groupPurchasesIntoBills + buildSupplierLedger)
--
-- Two NEW functions return the same figures. New names, so no overload of
-- anything. Read-only: no triggers, no table changes, nothing written. Only the
-- web Dashboard calls them; the Accounts page, the Suppliers list and the
-- supplier ledger keep their own reads. The desktop app keeps its offline
-- (cached) path.
--
-- Shape follows the repo's read-only definer functions (_client_balance,
-- can_edit_settings): plpgsql, STABLE SECURITY DEFINER, search_path pinned to
-- public, the house tenant guard (20261002: p_tenant_id must be the caller's
-- current_tenant_id() unless global admin), EXECUTE revoked from PUBLIC and
-- anon, granted to authenticated and service_role.
--
-- NOT APPLIED by the author. Applied after the owner's OK.

-- ── Cash balance ────────────────────────────────────────────────────────────
-- Mirrors, rule by rule:
--   useAccounts.fetchAll    accounts: this tenant, deleted_at IS NULL.
--                           account_transactions: this tenant, every row (the
--                           table has no deleted_at; nothing is filtered).
--   useAccounts.balances    balance = Number(opening_balance)||0, then for each
--                           transaction of a KNOWN account (one in the list
--                           above): +amount when direction === 'IN', otherwise
--                           -amount (OUT, NULL or anything else subtracts);
--                           Number(amount)||0, so NULL is 0. Transactions on a
--                           deleted or other account are ignored.
--   Dashboard               cash = Σ balance over accounts whose type is not
--                           'LOAN' (a NULL type counts). When the shop has NO
--                           live accounts at all (LOAN included), the fallback
--                           is today's day_book closing_balance (deleted_at IS
--                           NULL, date = today's business date), else 0.
-- Differences, both deliberate: the browser read stopped at 20,000 ledger rows
-- (fetchAllPages ceiling) and the server reads all of them; when several day
-- book rows exist for today (one per store), the browser took whichever came
-- first, the server takes the whole-business row (location_id NULL) first.
CREATE OR REPLACE FUNCTION public.get_account_balances(p_tenant_id uuid, p_today text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- dashboard_balance_reads (20270103)
DECLARE
  v_out jsonb;
BEGIN
  IF p_tenant_id IS NULL
     OR (p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin()) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  WITH acc AS (
    SELECT a.id, a.type, COALESCE(a.opening_balance, 0) AS opening
      FROM public.accounts a
     WHERE a.tenant_id = p_tenant_id
       AND a.deleted_at IS NULL
  ), flows AS (
    SELECT t.account_id,
           SUM(CASE WHEN t.direction = 'IN' THEN 1 ELSE -1 END * COALESCE(t.amount, 0)) AS net
      FROM public.account_transactions t
     WHERE t.tenant_id = p_tenant_id
       AND t.account_id IN (SELECT id FROM acc)
     GROUP BY t.account_id
  ), bal AS (
    SELECT acc.id, acc.type, acc.opening + COALESCE(f.net, 0) AS balance
      FROM acc LEFT JOIN flows f ON f.account_id = acc.id
  ), today_book AS (
    SELECT COALESCE(d.closing_balance, 0) AS closing
      FROM public.day_book d
     WHERE d.tenant_id = p_tenant_id
       AND d.deleted_at IS NULL
       AND d.date::text = p_today
     ORDER BY (d.location_id IS NULL) DESC, d.location_id
     LIMIT 1
  )
  SELECT jsonb_build_object(
    'account_count', (SELECT count(*) FROM acc),
    'source', CASE WHEN EXISTS (SELECT 1 FROM acc) THEN 'accounts'
                   WHEN EXISTS (SELECT 1 FROM today_book) THEN 'day_book'
                   ELSE 'none' END,
    'cash_balance', CASE WHEN EXISTS (SELECT 1 FROM acc)
                         THEN COALESCE((SELECT sum(balance) FROM bal WHERE type IS DISTINCT FROM 'LOAN'), 0)
                         ELSE COALESCE((SELECT closing FROM today_book), 0) END,
    'accounts', COALESCE((SELECT jsonb_agg(jsonb_build_object('id', id, 'type', type, 'balance', balance) ORDER BY id)
                            FROM bal), '[]'::jsonb)
  ) INTO v_out;
  RETURN v_out;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_account_balances(uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_account_balances(uuid, text) FROM anon;
GRANT EXECUTE ON FUNCTION public.get_account_balances(uuid, text) TO authenticated, service_role;

COMMENT ON FUNCTION public.get_account_balances(uuid, text) IS
  'Dashboard Cash balance: opening + IN - everything else per live account, summed over non-LOAN accounts; today''s day book closing when the shop has no accounts. Mirrors useAccounts.balances + Dashboard currentCashBalance.';

-- ── You owe ─────────────────────────────────────────────────────────────────
-- The supplier ledger's closing balance per supplier (lib/supplierOwed), and
-- the Dashboard's summary of it. Mirrors, rule by rule:
--   suppliers         this tenant, deleted_at IS NULL.
--   belongs(s,row)    row.supplier_id = s.id OR row.supplier_name = s.name
--                     (JS === : two NULL names match, hence IS NOT DISTINCT
--                     FROM). A row can belong to more than one supplier.
--   purchases         this tenant, deleted_at IS NULL.
--   bills             groupPurchasesIntoBills, per supplier: lines sharing a
--                     non-empty bill_id are one bill; other lines are keyed by
--                     (supplier_id || supplier_name) | date | upper(payment_type)
--                     and chained in created_at order (date when created_at is
--                     missing) while consecutive gaps stay within 10 minutes.
--                     total = Σ (total_amount, NULL as 0); paid = Σ paid_amount.
--   payments          supplier_payments, this tenant, deleted_at IS NULL,
--                     belonging to the supplier.
--   linked            a payment whose purchase_id is a line of one of the
--                     supplier's bills. A payment with a purchase_id that is
--                     not such a line is ignored (as in buildSupplierLedger).
--   per bill          debit total; credit (paid - linked) when that is above
--                     0.01, else 0; plus every linked payment's amount.
--   on account        payments with no purchase_id (NULL or ''): credit amount.
--   returns           purchase_returns, this tenant, deleted_at IS NULL,
--                     belonging to the supplier: credit total_amount.
--   closing           Σ debit - Σ credit. owed = max(0, closing),
--                     advance = max(0, -closing).
--   summary           total = Σ owed, advance = Σ advance, count = suppliers
--                     owed above 0.01, owing = those, largest first (ties by
--                     name, as the list arrives ordered by name).
-- Differences, deliberate: the browser read the newest 200 purchase returns
-- and newest 500 supplier payments for the WHOLE shop (usePurchases .limit),
-- so a shop past either limit was shown a wrong figure; the server reads all.
-- Purchases have no total_cost column, so amountOf's total_cost fallback is
-- the 0 it always was.
CREATE OR REPLACE FUNCTION public.get_supplier_owed(p_tenant_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- dashboard_balance_reads (20270103)
DECLARE
  v_out jsonb;
BEGIN
  IF p_tenant_id IS NULL
     OR (p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin()) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  WITH sup AS (
    SELECT s.id, s.name
      FROM public.suppliers s
     WHERE s.tenant_id = p_tenant_id
       AND s.deleted_at IS NULL
  ), pur AS (
    SELECT p.id, NULLIF(p.bill_id, '') AS bill_id, p.supplier_id, p.supplier_name,
           COALESCE(p.total_amount, 0) AS total,
           COALESCE(p.paid_amount, 0)  AS paid,
           -- lib/bills `at`: created_at, else the date. A plain date is UTC
           -- midnight in JS; a zone-less time is read as shop time.
           COALESCE(p.created_at, CASE
             WHEN p.date ~ '^\d{4}-\d{2}-\d{2}$' THEN (p.date || 'T00:00:00Z')::timestamptz
             WHEN p.date ~ '^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}(:?\d{2})?)$' THEN p.date::timestamptz
             WHEN p.date ~ '^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2}(\.\d+)?)?$' THEN (p.date::timestamp AT TIME ZONE 'Asia/Kolkata')
           END) AS at,
           -- The legacy bill key, exactly as the JS joins it.
           COALESCE(NULLIF(p.supplier_id, ''), p.supplier_name, '') || '|'
             || COALESCE(p.date, '') || '|' || upper(COALESCE(p.payment_type, '')) AS legacy_key
      FROM public.purchases p
     WHERE p.tenant_id = p_tenant_id
       AND p.deleted_at IS NULL
  ), lines AS (
    -- Each supplier's own purchase lines.
    SELECT s.id AS sid, pur.*
      FROM sup s
      JOIN pur ON pur.supplier_id = s.id OR pur.supplier_name IS NOT DISTINCT FROM s.name
  ), legacy_marked AS (
    SELECT l.*,
           CASE WHEN l.at - lag(l.at) OVER w > interval '10 minutes' THEN 1 ELSE 0 END AS breaks
      FROM lines l
     WHERE l.bill_id IS NULL
    WINDOW w AS (PARTITION BY l.sid, l.legacy_key ORDER BY l.at)
  ), billed AS (
    SELECT sid, id, total, paid, 'B:' || bill_id AS bill
      FROM lines WHERE bill_id IS NOT NULL
    UNION ALL
    SELECT sid, id, total, paid,
           'L:' || legacy_key || '#' || sum(breaks) OVER (PARTITION BY sid, legacy_key ORDER BY at
                                                         ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS bill
      FROM legacy_marked
  ), pay AS (
    SELECT s.id AS sid, sp.purchase_id, COALESCE(sp.amount, 0) AS amount
      FROM sup s
      JOIN public.supplier_payments sp
        ON sp.tenant_id = p_tenant_id
       AND sp.deleted_at IS NULL
       AND (sp.supplier_id = s.id OR sp.supplier_name IS NOT DISTINCT FROM s.name)
  ), linked AS (
    SELECT b.sid, b.bill, sum(pay.amount) AS linked_sum
      FROM billed b
      JOIN pay ON pay.sid = b.sid AND pay.purchase_id = b.id
     GROUP BY b.sid, b.bill
  ), bills AS (
    SELECT b.sid, b.bill, sum(b.total) AS total, sum(b.paid) AS paid
      FROM billed b
     GROUP BY b.sid, b.bill
  ), per_bill AS (
    SELECT bl.sid,
           bl.total AS debit,
           CASE WHEN bl.paid - COALESCE(lk.linked_sum, 0) > 0.01
                THEN bl.paid - COALESCE(lk.linked_sum, 0) ELSE 0 END
             + COALESCE(lk.linked_sum, 0) AS credit
      FROM bills bl
      LEFT JOIN linked lk ON lk.sid = bl.sid AND lk.bill = bl.bill
  ), on_account AS (
    SELECT sid, sum(amount) AS credit
      FROM pay WHERE COALESCE(purchase_id, '') = ''
     GROUP BY sid
  ), returns AS (
    SELECT s.id AS sid, sum(COALESCE(r.total_amount, 0)) AS credit
      FROM sup s
      JOIN public.purchase_returns r
        ON r.tenant_id = p_tenant_id
       AND r.deleted_at IS NULL
       AND (r.supplier_id = s.id OR r.supplier_name IS NOT DISTINCT FROM s.name)
     GROUP BY s.id
  ), closing AS (
    SELECT s.id, s.name,
           COALESCE((SELECT sum(debit - credit) FROM per_bill pb WHERE pb.sid = s.id), 0)
             - COALESCE((SELECT credit FROM on_account oa WHERE oa.sid = s.id), 0)
             - COALESCE((SELECT credit FROM returns rt WHERE rt.sid = s.id), 0) AS closing
      FROM sup s
  ), owed AS (
    SELECT id, name, GREATEST(closing, 0) AS owed, GREATEST(-closing, 0) AS advance
      FROM closing
  )
  SELECT jsonb_build_object(
    'total',   COALESCE((SELECT sum(owed) FROM owed), 0),
    'advance', COALESCE((SELECT sum(advance) FROM owed), 0),
    'count',   (SELECT count(*) FROM owed WHERE owed > 0.01),
    'owing',   COALESCE((SELECT jsonb_agg(jsonb_build_object('id', id, 'name', name, 'owed', owed) ORDER BY owed DESC, name)
                           FROM owed WHERE owed > 0.01), '[]'::jsonb)
  ) INTO v_out;
  RETURN v_out;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_supplier_owed(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_supplier_owed(uuid) FROM anon;
GRANT EXECUTE ON FUNCTION public.get_supplier_owed(uuid) TO authenticated, service_role;

COMMENT ON FUNCTION public.get_supplier_owed(uuid) IS
  'Dashboard You owe: each live supplier''s ledger closing balance (lib/supplierOwed + lib/bills rules), summed where above 0, with the suppliers owed largest first.';
