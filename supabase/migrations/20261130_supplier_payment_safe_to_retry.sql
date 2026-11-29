-- Paying a supplier is safe to retry
-- ============================================================================
--
-- settle_supplier_payment moves money: it lowers the supplier balance and
-- marks bills paid. When the connection drops after the server committed but
-- before the answer arrived, the owner presses Pay again. If that second call
-- runs, the supplier is paid twice.
--
-- The clients now keep ONE p_id per payment attempt and resend that same id on
-- every retry (web Pay dialog, phone pay screen, offline replay). This makes
-- the server treat a repeated p_id as the same payment: the repeat returns
-- (void, exactly what the first call returned) and writes nothing.
--
-- Same pattern as settle_client_payment in 20261012: claim the op in
-- public.processed_ops with INSERT ... ON CONFLICT DO NOTHING; NOT FOUND means
-- it already ran. Two differences, both deliberate:
--
--   * op_id is '<tenant>:<p_id>'. processed_ops is keyed (fn, op_id) with no
--     tenant, and SUPP- ids are a base-36 timestamp, so two shops can produce
--     the same id. Keyed on p_id alone, the second shop's payment would be
--     silently swallowed. Today such a collision fails loudly on the
--     supplier_payments primary key, and it still does.
--   * It also returns early when a supplier_payments row with this id already
--     exists for the tenant (deleted or not). Payments made before this
--     migration have no claim row; a late replay of one must not pay again,
--     and a payment that was since deleted must not come back by replay.
--
-- No new parameter, so no new overload and no PGRST203. The function is
-- patched in place from whatever body the database has (production's body is
-- recorded in 20261130_record_supplier_payment_functions.sql), anchored after
-- the tenant guard so a caller from another shop still gets 'Access denied'.
-- Signature, return type, volatility, SECURITY DEFINER and search_path are read
-- back from the catalog and reproduced. CREATE OR REPLACE with the same
-- signature keeps the existing grants untouched.
--
-- Concurrency: two presses at the same instant both try to INSERT the same
-- claim; the second blocks on the first's unique key and, once the first
-- commits, sees the conflict and returns. If the first rolls back, the second
-- wins the claim and pays once.
--
-- No trigger is added, so the app.restoring guard is not involved.

-- As defined in 20261012 (present on dev; created here if missing).
CREATE TABLE IF NOT EXISTS public.processed_ops (
  fn         text        NOT NULL,
  op_id      text        NOT NULL,
  tenant_id  uuid,
  claimed_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (fn, op_id)
);
ALTER TABLE public.processed_ops ENABLE ROW LEVEL SECURITY;

DO $patch$
DECLARE
  r        record;
  v_src    text;
  v_new    text;
  v_anchor text;
  v_hits   int;
  v_guard  text;
BEGIN
  SELECT p.oid, p.prosrc,
         pg_get_function_arguments(p.oid) AS args,
         pg_get_function_result(p.oid)    AS result,
         p.prosecdef, p.provolatile, p.proconfig
    INTO r
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
   WHERE n.nspname = 'public' AND p.proname = 'settle_supplier_payment';

  IF r IS NULL THEN
    RAISE EXCEPTION 'settle_supplier_payment not found';
  END IF;

  IF (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
       WHERE n.nspname = 'public' AND p.proname = 'settle_supplier_payment') <> 1 THEN
    RAISE EXCEPTION 'settle_supplier_payment has more than one signature -- resolve by hand';
  END IF;

  v_src := r.prosrc;

  IF position('-- replay guard' in v_src) > 0 THEN
    RAISE NOTICE 'settle_supplier_payment already carries the replay guard';
    RETURN;
  END IF;

  v_anchor := '  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN'
           || E'\n' || '    RAISE EXCEPTION ''Access denied'';' || E'\n' || '  END IF;' || E'\n';

  SELECT count(*) INTO v_hits FROM regexp_matches(v_src, 'RAISE EXCEPTION ''Access denied''', 'g');
  IF position(v_anchor in v_src) = 0 OR v_hits <> 1 THEN
    RAISE EXCEPTION 'settle_supplier_payment: tenant guard not found exactly once (%), refusing to guess', v_hits;
  END IF;

  v_guard :=
    '  -- replay guard: a retry or outbox replay resends the same p_id. The first' || E'\n' ||
    '  -- call pays; any repeat returns what it returned (nothing) and writes nothing.' || E'\n' ||
    '  IF EXISTS (SELECT 1 FROM public.supplier_payments' || E'\n' ||
    '              WHERE id = p_id AND tenant_id = p_tenant_id) THEN' || E'\n' ||
    '    RETURN;' || E'\n' ||
    '  END IF;' || E'\n' ||
    '  INSERT INTO public.processed_ops (fn, op_id, tenant_id)' || E'\n' ||
    '  VALUES (''settle_supplier_payment'', p_tenant_id::text || '':'' || p_id, p_tenant_id)' || E'\n' ||
    '  ON CONFLICT DO NOTHING;' || E'\n' ||
    '  IF NOT FOUND THEN' || E'\n' ||
    '    RETURN;' || E'\n' ||
    '  END IF;' || E'\n';

  v_new := replace(v_src, v_anchor, v_anchor || E'\n' || v_guard);

  EXECUTE format(
    'CREATE OR REPLACE FUNCTION public.settle_supplier_payment(%s) RETURNS %s LANGUAGE plpgsql %s %s %s AS %L',
    r.args,
    r.result,
    CASE r.provolatile WHEN 'i' THEN 'IMMUTABLE' WHEN 's' THEN 'STABLE' ELSE 'VOLATILE' END,
    CASE WHEN r.prosecdef THEN 'SECURITY DEFINER' ELSE 'SECURITY INVOKER' END,
    COALESCE((SELECT string_agg('SET ' || split_part(c, '=', 1) || ' TO ' || quote_literal(split_part(c, '=', 2)), ' ')
                FROM unnest(r.proconfig) AS c), ''),
    v_new);
END $patch$;

DO $check$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname = 'public' AND p.proname = 'settle_supplier_payment'
       AND position('-- replay guard' in p.prosrc) > 0
       AND p.prosecdef AND p.provolatile = 'v') THEN
    RAISE EXCEPTION 'settle_supplier_payment is still replayable';
  END IF;
END $check$;
