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
     OR (NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin()) THEN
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
$function$
