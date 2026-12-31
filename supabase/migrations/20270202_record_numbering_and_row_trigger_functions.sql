-- ============================================================================
-- Record the numbering, recurring-invoice and row-trigger functions as production runs them
-- ============================================================================
--
-- History, not a change. These functions run on production but no migration
-- in this repo creates them (they were applied straight to the database).
-- This file re-creates each exactly as production has it, in the style of
-- 20270197_record_convert_sale_to_invoice. Functions only: the tables,
-- views and triggers they use are not created here (see the PR).
--
-- Needs (not in any migration): tables invoice_counters,
-- recurring_invoice_templates, invoices, purchases, sales, clients,
-- attendance; triggers trg_purchases_assign_bill_id (purchases),
-- trg_sales_snapshot_customer_info (sales), trg_attendance_touch
-- (attendance). current_indian_fy is executable by PUBLIC and anon.
--
-- Production on 14 Dec 2026 (read from its catalog, pg_get_functiondef):
--   public.current_indian_fy(date)
--     prosrc md5 c52c5c94047b5cfe5b1b8f6283fe7a12; plpgsql; IMMUTABLE; SECURITY INVOKER; settings none; owner postgres
--     proacl {=X/postgres,anon=X/postgres,authenticated=X/postgres,postgres=X/postgres,service_role=X/postgres}
--   public.next_invoice_number(uuid,text,text)
--     prosrc md5 8709bdc293ccb37123a8ddd3c3bf1955; plpgsql; VOLATILE; SECURITY DEFINER; settings {search_path=public}; owner postgres
--     proacl {postgres=X/postgres,service_role=X/postgres}
--   public.generate_due_recurring_invoices()
--     prosrc md5 f1f2e0b049484d7ba9a6582bfe9e4924; plpgsql; VOLATILE; SECURITY DEFINER; settings none; owner postgres
--     proacl {postgres=X/postgres,service_role=X/postgres}
--   public.purchases_assign_bill_id()
--     prosrc md5 6010e3939d567e2959c1b59d456f10c4; plpgsql; VOLATILE; SECURITY DEFINER; settings {search_path=public}; owner postgres
--     proacl {postgres=X/postgres,service_role=X/postgres}
--   public.tg_sales_snapshot_customer_info()
--     prosrc md5 fb339d749771b31103d664d2f02b9f22; plpgsql; VOLATILE; SECURITY DEFINER; settings {search_path=public}; owner postgres
--     proacl {postgres=X/postgres,service_role=X/postgres}
--   public.touch_updated_at()
--     prosrc md5 6bb477ea66764d4cd8d7864e62833400; plpgsql; VOLATILE; SECURITY INVOKER; settings none; owner postgres
--     proacl {postgres=X/postgres,service_role=X/postgres}
--
-- Safe on production: it refuses (and changes nothing) unless every live
-- body is byte-for-byte the one recorded here and is the only signature of
-- its name; when it is, CREATE OR REPLACE writes the same body, settings and
-- grants, so nothing changes in effect. On a database that lacks one of
-- them it creates it (as 20270197). Checked after: body md5, volatility,
-- SECURITY DEFINER, settings, owner, language, grants, one signature each.
-- ============================================================================

DO $guard$
DECLARE
  r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('current_indian_fy', 'public.current_indian_fy(date)', 'c52c5c94047b5cfe5b1b8f6283fe7a12'),
    ('next_invoice_number', 'public.next_invoice_number(uuid,text,text)', '8709bdc293ccb37123a8ddd3c3bf1955'),
    ('generate_due_recurring_invoices', 'public.generate_due_recurring_invoices()', 'f1f2e0b049484d7ba9a6582bfe9e4924'),
    ('purchases_assign_bill_id', 'public.purchases_assign_bill_id()', '6010e3939d567e2959c1b59d456f10c4'),
    ('tg_sales_snapshot_customer_info', 'public.tg_sales_snapshot_customer_info()', 'fb339d749771b31103d664d2f02b9f22'),
    ('touch_updated_at', 'public.touch_updated_at()', '6bb477ea66764d4cd8d7864e62833400')
  ) AS x(fn, sig, md5) LOOP
    IF (SELECT count(*) FROM pg_proc WHERE proname = r.fn AND pronamespace = 'public'::regnamespace) > 1 THEN
      RAISE EXCEPTION '% has more than one signature: resolve that first, nothing changed', r.fn;
    END IF;
    IF (SELECT count(*) FROM pg_proc WHERE proname = r.fn AND pronamespace = 'public'::regnamespace) = 1
       AND to_regprocedure(r.sig) IS NULL THEN
      RAISE EXCEPTION '% exists with a different signature: not the recorded one, nothing changed', r.fn;
    END IF;
    IF to_regprocedure(r.sig) IS NOT NULL
       AND (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(r.sig)) <> r.md5 THEN
      RAISE EXCEPTION '% differs from the body recorded on 14 Dec 2026 (md5 %); re-record it, nothing changed',
        r.fn, (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(r.sig));
    END IF;
  END LOOP;
