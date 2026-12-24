-- Read only: client_payments rows that break each rule of 20270241, counts
-- only (rows, live rows, shops, last entered). '(info)' and '(allowed)' lines
-- are not refused. Dates are judged from the day the row was entered.
WITH p AS (
  SELECT cp.*, (now() AT TIME ZONE 'Asia/Kolkata')::date AS today,
         (cp.created_at AT TIME ZONE 'Asia/Kolkata')::date AS entered,
         c.id AS c_id, c.tenant_id AS c_tenant, c.deleted_at AS c_deleted,
         (tn.created_at AT TIME ZONE 'Asia/Kolkata')::date AS shop_made,
         u.id AS u_id, u.tenant_id AS u_tenant, COALESCE(u.roles @> ARRAY['GLOBAL_ADMIN']::text[], false) AS u_admin,
         CASE WHEN cp.date ~ '^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])($|[T ])' THEN left(cp.date, 10) END AS d
    FROM public.client_payments cp
    LEFT JOIN public.clients c ON c.id = cp.client_id
    LEFT JOIN public.tenants tn ON tn.id = cp.tenant_id
    LEFT JOIN public.users u ON u.id = cp.recorded_by
), r AS (
  SELECT v.rule, p.tenant_id, p.deleted_at, p.created_at
    FROM p CROSS JOIN LATERAL (VALUES
      ('0 all rows',                                      true),
      ('1a recorded_by empty',                            p.recorded_by IS NULL),
      ('1b recorded_by is no login',                      p.recorded_by IS NOT NULL AND p.u_id IS NULL),
      ('1c recorded_by is a login of another shop',       p.u_id IS NOT NULL AND p.u_tenant IS DISTINCT FROM p.tenant_id AND NOT p.u_admin),
      ('2a no client, or client row missing',             p.c_id IS NULL),
      ('2b client of another shop',                       p.c_id IS NOT NULL AND p.c_tenant IS DISTINCT FROM p.tenant_id),
      ('2c client already deleted when entered',          p.c_tenant = p.tenant_id AND p.c_deleted < p.created_at),
      ('3 amount empty, zero, negative or not a number',  COALESCE(p.amount, 0) <= 0 OR p.amount IN ('NaN'::numeric, 'Infinity'::numeric)),
      ('4a date empty (allowed)',                         NULLIF(btrim(p.date), '') IS NULL),
      ('4b date not a date',                              NULLIF(btrim(p.date), '') IS NOT NULL AND p.d IS NULL),
      ('4c date after the day following entry',           p.d > (p.entered + 1)::text),
      ('4d date more than 3 years before entry',          p.d < (p.entered - interval '3 years')::date::text),
      ('4e date more than 1 year before entry (info)',    p.d < (p.entered - interval '1 year')::date::text),
      ('4f date before the shop was made (info)',         p.d < p.shop_made::text),
      ('5a amount over 2 lakh, cash (info)',              p.amount > 200000 AND upper(COALESCE(p.payment_method, 'CASH')) = 'CASH'),
      ('5b amount over 10 lakh (info)',                   p.amount > 1000000),
      ('5c amount over 1 crore (info)',                   p.amount > 10000000)
    ) v(rule, hit) WHERE v.hit
)
SELECT rule, count(*) AS rows, count(*) FILTER (WHERE deleted_at IS NULL) AS live_rows,
       count(DISTINCT tenant_id) AS shops, max(created_at)::date AS last_entered
  FROM r GROUP BY rule ORDER BY rule;
