-- ============================================================================
-- The last return of a bill can be worth nothing, and is then saved
-- ============================================================================
--
-- NOT APPLIED. After 20270295.
--
-- Since 20270295 the last return of a bill closes on what was paid for its goods less
-- what went back before. On goods of a paisa or less a piece the roundings of the parts
-- before it can already make up the bill, and the last piece is worth 0.00. With "Pay back
-- now" the refund of 0.00 then broke the table's rule (amount above 0), the whole return
-- was refused, and the screen showed the database's own text.
--
-- Now no refund is booked and the return is saved. Only for money paid back with a return;
-- an amount of 0 that a person enters is still refused in words (REFUND_AMOUNT), before this.
-- Same signature, owner and grants. Undo: supabase/tests/last_return_of_nothing_undo.sql
-- ============================================================================
DO $patch$
DECLARE
  v_fn regprocedure := to_regprocedure('public._client_refund_insert(text,uuid,text,text,numeric,text,date,text,text,text)');
  v_a  text := $a$  INSERT INTO public.client_refunds
    (id, tenant_id,$a$;
  v_b  text := $b$  -- last_return_of_nothing (20270298): the roundings before it already gave everything back, so
  -- this return is worth 0.00. Nothing is paid and no refund row is made; the return stands.
  IF p_source = 'RETURN' AND v_amount = 0 THEN
    IF v_client IS NULL THEN RETURN 0; END IF;
    RETURN GREATEST(0, -COALESCE(public._client_balance(p_tenant_id, v_client), 0));
  END IF;

  INSERT INTO public.client_refunds
    (id, tenant_id,$b$;
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '5s', true);
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_fn) IS DISTINCT FROM '2d5e7ffc6546543b82166c801b811f77' THEN
    RAISE EXCEPTION '20270298: _client_refund_insert is not the body this was written against; nothing changed';
  END IF;
  v_def := pg_get_functiondef(v_fn);
  IF (length(v_def) - length(replace(v_def, v_a, ''))) / length(v_a) <> 1 THEN
    RAISE EXCEPTION '20270298: anchor not found exactly once; nothing changed';
  END IF;
  EXECUTE replace(v_def, v_a, v_b);
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_fn) IS DISTINCT FROM '764bcb1e4a6a4fb6e9e6ae7fa7ea4772' THEN
    RAISE EXCEPTION '20270298: _client_refund_insert did not come out as expected; nothing changed';
  END IF;
END
$patch$;