END $guard$;

CREATE OR REPLACE FUNCTION public.current_indian_fy(p_date date DEFAULT CURRENT_DATE)
 RETURNS text
 LANGUAGE plpgsql
 IMMUTABLE
AS $function$
DECLARE
  y int;
BEGIN
  y := EXTRACT(YEAR FROM p_date)::int;
  IF EXTRACT(MONTH FROM p_date)::int < 4 THEN
    RETURN (y - 1)::text || '-' || RIGHT((y)::text, 2);
  ELSE
    RETURN y::text || '-' || RIGHT((y + 1)::text, 2);
  END IF;
END;
$function$;

ALTER FUNCTION public.current_indian_fy(date) OWNER TO postgres;
GRANT EXECUTE ON FUNCTION public.current_indian_fy(date) TO PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.next_invoice_number(p_tenant_id uuid, p_series text DEFAULT 'DEFAULT'::text, p_fy text DEFAULT NULL::text)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_fy   text;
  v_next bigint;
BEGIN
  v_fy := COALESCE(p_fy, public.current_indian_fy());
  INSERT INTO public.invoice_counters (tenant_id, series, fy, last_number)
  VALUES (p_tenant_id, p_series, v_fy, 0)
  ON CONFLICT (tenant_id, series, fy) DO NOTHING;
  UPDATE public.invoice_counters
     SET last_number = last_number + 1,
         updated_at  = now()
   WHERE tenant_id = p_tenant_id AND series = p_series AND fy = v_fy
  RETURNING last_number INTO v_next;
  RETURN v_next;
END;
$function$;

