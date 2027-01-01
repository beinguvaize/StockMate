CREATE OR REPLACE FUNCTION public.process_payroll_run(p_tenant_id uuid, p_run_id text, p_period text, p_payment_method text, p_items jsonb, p_processed_at text DEFAULT NULL::text, p_options jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_existing  public.payroll%ROWTYPE;
  v_method    text := upper(coalesce(nullif(trim(p_payment_method), ''), 'CASH'));
  v_pay_date  text;
  v_item      jsonb;
  v_net       numeric;
  v_expenses  integer := 0;
  -- advance
  v_opts      jsonb := CASE WHEN jsonb_typeof(p_options) = 'object' THEN p_options ELSE '{}'::jsonb END;
  v_aware     boolean;
  v_skip      text[];
  v_all       text[];
  v_items     jsonb := '[]'::jsonb;
  v_plan      jsonb := '[]'::jsonb;
  v_emp       text;
  v_rec       numeric;
  v_left      numeric;
  v_take      numeric;
  v_total_rec numeric := 0;
  v_ids       text[] := '{}';
  a           record;
BEGIN
  IF p_tenant_id IS NULL OR coalesce(trim(p_run_id), '') = '' THEN
    RAISE EXCEPTION 'A pay run needs a shop and a run id.' USING ERRCODE = '22023';
  END IF;
  -- advance: SECURITY DEFINER now, so the gate RLS used to apply is checked here.
  PERFORM public._payroll_run_guard(p_tenant_id);
  IF jsonb_typeof(p_items) IS DISTINCT FROM 'array' OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'A pay run needs at least one person in it.' USING ERRCODE = '22023';
  END IF;
  IF v_method NOT IN ('CASH', 'UPI', 'BANK', 'CARD') THEN
    RAISE EXCEPTION 'Unknown way of paying: %', p_payment_method USING ERRCODE = '22023';
  END IF;

  -- The pay date is the last day the run covers. The period is 'YYYY-MM' for
  -- a month or 'YYYY-MM-DD/YYYY-MM-DD' for any other window.
  IF p_period ~ '^\d{4}-\d{2}-\d{2}/\d{4}-\d{2}-\d{2}$' THEN
    v_pay_date := greatest(split_part(p_period, '/', 1), split_part(p_period, '/', 2));
    PERFORM v_pay_date::date, split_part(p_period, '/', 1)::date;
  ELSIF p_period ~ '^\d{4}-(0[1-9]|1[0-2])$' THEN
    v_pay_date := to_char((to_date(p_period || '-01', 'YYYY-MM-DD') + interval '1 month - 1 day')::date, 'YYYY-MM-DD');
  ELSE
    RAISE EXCEPTION 'Cannot read the pay period "%".', p_period USING ERRCODE = '22023';
  END IF;

  -- Sent before? Hand back what is already saved and write nothing.
  SELECT * INTO v_existing FROM public.payroll WHERE id = p_run_id;
  IF FOUND THEN
    IF v_existing.tenant_id IS DISTINCT FROM p_tenant_id THEN
      RAISE EXCEPTION 'That run id belongs to another shop.' USING ERRCODE = '42501';
    END IF;
    RETURN jsonb_build_object('run', to_jsonb(v_existing), 'expenses', 0, 'replayed', true);
  END IF;

  -- advance: work out each person's recovery BEFORE anything is written. The
  -- client's own recovery figures, if any, are ignored: netPay as sent is what
  -- the person earned for this run.
  v_aware := coalesce(v_opts ->> 'advance_aware', '') = 'true';
  v_skip  := ARRAY(SELECT jsonb_array_elements_text(CASE WHEN jsonb_typeof(v_opts -> 'skip_advance') = 'array'
                                                         THEN v_opts -> 'skip_advance' ELSE '[]'::jsonb END));
  v_all   := ARRAY(SELECT jsonb_array_elements_text(CASE WHEN jsonb_typeof(v_opts -> 'recover_all') = 'array'
                                                         THEN v_opts -> 'recover_all' ELSE '[]'::jsonb END));

  -- advance: lock every open advance of everyone in the run, in one fixed
  -- order (by id), so two runs at once queue here instead of both taking the
  -- same money, and cannot deadlock each other.
  PERFORM 1 FROM public.staff_advances
   WHERE tenant_id = p_tenant_id AND deleted_at IS NULL AND status <> 'CANCELLED'
     AND employee_id IN (SELECT i ->> 'employeeId' FROM jsonb_array_elements(p_items) AS i)
   ORDER BY id FOR UPDATE;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    v_net := coalesce((v_item->>'netPay')::numeric, 0);
    IF v_net < 0 THEN
      RAISE EXCEPTION 'Net pay cannot be negative (%).', v_item->>'employeeName' USING ERRCODE = '22023';
    END IF;
    v_emp := v_item->>'employeeId';
    v_rec := 0;
    IF v_net > 0 AND coalesce(v_emp, '') <> '' AND NOT (v_emp = ANY (v_skip)) THEN
      v_left := v_net;
      FOR a IN SELECT advance_id, outstanding, recovery_per_run FROM public.staff_advance_status
                WHERE tenant_id = p_tenant_id AND employee_id = v_emp AND outstanding > 0
                ORDER BY given_on, created_at, advance_id LOOP
        EXIT WHEN v_left <= 0;
        v_take := least(v_left, a.outstanding,
                        CASE WHEN v_emp = ANY (v_all) THEN a.outstanding ELSE a.recovery_per_run END);
        CONTINUE WHEN v_take <= 0;
        v_plan := v_plan || jsonb_build_object('advance_id', a.advance_id, 'employee_id', v_emp, 'amount', v_take);
        v_ids := v_ids || a.advance_id;
        v_rec := v_rec + v_take;
        v_left := v_left - v_take;
      END LOOP;
    END IF;
    IF v_rec > 0 AND NOT v_aware THEN
      RAISE EXCEPTION 'APP_UPDATE_REQUIRED: % has a staff advance to take back from this pay. Update the app to run payroll.',
        coalesce(v_item->>'employeeName', 'Someone') USING ERRCODE = 'P0001';
    END IF;
    IF v_aware OR v_rec > 0 OR v_item ? 'advanceRecovered' OR v_item ? 'earnedNet' THEN
      v_item := v_item || jsonb_build_object('earnedNet', v_net, 'advanceRecovered', v_rec, 'netPay', v_net - v_rec);
    END IF;
    v_total_rec := v_total_rec + v_rec;
    v_items := v_items || jsonb_build_array(v_item);
  END LOOP;

  INSERT INTO public.payroll (
    id, tenant_id, period, items,
    total_base, total_net, total_overtime, total_commission, total_bonus, total_deductions,
    processed_at
  )
  SELECT
    p_run_id, p_tenant_id, p_period, v_items,
    coalesce(sum((i->>'basePay')::numeric), 0),
    coalesce(sum((i->>'netPay')::numeric), 0),
    coalesce(sum((i->>'overtime')::numeric), 0),
    coalesce(sum((i->>'commission')::numeric), 0),
    coalesce(sum((i->>'bonus')::numeric), 0),
    coalesce(sum((i->>'deductions')::numeric), 0),
    coalesce(p_processed_at, to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'))
  FROM jsonb_array_elements(v_items) AS i
  RETURNING * INTO v_existing;

  -- One salary expense per person paid. This is what puts the payout in
  -- DayBook and the P&L, and on the Cash / UPI / Bank account.
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items) LOOP
    v_net := coalesce((v_item->>'netPay')::numeric, 0);
    IF v_net < 0 THEN
      RAISE EXCEPTION 'Net pay cannot be negative (%).', v_item->>'employeeName' USING ERRCODE = '22023';
    END IF;
    -- advance: the recovered part, so the salary expense stays gross. Method
    -- ADVANCE: no cash moves, and the GL credits 1300.
    IF coalesce((v_item->>'advanceRecovered')::numeric, 0) > 0 THEN
      INSERT INTO public.expenses (id, tenant_id, category, amount, note, date, payment_method, payroll_id)
      VALUES (
        'PAYADV-' || p_run_id || '-' || (v_item->>'employeeId'),
        p_tenant_id, 'Salary', (v_item->>'advanceRecovered')::numeric,
        'Payroll ' || p_period || ' — ' || coalesce(v_item->>'employeeName', '') || ' (advance taken back)',
        v_pay_date, 'ADVANCE', p_run_id
      );
      v_expenses := v_expenses + 1;
    END IF;
    CONTINUE WHEN v_net = 0;
    IF coalesce(v_item->>'employeeId', '') = '' THEN
      RAISE EXCEPTION 'A pay line has no employee.' USING ERRCODE = '22023';
    END IF;
    INSERT INTO public.expenses (id, tenant_id, category, amount, note, date, payment_method, payroll_id)
    VALUES (
      'PAY-' || p_run_id || '-' || (v_item->>'employeeId'),
      p_tenant_id, 'Salary', v_net,
      'Payroll ' || p_period || ' — ' || coalesce(v_item->>'employeeName', ''),
      v_pay_date, v_method, p_run_id
    );
    v_expenses := v_expenses + 1;
  END LOOP;

  -- advance: one RECOVERY entry per advance taken from.
  INSERT INTO public.staff_advance_entries
    (id, tenant_id, advance_id, employee_id, kind, amount, payroll_id, expense_id, on_date, created_by)
  SELECT 'ADVREC-' || p_run_id || '-' || (x ->> 'advance_id'), p_tenant_id, x ->> 'advance_id', x ->> 'employee_id',
         'RECOVERY', (x ->> 'amount')::numeric, p_run_id, 'PAYADV-' || p_run_id || '-' || (x ->> 'employee_id'),
         v_pay_date::date, (auth.uid())::text
    FROM jsonb_array_elements(v_plan) AS x;
  PERFORM public._staff_advance_refresh_status(p_tenant_id, v_ids);

  RETURN jsonb_build_object('run', to_jsonb(v_existing), 'expenses', v_expenses, 'replayed', false,
                            'advance_recovered', v_total_rec, 'recoveries', v_plan);
END;
$function$
