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
     OR (NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin()) THEN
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
           COALESCE(p.created_at, CASE
             WHEN p.date ~ '^\d{4}-\d{2}-\d{2}$' THEN (p.date || 'T00:00:00Z')::timestamptz
             WHEN p.date ~ '^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}(:?\d{2})?)$' THEN p.date::timestamptz
             WHEN p.date ~ '^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2}(\.\d+)?)?$' THEN (p.date::timestamp AT TIME ZONE 'Asia/Kolkata')
           END) AS at,
           COALESCE(NULLIF(p.supplier_id, ''), p.supplier_name, '') || '|'
             || COALESCE(p.date, '') || '|' || upper(COALESCE(p.payment_type, '')) AS legacy_key
      FROM public.purchases p
     WHERE p.tenant_id = p_tenant_id
       AND p.deleted_at IS NULL
  ), lines AS (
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
$function$
