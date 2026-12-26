-- Undo of 20270302: gives back the body before it, exactly. Before the undo of 20270279 or 20270258.
DO $patch$
DECLARE
  v_fn   regprocedure := to_regprocedure('public.settle_purchase_payment(text,uuid,text,text,numeric,text,date,text,text)');
  v_was  text := $was$  -- purchase_payment_resend (20270302): the same payment sent again is already recorded, so nothing
  -- is written. Read under the supplier's lock: of two at once, the second finds the first. An id
  -- that stands for another amount, bill or supplier, or for a deleted payment, goes on and is refused.
  if exists (select 1 from public.supplier_payments sp
              where sp.id = p_id and sp.tenant_id = p_tenant_id and sp.deleted_at is null
                and sp.supplier_id = p_supplier_id and sp.purchase_id is not distinct from p_purchase_id
                and sp.amount = p_amount) then
    return;
  end if;

  if p_purchase_id is not null then
    select total_amount, coalesce(paid_amount,0)$was$;
  v_new  text := $new$  if p_purchase_id is not null then
    select total_amount, coalesce(paid_amount,0)$new$;
  v_src  text;
  v_code text;
  v_meta text;
  v_at   int;
BEGIN
  PERFORM set_config('lock_timeout', '5s', true);
  IF v_fn IS NULL OR (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'settle_purchase_payment') <> 1 THEN
    RAISE EXCEPTION 'undo 20270302: settle_purchase_payment must have exactly one version, the known one; nothing changed';
  END IF;
  -- the code without comments and without the line 20270210 adds: today's body, with 258, with 279, with both
  SELECT prosrc, concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)),
         md5(regexp_replace(regexp_replace(prosrc, E'\n *IF COALESCE\\(current_setting\\(''app\\.plan_lock_open''[^\n]*', '', 'g'), '--[^\n]*', '', 'g'))
    INTO v_src, v_meta, v_code FROM pg_proc WHERE oid = v_fn;
  v_at := array_position(ARRAY['9e4520bbcaa93754abbeb3f06f6584fe',
                               '6f1a25b54551f28bcd709031a731c823',
                               '23e98a2f6e40548efc141cfdecb4eaf3',
                               'ae1bbe26f5ed1cdc972467e2f279001a'], v_code);
  IF v_at IS NULL OR length(v_src) - length(replace(v_src, v_was, '')) <> length(v_was) THEN
    RAISE EXCEPTION 'undo 20270302: settle_purchase_payment is not a body this was written for (%); nothing changed', v_code;
  END IF;
  EXECUTE replace(pg_get_functiondef(v_fn), v_was, v_new);
  SELECT md5(regexp_replace(regexp_replace(prosrc, E'\n *IF COALESCE\\(current_setting\\(''app\\.plan_lock_open''[^\n]*', '', 'g'), '--[^\n]*', '', 'g'))
    INTO v_code FROM pg_proc WHERE oid = v_fn;
  IF v_code IS DISTINCT FROM (ARRAY['6605ff6702e84b8b1933586c8392a030',
                               '594415b7e4e435df5e0711441c4ae40b',
                               'f5ddc0a013abbf602b0eca48ff2c888b',
                               '6e3a4deca27d1455a6041089f127bc95'])[v_at]
     OR (SELECT prosrc FROM pg_proc WHERE oid = v_fn) <> replace(v_src, v_was, v_new)
     OR (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) FROM pg_proc WHERE oid = v_fn) IS DISTINCT FROM v_meta THEN
    RAISE EXCEPTION 'undo 20270302: settle_purchase_payment did not come out as expected (%); nothing changed', v_code;
  END IF;
END
$patch$;