ALTER FUNCTION public.next_invoice_number(uuid,text,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.next_invoice_number(uuid,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.next_invoice_number(uuid,text,text) TO service_role;

CREATE OR REPLACE FUNCTION public.generate_due_recurring_invoices()
 RETURNS SETOF invoices
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
declare
  t record;
  inv public.invoices;
  v_taxable numeric;
  v_tax numeric;
  v_total numeric;
  v_id text;
begin
  for t in
    select * from public.recurring_invoice_templates
    where active and deleted_at is null and next_run <= current_date
  loop
    select
      coalesce(sum( (i->>'qty')::numeric * (i->>'rate')::numeric ), 0),
      coalesce(sum( (i->>'qty')::numeric * (i->>'rate')::numeric * coalesce((i->>'taxRate')::numeric, 0) / 100 ), 0)
    into v_taxable, v_tax
    from jsonb_array_elements(t.items) i;

    v_total := round(v_taxable + v_tax, 2);
    v_id := 'INV-R' || extract(epoch from clock_timestamp())::bigint || '-' || substr(md5(random()::text), 1, 4);

    insert into public.invoices (
      id, tenant_id, client_id, client_name, date, invoice_date, due_date,
      invoice_number, items, taxable_amount, tax_total,
      cgst_amount, sgst_amount, igst_amount,
      grand_total, amount, paid_amount, status, payment_status, is_interstate
    ) values (
      v_id, t.tenant_id, t.client_id, t.client_name, now(), to_char(now(), 'YYYY-MM-DD'),
      now() + interval '15 days',
      'R-' || to_char(now(), 'YYMMDD') || '-' || substr(v_id, length(v_id) - 3),
      t.items, round(v_taxable, 2), round(v_tax, 2),
      case when t.is_interstate then 0 else round(v_tax / 2, 2) end,
      case when t.is_interstate then 0 else round(v_tax / 2, 2) end,
      case when t.is_interstate then round(v_tax, 2) else 0 end,
      v_total, v_total, 0, 'PENDING', 'UNPAID', t.is_interstate
    )
    returning * into inv;

    update public.recurring_invoice_templates
      set last_run = current_date,
          next_run = case when frequency = 'WEEKLY'
                          then next_run + interval '7 days'
                          else next_run + interval '1 month' end
      where id = t.id;

    return next inv;
  end loop;
end;
$function$;

ALTER FUNCTION public.generate_due_recurring_invoices() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.generate_due_recurring_invoices() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.generate_due_recurring_invoices() TO service_role;

CREATE OR REPLACE FUNCTION public.purchases_assign_bill_id()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_bill text;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  IF NEW.bill_id IS NOT NULL THEN
    RETURN NEW;
  END IF;

  SELECT p.bill_id INTO v_bill
  FROM public.purchases p
  WHERE p.tenant_id = NEW.tenant_id
    AND p.deleted_at IS NULL
    AND p.bill_id IS NOT NULL
    AND p.supplier_id IS NOT DISTINCT FROM NEW.supplier_id
    AND p.date = NEW.date
    AND UPPER(COALESCE(p.payment_type,'')) = UPPER(COALESCE(NEW.payment_type,''))
    AND p.created_at >= COALESCE(NEW.created_at, now()) - interval '10 minutes'
  ORDER BY p.created_at DESC
  LIMIT 1;

  -- No open burst to join: this row starts its own bill and names it.
  NEW.bill_id := COALESCE(v_bill, NEW.id);
  RETURN NEW;
END $function$;

ALTER FUNCTION public.purchases_assign_bill_id() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.purchases_assign_bill_id() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.purchases_assign_bill_id() TO service_role;

CREATE OR REPLACE FUNCTION public.tg_sales_snapshot_customer_info()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  c record;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  -- Only fill when caller didn't supply customer info and a client is linked.
  IF NEW."customerInfo" IS NOT NULL OR NEW."shopId" IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT name, gstin, address, phone, state
    INTO c
  FROM public.clients
  WHERE id = NEW."shopId" AND tenant_id = NEW.tenant_id
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN NEW;
  END IF;

  NEW."customerInfo" := jsonb_strip_nulls(jsonb_build_object(
    'id',      NEW."shopId",
    'name',    c.name,
    'gstin',   NULLIF(c.gstin, ''),
    'address', NULLIF(c.address, ''),
    'phone',   NULLIF(c.phone, ''),
    'state',   NULLIF(c.state, '')
  ));
  RETURN NEW;
END;
$function$;

ALTER FUNCTION public.tg_sales_snapshot_customer_info() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.tg_sales_snapshot_customer_info() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.tg_sales_snapshot_customer_info() TO service_role;

CREATE OR REPLACE FUNCTION public.touch_updated_at()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$ BEGIN NEW.updated_at = now(); RETURN NEW; END $function$;

ALTER FUNCTION public.touch_updated_at() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.touch_updated_at() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.touch_updated_at() TO service_role;

DO $check$
DECLARE
  r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('current_indian_fy', 'public.current_indian_fy(date)', 'c52c5c94047b5cfe5b1b8f6283fe7a12', 'i|false||postgres|plpgsql', ARRAY['=X/postgres', 'anon=X/postgres', 'authenticated=X/postgres', 'postgres=X/postgres', 'service_role=X/postgres']),
    ('next_invoice_number', 'public.next_invoice_number(uuid,text,text)', '8709bdc293ccb37123a8ddd3c3bf1955', 'v|true|{search_path=public}|postgres|plpgsql', ARRAY['postgres=X/postgres', 'service_role=X/postgres']),
    ('generate_due_recurring_invoices', 'public.generate_due_recurring_invoices()', 'f1f2e0b049484d7ba9a6582bfe9e4924', 'v|true||postgres|plpgsql', ARRAY['postgres=X/postgres', 'service_role=X/postgres']),
    ('purchases_assign_bill_id', 'public.purchases_assign_bill_id()', '6010e3939d567e2959c1b59d456f10c4', 'v|true|{search_path=public}|postgres|plpgsql', ARRAY['postgres=X/postgres', 'service_role=X/postgres']),
    ('tg_sales_snapshot_customer_info', 'public.tg_sales_snapshot_customer_info()', 'fb339d749771b31103d664d2f02b9f22', 'v|true|{search_path=public}|postgres|plpgsql', ARRAY['postgres=X/postgres', 'service_role=X/postgres']),
    ('touch_updated_at', 'public.touch_updated_at()', '6bb477ea66764d4cd8d7864e62833400', 'v|false||postgres|plpgsql', ARRAY['postgres=X/postgres', 'service_role=X/postgres'])
  ) AS x(fn, sig, md5, settings, acl) LOOP
    IF (SELECT count(*) FROM pg_proc WHERE proname = r.fn AND pronamespace = 'public'::regnamespace) <> 1 THEN
      RAISE EXCEPTION '%: not exactly one signature', r.fn;
    END IF;
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = r.sig::regprocedure) <> r.md5 THEN
      RAISE EXCEPTION '%: recorded body does not reproduce production''s (md5 %)',
        r.fn, (SELECT md5(prosrc) FROM pg_proc WHERE oid = r.sig::regprocedure);
    END IF;
    IF (SELECT provolatile::text || '|' || prosecdef::text || '|' || COALESCE(proconfig::text, '') || '|'
               || pg_get_userbyid(proowner)::text || '|' || (SELECT lanname::text FROM pg_language WHERE oid = prolang)
          FROM pg_proc WHERE oid = r.sig::regprocedure) IS DISTINCT FROM r.settings THEN
      RAISE EXCEPTION '%: volatility, SECURITY DEFINER, settings, owner or language differ', r.fn;
    END IF;
    IF (SELECT array_agg(x::text ORDER BY x::text) FROM pg_proc p, unnest(p.proacl) x WHERE p.oid = r.sig::regprocedure)
       IS DISTINCT FROM r.acl THEN
      RAISE EXCEPTION '%: grants differ from production''s', r.fn;
    END IF;
  END LOOP;
END $check$;

NOTIFY pgrst, 'reload schema';
