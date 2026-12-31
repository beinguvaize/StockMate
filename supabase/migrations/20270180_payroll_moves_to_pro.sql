-- Payroll moves from Growth to Pro (owner's decision, Dec 2026).
--
-- The server gate is the real one: RLS on employees and payroll (insert,
-- update, delete), the staff_advances / staff_advance_entries select policies,
-- and _payroll_run_guard / _staff_advance_guard (pay runs, deleting a run,
-- advances) all ask has_module_access('payroll'). So the move is one change
-- here, to plan_modules, mirrored by PLANS in src/lib/tenancy.js.
--
-- Grandfathering. A Growth shop that already ran payroll must not lose it in
-- the middle of a year it has paid for. It keeps payroll while ALL hold:
--   · its effective plan is GROWTH (trials resolve to PRO anyway),
--   · it has a pay run or an attendance row created before the cut-over,
--   · its current paid period has not ended (tenants.plan_paid_until > now),
--   · and the sunset has not passed. The sunset caps a Growth RENEWAL: paid
--     periods are a year, so every period running at the cut-over ends before
--     it, and renewing Growth does not keep payroll for ever.
-- Computed from rows that already exist: no data change, no new column.
-- The two dates are mirrored as PAYROLL_CUTOVER / PAYROLL_GRANDFATHER_UNTIL in
-- src/lib/tenancy.js; change both together.
--
-- Signatures are unchanged (CREATE OR REPLACE, same args), so no new overload.
-- Profit, COGS and the pay-run calculation are untouched.

-- Module matrix. Mirrors PLANS[*].modules exactly. Re-emitted whole.
CREATE OR REPLACE FUNCTION public.plan_modules(p_plan text)
RETURNS text[] LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE upper(coalesce(p_plan, 'FREE'))
    WHEN 'ENTERPRISE' THEN ARRAY[
      'dashboard','inventory','sales','clients','expenses','daybook','invoices',
      'purchases','suppliers','vehicles','orders','payroll','reports',
      'estimates','manufacturing','accounts',
      'appointments','kds','labels','users','settings','audit-log']
    WHEN 'PRO' THEN ARRAY[
      'dashboard','inventory','sales','clients','expenses','daybook','invoices',
      'purchases','suppliers','vehicles','orders','payroll','reports',
      'estimates','manufacturing','accounts','appointments']
    WHEN 'GROWTH' THEN ARRAY[
      'dashboard','inventory','sales','clients','expenses','daybook','invoices',
      'purchases','suppliers','reports','estimates','appointments']
    ELSE ARRAY[
      'dashboard','inventory','sales','clients','expenses','daybook','invoices']
  END;
$$;

-- True when the CALLER's shop keeps payroll on Growth under the rule above.
CREATE OR REPLACE FUNCTION public.payroll_grandfathered()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $$
  SELECT now() < timestamptz '2027-12-15T00:00:00Z'          -- PAYROLL_GRANDFATHER_UNTIL
     AND public.get_my_effective_plan() = 'GROWTH'
     AND EXISTS (
           SELECT 1 FROM public.tenants t
            WHERE t.id = public.current_tenant_id()
              AND t.plan_paid_until > now())
     AND (EXISTS (
           SELECT 1 FROM public.payroll p
            WHERE p.tenant_id = public.current_tenant_id()
              AND p.created_at < timestamptz '2026-12-15T00:00:00Z')  -- PAYROLL_CUTOVER
       OR EXISTS (
           SELECT 1 FROM public.attendance a
            WHERE a.tenant_id = public.current_tenant_id()
              AND a.created_at < timestamptz '2026-12-15T00:00:00Z'));
$$;

REVOKE ALL ON FUNCTION public.payroll_grandfathered() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.payroll_grandfathered() TO authenticated;

-- Same signature as before. The grandfather check runs only when the plan
-- itself does not carry payroll, so Pro/Enterprise/trial pay nothing extra.
CREATE OR REPLACE FUNCTION public.has_module_access(p_module text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $$
  SELECT public.is_global_admin()
      OR p_module = ANY(public.plan_modules(public.get_my_effective_plan()))
      OR (p_module = 'payroll' AND public.payroll_grandfathered());
$$;
